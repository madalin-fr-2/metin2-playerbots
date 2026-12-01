#!/usr/bin/env python3
"""Fedora/Linux COOP tools for the Metin2 Singleplayer package."""

from __future__ import annotations

import argparse
import base64
import hashlib
import ipaddress
import json
import os
import re
import secrets
import shlex
import shutil
import socket
import subprocess
import sys
import urllib.request
import urllib.error
import urllib.parse
import xml.etree.ElementTree as ET
from datetime import datetime
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DOCKER = ROOT / "linux-port" / "docker"
ENV_FILE = DOCKER / ".env"
STATE_FILE = ROOT / ".m2coop.json"
CLIENT = ROOT.parent / "Klient"
PREFIX = "M2COOP1:"
ALPHABET = "abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"


def fail(message: str) -> "NoReturn":
    print(f"Eroare: {message}", file=sys.stderr)
    raise SystemExit(1)


def compose_cmd() -> list[str]:
    if shutil.which("podman-compose"):
        return ["podman-compose"]
    if shutil.which("docker"):
        return ["docker", "compose"]
    fail("Nu găsesc podman-compose sau docker compose.")


def load_env() -> dict[str, str]:
    values: dict[str, str] = {}
    if ENV_FILE.exists():
        for line in ENV_FILE.read_text(encoding="utf-8").splitlines():
            m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$", line)
            if m:
                values[m.group(1)] = m.group(2).strip('"\'')
    return values


