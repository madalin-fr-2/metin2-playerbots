#!/usr/bin/env bash
set -euo pipefail

# One-time, self-hosted WireGuard server for the Metin2 COOP network.
# Run as: sudo ./Serwer/linux-port/tools/setup-wireguard.sh PUBLIC_IP_OR_DDNS

if [[ ${EUID} -ne 0 ]]; then
    echo "Run with sudo: $0 PUBLIC_IP_OR_DDNS" >&2
    exit 1
fi
if [[ $# -ne 1 ]]; then
    echo "Usage: sudo $0 PUBLIC_IP_OR_DDNS" >&2
    exit 2
fi

endpoint=$1
if [[ ! $endpoint =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "Endpoint must be a public IPv4 address or DNS name." >&2
    exit 2
fi

command -v dnf >/dev/null || { echo "This setup script is for Fedora." >&2; exit 1; }
if ! command -v wg >/dev/null; then
    dnf install -y wireguard-tools
fi

config=/etc/wireguard/wg0.conf
if [[ -e $config ]]; then
    echo "$config already exists; refusing to overwrite it." >&2
    exit 1
fi

lan_user=${SUDO_USER:-}
if [[ -z $lan_user || ! $lan_user =~ ^[a-z_][a-z0-9_-]*[$]?$ ]]; then
    echo "Could not identify the desktop user who should receive peer configs." >&2
    exit 1
fi
user_home=$(getent passwd "$lan_user" | cut -d: -f6)
if [[ -z $user_home || ! -d $user_home ]]; then
    echo "Could not find home directory for $lan_user." >&2
    exit 1
fi

zone=$(firewall-cmd --get-zone-of-interface wlp5s0 2>/dev/null || true)
if [[ -z $zone || $zone == no\ zone ]]; then
    zone=$(firewall-cmd --get-default-zone)
fi
if ! firewall-cmd --state >/dev/null 2>&1; then
    echo "firewalld must be running; start it and rerun this script." >&2
    exit 1
fi

umask 077
install -d -m 700 /etc/wireguard
install -d -o "$lan_user" -g "$(id -gn "$lan_user")" -m 700 "$user_home/.config/metin2-wireguard/peers"
server_private=$(wg genkey)
server_public=$(printf '%s' "$server_private" | wg pubkey)

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
{
    printf '[Interface]\nAddress = 10.77.0.1/24\nListenPort = 51820\nPrivateKey = %s\n' "$server_private"
    for n in $(seq 1 10); do
        peer_private=$(wg genkey)
        peer_public=$(printf '%s' "$peer_private" | wg pubkey)
        peer_ip="10.77.0.$((n + 1))"
        printf '\n[Peer]\n# Metin2 friend %02d\nPublicKey = %s\nAllowedIPs = %s/32\n' "$n" "$peer_public" "$peer_ip"
        peer_file="$user_home/.config/metin2-wireguard/peers/friend-$(printf '%02d' "$n").conf"
        {
            printf '[Interface]\nPrivateKey = %s\nAddress = %s/32\n' "$peer_private" "$peer_ip"
            printf '\n[Peer]\nPublicKey = %s\nEndpoint = %s:51820\nAllowedIPs = 10.77.0.0/24\nPersistentKeepalive = 25\n' "$server_public" "$endpoint"
        } > "$peer_file"
        chown "$lan_user:$(id -gn "$lan_user")" "$peer_file"
        chmod 600 "$peer_file"
        unset peer_private
    done
} > "$tmp"
install -o root -g root -m 600 "$tmp" "$config"

firewall-cmd --permanent --zone="$zone" --add-port=51820/udp >/dev/null
firewall-cmd --permanent --zone=trusted --add-source=10.77.0.0/24 >/dev/null
firewall-cmd --reload >/dev/null
systemctl enable --now wg-quick@wg0

echo "WireGuard is running at 10.77.0.1:51820/udp."
echo "Peer configs (private; send one file only to each friend): $user_home/.config/metin2-wireguard/peers"
echo "Fedora firewall: UDP/51820 in zone $zone; wg0 is in trusted zone."
echo "Next: reserve Fedora LAN IP and forward UDP/51820 on the router to that IP."
echo "Then run: ./launcher.sh coop host vpn --address 10.77.0.1"
