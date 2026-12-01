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

## Hosting through ZeroTier behind CGNAT

When the ISP places the router behind CGNAT, ordinary port forwarding and a
WireGuard server hosted at home cannot accept incoming connections. ZeroTier
gives the host and friends a shared private network, so no public IP or router
port forwarding is needed. The free Personal plan currently allows ten devices
on one network; count the host as one device.

1. Create a network in ZeroTier Central and install ZeroTier on Fedora:

   ```sh
   sudo dnf install -y zerotier-one
   sudo systemctl enable --now zerotier-one
   sudo zerotier-cli join NETWORK_ID
   sudo zerotier-cli listnetworks
   ```

2. In ZeroTier Central, authorize the Fedora device. Note its assigned ZeroTier
   IPv4 address and interface name (`zt…`) from `listnetworks`.
3. Allow only the authorized ZeroTier network to reach the game ports by
   assigning its interface to Fedora's trusted firewall zone:

   ```sh
   sudo firewall-cmd --permanent --zone=trusted --add-interface=ZT_INTERFACE
   sudo firewall-cmd --reload
   ```

4. Host the game on the assigned IPv4 address:

   ```sh
   ./launcher.sh coop host vpn --address ZERO_TIER_IP
   ./launcher.sh coop world-code
   ```

   The game ports and self-registration page bind only to that VPN address.
   Give friends the network ID and the generated `M2COOP1:` code privately.
5. Each friend installs ZeroTier, joins the network ID, and waits for the host
   to authorize their device. They can then register at
   `http://ZERO_TIER_IP:7788/register`, choose their own game credentials, and
   paste the join code into the supplied Windows client's **Join a friend**
   window. In the game they choose the `Online: …` server and use those
   credentials.

The join code contains the host VPN address but no account credentials. Do not
publish a real join code or the private `.m2coop.json` state file. Removing a
friend's device from the network revokes their VPN access. Keep database port
3306 and web-panel ports private.

The helper only removes UPnP forwards it created itself. Remove manual router
forwards yourself after hosting. Never forward port 3306 or the web-panel ports.

## Commands

```text
./launcher.sh coop check
./launcher.sh coop host lan|internet
./launcher.sh coop add NAME
./launcher.sh coop invite LOGIN
./launcher.sh coop world-code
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