def set_env(updates: dict[str, str]) -> None:
    if not ENV_FILE.exists():
        example = DOCKER / ".env.example"
        if not example.exists():
            fail(f"Lipsește {example}.")
        shutil.copyfile(example, ENV_FILE)
        os.chmod(ENV_FILE, 0o600)
    lines = ENV_FILE.read_text(encoding="utf-8").splitlines()
    seen: set[str] = set()
    out: list[str] = []
    for line in lines:
        m = re.match(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=", line)
        if m and m.group(1) in updates:
            key = m.group(1)
            out.append(f"{key}={updates[key]}")
            seen.add(key)
        else:
            out.append(line)
    for key, value in updates.items():
        if key not in seen:
            out.append(f"{key}={value}")
    ENV_FILE.write_text("\n".join(out) + "\n", encoding="utf-8")
    os.chmod(ENV_FILE, 0o600)


def state() -> dict:
    try:
        value = json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        value = {"schema": 1, "worldName": "", "friends": [], "hosting": None, "accounts": {}}
    value.setdefault("friends", [])
    value.setdefault("accounts", {})
    value.setdefault("worldName", "")
    return value


def save_state(value: dict) -> None:
    temp = STATE_FILE.with_suffix(".json.tmp")
    temp.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.chmod(temp, 0o600)
    temp.replace(STATE_FILE)
    os.chmod(STATE_FILE, 0o600)


def lan_address() -> str:
    try:
        result = subprocess.run(["ip", "-4", "route", "get", "1.1.1.1"], text=True,
                                capture_output=True, check=True)
        match = re.search(r"\bsrc\s+(\d+\.\d+\.\d+\.\d+)", result.stdout)
        if match:
            return match.group(1)
    except (OSError, subprocess.CalledProcessError):
        pass
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.connect(("1.1.1.1", 53))
        address = sock.getsockname()[0]
        sock.close()
        return address
    except OSError:
        return ""


def public_address() -> str:
    for url in ("https://api.ipify.org", "https://ifconfig.me/ip", "https://icanhazip.com"):
        try:
            with urllib.request.urlopen(url, timeout=5) as response:
                candidate = response.read(64).decode("ascii", "ignore").strip()
            if re.fullmatch(r"\d{1,3}(?:\.\d{1,3}){3}", candidate):
                return candidate
        except Exception:
            continue
    return ""


def find_upnp_gateway() -> dict | None:
    local = lan_address()
    if not local:
        return None
    locations: set[str] = set()
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        sock.settimeout(0.35)
        sock.bind((local, 0))
        message = ("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n"
                   'MAN: "ssdp:discover"\r\nMX: 1\r\n'
                   "ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n")
        sock.sendto(message.encode("ascii"), ("239.255.255.250", 1900))
        deadline = __import__("time").monotonic() + 2.0
        while __import__("time").monotonic() < deadline:
            try:
                data, _ = sock.recvfrom(8192)
            except socket.timeout:
                continue
            match = re.search(rb"(?im)^location:\s*(\S+)", data)
            if match:
                locations.add(match.group(1).decode("ascii", "ignore"))
        sock.close()
    except OSError:
        return None
    for location in locations:
        try:
            with urllib.request.urlopen(location, timeout=4) as response:
                root = ET.fromstring(response.read())
            for service in root.iter():
                if service.tag.rsplit("}", 1)[-1] != "service":
                    continue
                fields = {child.tag.rsplit("}", 1)[-1]: child.text or "" for child in service}
                service_type = fields.get("serviceType", "")
                if not any(n in service_type for n in ("WANIPConnection:2", "WANIPConnection:1", "WANPPPConnection:1")):
                    continue
                return {"control": urllib.parse.urljoin(location, fields["controlURL"]),
                        "service": service_type, "lan": local}
        except Exception:
            continue
    return None


def upnp_action(gateway: dict, action: str, values: dict[str, str] | None = None) -> dict:
    values = values or {}
    fields = "".join(f"<New{k}>{v}</New{k}>" for k, v in values.items())
    body = ('<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
            's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>'
            f'<u:{action} xmlns:u="{gateway["service"]}">{fields}</u:{action}>'
            '</s:Body></s:Envelope>')
    request = urllib.request.Request(gateway["control"], data=body.encode(), method="POST", headers={
        "Content-Type": 'text/xml; charset="utf-8"',
        "SOAPAction": f'"{gateway["service"]}#{action}"'})
    try:
        with urllib.request.urlopen(request, timeout=6) as response:
            xml = ET.fromstring(response.read())
    except urllib.error.HTTPError as error:
        xml = ET.fromstring(error.read())
    return {element.tag.rsplit("}", 1)[-1]: element.text or "" for element in xml.iter()}


def get_router_wan(gateway: dict) -> str:
    try:
        return upnp_action(gateway, "GetExternalIPAddress").get("NewExternalIPAddress", "")
    except Exception:
        return ""


def add_upnp_mapping(gateway: dict, port: int) -> tuple[bool, str]:
    try:
        current = upnp_action(gateway, "GetSpecificPortMappingEntry", {
            "RemoteHost": "", "ExternalPort": str(port), "Protocol": "TCP"})
        owner = current.get("NewPortMappingDescription", "")
        client = current.get("NewInternalClient", "")
        if owner and (owner != "Metin2 SinglePlayer COOP" or client != gateway["lan"]):
            return False, f"TCP/{port} este deja mapat de {owner} la {client}; nu l-am modificat"
    except urllib.error.HTTPError as error:
        text = error.read().decode("utf-8", "ignore")
        if not re.search(r"<errorCode>714</errorCode>", text):
            return False, f"routerul a refuzat TCP/{port}"
    except Exception:
        pass
    common = {"RemoteHost": "", "ExternalPort": str(port), "Protocol": "TCP",
              "InternalPort": str(port), "InternalClient": gateway["lan"], "Enabled": "1",
              "PortMappingDescription": "Metin2 SinglePlayer COOP"}
    # Prefer a permanent mapping: this helper is a one-shot CLI, so it cannot
    # renew a four-hour lease in the background. `stop` removes owned entries.
    for lease in ("0", "14400"):
        try:
            upnp_action(gateway, "AddPortMapping", {**common, "LeaseDuration": lease})
            return True, "deschis"
        except Exception:
            continue
    return False, f"routerul nu a deschis TCP/{port}"


def remove_upnp_mapping(gateway: dict, port: int) -> bool:
    try:
        current = upnp_action(gateway, "GetSpecificPortMappingEntry", {
            "RemoteHost": "", "ExternalPort": str(port), "Protocol": "TCP"})
        if (current.get("NewPortMappingDescription") != "Metin2 SinglePlayer COOP" or
                current.get("NewInternalClient") != gateway["lan"]):
            return False
        upnp_action(gateway, "DeletePortMapping", {
            "RemoteHost": "", "ExternalPort": str(port), "Protocol": "TCP"})
        return True
    except Exception:
        return False


def is_cgnat(address: str) -> bool:
    try:
        ip = ipaddress.ip_address(address)
        return ip in ipaddress.ip_network("100.64.0.0/10")
    except ValueError:
        return False


def game_ports(env: dict[str, str]) -> list[int]:
    ports = [int(env.get("M2_AUTH_PORT", "11000"))]
    match = re.fullmatch(r"\s*(\d+)\s*-\s*(\d+)\s*", env.get("M2_GAME_PORT_RANGE", "13000-13002"))
    if match:
        first, last = map(int, match.groups())
        if last >= first and last - first <= 40:
            ports.extend(p for p in range(first, last + 1) if (p - first) % 10 <= 2)
    else:
        ports.extend(range(13000, 13003))
    return ports


def vpn_kind_for_address(address: str) -> str:
    """Identify the VPN that owns an address before using legacy range hints."""
    target = ipaddress.ip_address(address)
    # Interface names are available to the unprivileged launcher even when
    # ZeroTier's control socket is root-only.
    try:
        result = subprocess.run(["ip", "-o", "-4", "addr", "show"], text=True,
                                capture_output=True, check=True, timeout=3)
        for line in result.stdout.splitlines():
            match = re.search(r"^\d+:\s+(\S+).*\binet\s+(\d+\.\d+\.\d+\.\d+)/\d+", line)
            if not match or ipaddress.ip_address(match.group(2)) != target:
                continue
            interface = match.group(1).split("@", 1)[0]
            if interface.startswith("zt"):
                return "zerotier"
            if interface == "tailscale0":
                return "tailscale"
            if interface.startswith("wg"):
                return "wireguard"
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    try:
        result = subprocess.run(["zerotier-cli", "-j", "listnetworks"], text=True,
                                capture_output=True, check=True, timeout=3)
        for network in json.loads(result.stdout):
            for assigned in network.get("assignedAddresses", []):
                try:
                    if ipaddress.ip_interface(assigned).ip == target:
                        return "zerotier"
                except ValueError:
                    continue
    except (OSError, subprocess.SubprocessError, ValueError, TypeError):
        pass
    try:
        result = subprocess.run(["tailscale", "ip", "-4"], text=True,
                                capture_output=True, check=True, timeout=3)
        if target in {ipaddress.ip_address(line.strip()) for line in result.stdout.splitlines()}:
            return "tailscale"
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    try:
        result = subprocess.run(["wg", "show", "interfaces"], text=True,
                                capture_output=True, check=True, timeout=3)
        for interface in result.stdout.split():
            addresses = subprocess.run(["ip", "-o", "-4", "addr", "show", "dev", interface],
                                       text=True, capture_output=True, check=True, timeout=3)
            if any(ipaddress.ip_interface(match.group(1)).ip == target
                   for match in re.finditer(r"\binet\s+(\d+\.\d+\.\d+\.\d+/\d+)", addresses.stdout)):
                return "wireguard"
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    if address.startswith("26."):
        return "radmin"
    if address.startswith("25."):
        return "hamachi"
    return "vpn"


def sql(query: str) -> list[str]:
    env = load_env()
    prefix = env.get("M2_CONTAINER_PREFIX") or env.get("M2_COMPOSE_PROJECT_NAME") or "metin2"
    runtime = "podman" if shutil.which("podman") else "docker"
    command = [runtime, "exec", "-i", f"{prefix}-db", "sh", "-c",
               'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" exec mariadb -uroot -N -B']
    result = subprocess.run(command, input=query + "\n", text=True, capture_output=True)
    if result.returncode:
        fail("Nu pot interoga baza din containerul DB. Pornește întâi serverul și verifică `podman ps`.")
    return [line for line in result.stdout.splitlines() if line]


def mysql_hash(password: str) -> str:
    first = hashlib.sha1(password.encode("utf-8")).digest()
    return "*" + hashlib.sha1(first).hexdigest().upper()


def protect_accounts() -> dict[str, str]:
    accounts = sql("SELECT login,password FROM account.account WHERE status='OK' AND login IN ('admin','test')")
    changed: dict[str, str] = {}
    for row in accounts:
        login, current = row.split("\t", 1)
        default = "admin" if login == "admin" else "test"
        if current == mysql_hash(default):
            password = "".join(secrets.choice(ALPHABET) for _ in range(12))
            sql("UPDATE account.account SET password='" + mysql_hash(password) + "' WHERE login='" + login + "'")
            changed[login] = password
    info = state()
    info["accounts"].update(changed)
    save_state(info)
    return changed


def create_friend(name: str) -> dict:
    base = re.sub(r"[^a-z0-9]", "", name.lower())[:12]
    if len(base) < 2:
        fail("Numele trebuie să conțină cel puțin două litere sau cifre.")
    taken = set(sql("SELECT login FROM account.account WHERE login LIKE '" + base + "%'"))
    login, suffix = base, 1
    while login in taken:
        suffix += 1
        login = base[: max(2, 16 - len(str(suffix)))] + str(suffix)
    password = "".join(secrets.choice(ALPHABET) for _ in range(10))
    social = f"{secrets.randbelow(10_000_000):07d}"
    sql("INSERT INTO account.account (login,password,social_id,status) VALUES ('" + login + "','" +
        mysql_hash(password) + "','" + social + "','OK')")
    friend = {"name": name, "login": login, "password": password, "socialId": social,
              "created": datetime.now().isoformat(timespec="seconds"), "blocked": False}
    info = state()
    info["friends"].append(friend)
    save_state(info)
    return friend


def build_invite(friend: dict, host: str, lan: str = "", vpn: str = "") -> str:
    ports = game_ports(load_env())
    payload = {"v": 1, "name": state().get("worldName") or "Metin2 SinglePlayer",
               "host": host, "auth": ports[0], "channel": ports[1] if len(ports) > 1 else 13000,
               "channels": max(1, (len(ports) - 1 + 2) // 3), "login": friend["login"],
               "password": friend["password"]}
    if vpn:
        payload["vpn"] = vpn
    if lan and lan != host:
        payload["lan"] = lan
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    encoded = base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")
    return PREFIX + encoded


def read_invite(code: str) -> dict:
    if not code.startswith(PREFIX):
        fail("Codul trebuie să înceapă cu M2COOP1:.")
    token = code[len(PREFIX):]
    try:
        payload = json.loads(base64.urlsafe_b64decode(token + "=" * (-len(token) % 4)))
        if not re.fullmatch(r"[A-Za-z0-9.-]{1,253}", payload["host"]):
            raise ValueError("bad host")
        for key in ("auth", "channel"):
            if not (1 <= int(payload[key]) <= 65535):
                raise ValueError("bad port")
        return payload
    except Exception:
        fail("Cod de invitație invalid sau deteriorat.")


def write_client_config(payload: dict) -> Path:
    target = payload["host"]
    lan_target = payload.get("lan", "")
    if lan_target:
        try:
            result = subprocess.run(["ip", "-o", "-4", "addr", "show", "scope", "global"],
                                    text=True, capture_output=True, check=True)
            for match in re.finditer(r"\binet\s+(\d+\.\d+\.\d+\.\d+/\d+)", result.stdout):
                network = ipaddress.ip_interface(match.group(1)).network
                if ipaddress.ip_address(lan_target) in network:
                    target = lan_target
                    break
        except (OSError, ValueError, subprocess.CalledProcessError):
            pass
    clean = re.sub(r"[^\x20-\x7e]", "", payload.get("name", "")) or target
    config = ("# Metin2 SinglePlayer - friend server (written by the Linux launcher)\r\n"
              f"name={clean}\r\nhost={target}\r\nauth={int(payload['auth'])}\r\n"
              f"channel={int(payload['channel'])}\r\nchannels=4\r\n")
    path = CLIENT / "coop.cfg"
    path.write_bytes(config.encode("ascii"))
    return path


def run_compose(*args: str) -> None:
    result = subprocess.run(compose_cmd() + list(args), cwd=DOCKER)
    if result.returncode:
        fail("Podman/Docker compose a eșuat.")


def allow_firewall(ports: list[int]) -> list[int]:
    if not shutil.which("firewall-cmd"):
        print("firewalld nu este instalat/activ; permite manual porturile TCP: " + ", ".join(map(str, ports)))
        return []
    if subprocess.run(["firewall-cmd", "--state"], capture_output=True).returncode:
        print("firewalld nu rulează; verifică firewall-ul activ pe Fedora.")
        return []
    if input("Adaug regulile permanente firewalld pentru porturile jocului? [y/N] ").strip().lower() != "y":
        print("Nu am modificat firewall-ul. Porturile necesare: " + ", ".join(map(str, ports)))
        return []
    added: list[int] = []
    for port in ports:
        if subprocess.run(["firewall-cmd", "--query-port", f"{port}/tcp"], capture_output=True).returncode == 0:
            continue
        subprocess.run(["sudo", "firewall-cmd", "--permanent", "--add-port", f"{port}/tcp"], check=True)
        subprocess.run(["sudo", "firewall-cmd", "--add-port", f"{port}/tcp"], check=True)
        added.append(port)
    subprocess.run(["sudo", "firewall-cmd", "--reload"], check=True)
    return added


def close_owned_mappings(hosting: dict) -> None:
    if hosting.get("mode") != "internet" or not hosting.get("mapped"):
        return
    gateway = find_upnp_gateway()
    if not gateway:
        print("Nu am găsit routerul UPnP pentru a șterge regulile COOP.")
        return
    if hosting.get("lanAddress"):
        gateway["lan"] = hosting["lanAddress"]
    for port in hosting["mapped"]:
        removed = remove_upnp_mapping(gateway, int(port))
        print(f"  UPnP TCP/{port}: {'închis' if removed else 'nu a putut fi închis'}")


def close_firewall_rules(ports: list[int]) -> None:
    if not shutil.which("firewall-cmd") or subprocess.run(["firewall-cmd", "--state"], capture_output=True).returncode:
        return
    for port in ports:
        subprocess.run(["sudo", "firewall-cmd", "--permanent", "--remove-port", f"{port}/tcp"], check=False)
        subprocess.run(["sudo", "firewall-cmd", "--remove-port", f"{port}/tcp"], check=False)
    subprocess.run(["sudo", "firewall-cmd", "--reload"], check=False)


def check_network() -> tuple[str, str]:
    lan, public = lan_address(), public_address()
    print(f"IP LAN: {lan or 'nedetectat'}")
    print(f"IP public: {public or 'nedetectat'}")
    if public and is_cgnat(public):
        print("Rețeaua pare să folosească CGNAT: conexiunea directă din internet nu va funcționa; folosiți un VPN comun.")
    elif public and lan and ipaddress.ip_address(lan).is_private:
        print("Pentru internet va trebui să redirecționezi porturile TCP în router, dacă nu ai UPnP.")
    return lan, public


def world_invite() -> str:
    info = state()
    hosting = info.get("hosting") or {}
    if not hosting.get("active") or hosting.get("mode") != "vpn":
        fail("Pornește mai întâi `coop host vpn --address 10.77.0.1`.")
    ports = hosting.get("ports") or game_ports(load_env())
    payload = {
        "v": 1,
        "name": info.get("worldName") or "Metin2 SinglePlayer",
        "host": hosting.get("friendAddress") or "10.77.0.1",
        "auth": int(ports[0]),
        "channel": int(ports[1] if len(ports) > 1 else 13000),
        "channels": max(1, (len(ports) - 1 + 2) // 3),
        "vpn": hosting.get("vpn") or "wireguard",
    }
    raw = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return PREFIX + base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def host(mode: str, requested_address: str = "") -> None:
    lan, public = check_network()
    if not lan:
        fail("Nu am putut detecta adresa LAN.")
    address = lan if mode == "lan" else public if mode == "internet" else requested_address
    if mode == "internet" and (not public or is_cgnat(public)):
        fail("Adresa publică e indisponibilă sau CGNAT. Conectați-vă prin același VPN și folosiți `host vpn --address IP_VPN`.")
    if mode == "vpn" and not requested_address:
        fail("Pentru VPN dă adresa VPN a acestui calculator: host vpn --address IP_VPN")
    try:
        ipaddress.ip_address(address)
    except ValueError:
        fail("Adresa de conectare nu este un IP valid.")
    changed = protect_accounts()
    if changed:
        print("Am schimbat parolele de test înainte de expunerea serverului:")
        for login, password in changed.items():
            print(f"  {login}: {password}")
        print("Salvează-le; parola admin este necesară pentru personajul GM.")
    ports = game_ports(load_env())
    previous_hosting = state().get("hosting") or {}
    previous_firewall = ([int(port) for port in previous_hosting.get("firewallAdded", [])]
                         if previous_hosting.get("active") else [])
    if previous_hosting.get("active"):
        close_owned_mappings(previous_hosting)
    mapped: list[int] = []
    # Bind published game ports to the VPN interface only, not every NIC.
    vpn_kind = vpn_kind_for_address(address) if mode == "vpn" else ""
    bind_address = address if mode == "vpn" else "0.0.0.0"
    registration_bind = address if mode == "vpn" else "127.0.0.1"
    set_env({"M2_HOST_BIND_ADDRESS": bind_address, "M2_PUBLIC_ADDRESS": address,
             "M2_REGISTRATION_BIND_ADDRESS": registration_bind})
    # WireGuard setup places wg0 in firewalld's trusted zone; opening these
    # game ports globally would needlessly expose them on the public NIC.
    firewall_added = [] if mode == "vpn" else allow_firewall(ports)
    if mode == "internet":
        gateway = find_upnp_gateway()
        if gateway:
            wan = get_router_wan(gateway)
            print(f"Router UPnP WAN: {wan or 'nedetectat'}")
            if wan and (is_cgnat(wan) or ipaddress.ip_address(wan).is_private):
                print("Atenție: routerul are adresă WAN privată/CGNAT; forwarding-ul direct poate să nu funcționeze.")
            for port in ports:
                ok, note = add_upnp_mapping(gateway, port)
                print(f"  TCP/{port}: {note}")
                if ok:
                    mapped.append(port)
        else:
            print("Nu am găsit un router UPnP. Va trebui să redirecționezi manual porturile.")
    print("Pornesc serverul cu adresa anunțată " + address)
    services = ["mariadb", "game"]
    if mode == "vpn":
        services.append("registration")
    elif previous_hosting.get("active") and previous_hosting.get("mode") == "vpn":
        run_compose("stop", "registration")
    run_compose("up", "-d", *services)
    info = state()
    info["hosting"] = {"active": True, "mode": mode, "lanAddress": lan,
                       "friendAddress": address, "ports": ports,
                       "mapped": mapped, "firewallAdded": sorted(set(previous_firewall + firewall_added)), "vpn": vpn_kind,
                       "since": datetime.now().isoformat(timespec="seconds")}
    save_state(info)
    print("Serverul este publicat pe: " + ", ".join(f"TCP/{p}" for p in ports))
    if mode == "internet" and len(mapped) < len(ports):
        print("În router redirecționează porturile TCP lipsă către " + lan + ". Nu expune portul bazei de date 3306.")
    if mode == "vpn":
        print("Prietenii trebuie să fie conectați la aceeași rețea VPN. Porturile jocului ascultă doar pe IP-ul VPN.")
    print("Creează cont de prieten: coop.py add <nume>, apoi trimite-i codul privat cu coop.py invite <login>.")


def main() -> None:
    parser = argparse.ArgumentParser(description="Metin2 COOP pentru Fedora/Linux")
    sub = parser.add_subparsers(dest="command")
    sub.add_parser("ensure-local", help="setează bind-ul localhost când COOP nu este activ")
    sub.add_parser("check", help="arată adresele LAN/publice și detectează CGNAT")
    p = sub.add_parser("host", help="expune lumea în LAN sau pe internet")
    p.add_argument("mode", choices=("lan", "internet", "vpn"))
    p.add_argument("--address", default="", help="IP-ul VPN pentru host vpn")
    p = sub.add_parser("add", help="creează un cont pentru un prieten")
    p.add_argument("name")
    p = sub.add_parser("invite", help="generează cod pentru un cont deja creat")
    p.add_argument("login")
    p = sub.add_parser("block", help="blochează contul unui prieten")
    p.add_argument("login")
    p = sub.add_parser("unblock", help="deblochează contul unui prieten")
    p.add_argument("login")
    sub.add_parser("friends", help="listează conturile de prieteni")
    sub.add_parser("passwords", help="arată parolele locale salvate de COOP")
    sub.add_parser("world-code", help="generează un cod de conectare fără date de cont")
    sub.add_parser("stop", help="oprește găzduirea externă și revine la localhost")
    p = sub.add_parser("join", help="scrie coop.cfg pentru un cod de invitație")
    p.add_argument("code")
    if len(sys.argv) == 1:
        print("\nCOOP — Metin2 Singleplayer")
        print("1) Check network")
        print("2) Host on LAN")
        print("3) Host over the Internet")
        print("4) Host over VPN")
        print("5) Add a friend")
        print("6) List friends")
        print("7) Show an invite code")
        print("8) Show saved passwords")
        print("9) Stop hosting")
        print("10) Show a server join code")
        print("q) Back")
        choice = input("> ").strip().lower()
        actions = {"1": ["check"], "2": ["host", "lan"], "3": ["host", "internet"],
                   "6": ["friends"], "8": ["passwords"], "9": ["stop"]}
        if choice in actions:
            args = parser.parse_args(actions[choice])
        elif choice == "4":
            args = parser.parse_args(["host", "vpn", "--address", input("VPN IPv4 address: ").strip()])
        elif choice == "5":
            args = parser.parse_args(["add", input("Friend's name: ").strip()])
        elif choice == "7":
            args = parser.parse_args(["invite", input("Friend's login: ").strip()])
        elif choice == "10":
            args = parser.parse_args(["world-code"])
        elif choice in ("q", ""):
            return
        else:
            fail("Alege o opțiune din listă.")
    else:
        args = parser.parse_args()
        if not args.command:
            parser.print_help()
            return

    if args.command == "check":
        check_network()
    elif args.command == "ensure-local":
        hosting = state().get("hosting") or {}
        if not hosting.get("active"):
            set_env({"M2_HOST_BIND_ADDRESS": "127.0.0.1", "M2_PUBLIC_ADDRESS": "127.0.0.1"})
    elif args.command == "host":
        host(args.mode, args.address)
    elif args.command == "add":
        friend = create_friend(args.name)
        print(f"Cont creat — login: {friend['login']} | parola: {friend['password']} | cod ștergere: {friend['socialId']}")
        print("Generează codul cu: ./launcher.sh coop invite " + friend["login"])
    elif args.command == "invite":
        info = state()
        friend = next((f for f in info["friends"] if f["login"] == args.login and not f.get("blocked")), None)
        if not friend:
            fail("Nu găsesc un prieten activ cu acel login.")
        hosting = info.get("hosting") or {}
        address = hosting.get("friendAddress") or public_address()
        lan = hosting.get("lanAddress") or lan_address()
        # VPN-hosted game ports bind only to the VPN IP, so never advertise
        # the LAN fallback even when the joining friend is on the home Wi-Fi.
        if hosting.get("mode") == "vpn":
            lan = ""
        if not address:
            fail("Pornește hostarea cu `host lan` sau `host internet` mai întâi.")
        print("Codul conține parola contului. Trimite-l doar privat:")
        print(build_invite(friend, address, lan, hosting.get("vpn", "")))
    elif args.command == "world-code":
        print("Cod de conectare fără nume de cont sau parolă:")
        print(world_invite())
    elif args.command in ("block", "unblock"):
        status = "BLOCK" if args.command == "block" else "OK"
        if not re.fullmatch(r"[A-Za-z0-9]{2,16}", args.login):
            fail("Login invalid.")
        sql(f"UPDATE account.account SET status='{status}' WHERE login='{args.login}'")
        info = state()
        for friend in info["friends"]:
            if friend["login"] == args.login:
                friend["blocked"] = args.command == "block"
        save_state(info)
        print("Cont actualizat: " + args.login)
    elif args.command == "friends":
        for friend in state()["friends"]:
            status = "blocat" if friend.get("blocked") else "activ"
            print(f"{friend['name']}: {friend['login']} ({status})")
    elif args.command == "passwords":
        info = state()
        print("Conturi protejate:")
        for login, password in info.get("accounts", {}).items():
            print(f"  {login}: {password}")
        print("Conturi de prieteni:")
        for friend in info["friends"]:
            print(f"  {friend['login']}: {friend['password']}  cod ștergere: {friend['socialId']}")
    elif args.command == "stop":
        info = state()
        current = info.get("hosting") or {}
        close_owned_mappings(current)
        close_firewall_rules([int(port) for port in current.get("firewallAdded", [])])
        set_env({"M2_HOST_BIND_ADDRESS": "127.0.0.1", "M2_PUBLIC_ADDRESS": "127.0.0.1",
                 "M2_REGISTRATION_BIND_ADDRESS": "127.0.0.1"})
        if current.get("active") and current.get("mode") == "vpn":
            run_compose("stop", "registration")
        if current.get("active"):
            run_compose("up", "-d", "mariadb", "game")
        info = state()
        if info.get("hosting"):
            info["hosting"]["active"] = False
        save_state(info)
        print("Găzduirea externă este oprită. Șterge manual redirecționările TCP din router, dacă le-ai adăugat.")
    elif args.command == "join":
        payload = read_invite(args.code)
        path = write_client_config(payload)
        print("Configurația COOP a fost salvată în " + str(path))
        print("Pornește clientul prin launcher; serverul prietenului apare în listă ca Online.")


if __name__ == "__main__":
    main()
