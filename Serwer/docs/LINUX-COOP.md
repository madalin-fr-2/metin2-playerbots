# COOP on Fedora / Linux

The Fedora terminal menu is `./launcher.sh menu`; its COOP option opens the
COOP menu. You can also use `./launcher.sh coop` directly. The game client is
still the supplied Windows client and runs through Wine.

## First LAN session

1. Start the server once with `./launcher.sh` and exit the game client.
2. Check the detected addresses: `./launcher.sh coop check`.
3. Start LAN hosting: `./launcher.sh coop host lan`. This changes the shipped
   `admin/admin` and `test/test` passwords before publishing the game ports;
   save the new passwords printed in the terminal.
4. Create an account and invite for each friend:

   ```sh
   ./launcher.sh coop add Alex
   ./launcher.sh coop invite alex
   ```

   The invite code contains the friend's login and password. Send it privately.
5. On the friend's same-version client, run
   `./launcher.sh join 'M2COOP1:…'`. The client writes `Klient/coop.cfg` and
   starts the game. Both computers must be on the same home network for LAN.

The host must keep the game server running. To stop LAN hosting and return to
local-only ports, run `./launcher.sh coop stop`.

## Internet hosting

Run `./launcher.sh coop host internet`. The helper tries to create TCP port
forwards through UPnP and prints the result. If UPnP is unavailable or refuses
some ports, forward the remaining TCP ports printed by the command in the
router to the Fedora computer's LAN address. The current one-channel package
publishes its configured game range plus the login port.

If the public address is behind CGNAT, direct port forwarding cannot work.
Join the same VPN as your friends, then start with
`./launcher.sh coop host vpn --address IP_VPN`.

## Self-hosted WireGuard for up to 10 friends

This package includes a one-time Fedora setup script. It installs WireGuard,
creates a server interface at `10.77.0.1`, enables it at boot, allows UDP
51820 on the Fedora firewall, trusts only the WireGuard peer subnet, and
creates ten private peer profiles under
`~/.config/metin2-wireguard/peers/`:

```sh
sudo ./Serwer/linux-port/tools/setup-wireguard.sh PUBLIC_IP
```

Use the public IP shown by `./launcher.sh coop check`; replace it if it changes.
Reserve Fedora's LAN address, then forward **UDP 51820 only** through every
router between the internet and Fedora. In the current nested-router setup,
the ZTE F618 forwards UDP 51820 to the OpenWrt router's WAN address, and
OpenWrt forwards UDP 51820 to Fedora. Do not forward the Metin2 TCP ports.
Friends install the official WireGuard app and import one
`friend-NN.conf` each. Keep those files private; each one contains that peer's
private key. The WireGuard server and firewall configuration start
automatically after Fedora reboots.

When friends are connected to WireGuard, host the game with:

```sh
./launcher.sh coop host vpn --address 10.77.0.1
```

Then create their Metin2 accounts and private game invites as described above.
The COOP host binds game ports only to the WireGuard address. If the public IP
changes, update each peer profile's `Endpoint` value to the new address.

The helper only removes UPnP forwards it created itself. Remove manual router
forwards yourself after hosting. Never forward port 3306 or the web-panel ports.

## Commands

```text
./launcher.sh coop check
./launcher.sh coop host lan|internet
./launcher.sh coop add NAME
./launcher.sh coop invite LOGIN
./launcher.sh coop block LOGIN
./launcher.sh coop unblock LOGIN
./launcher.sh coop friends
./launcher.sh coop passwords
./launcher.sh coop stop
./launcher.sh join INVITE_CODE
./launcher.sh stop-local
```

COOP state and generated friend passwords are stored in `Serwer/.m2coop.json`
with owner-only permissions. Do not share that file. Fedora uses a terminal
interface; the native Windows GUI is not ported. Server updates are available
with `./launcher.sh update`; the Windows-only graphical installer and client
updater are not ported. The supplied client remains a Windows executable run
through Wine.
