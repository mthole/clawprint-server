# Clawprint for Bambu Lab H2C

Watch a print and check how much filament is left on each AMS spool from your iPhone. The Clawprint server runs on a Mac or Linux computer at home. **You don’t need Home Assistant.**

**[Download ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.0/clawprint-0.2.0.zip)** · [Mac](#mac) · [Linux](#linux) · [Notifications](#notifications) · [Upgrade](#upgrade) · [Help](#troubleshooting)

> [!NOTE]
> **The server is public. The iPhone app is invite-only.** You can install the server and test the camera now. To pair a phone, you’ll need an invitation to Clawprint 0.2 (build 3 or later) in [TestFlight](https://testflight.apple.com/) and an iPhone running iOS 27 or later.

## Before you start

- **Choose a computer that can stay awake.** Keep it, the printer and your iPhone on the same trusted home network. Setup needs internet access for downloads. Print alerts away from home are optional.
- **Check the printer settings.** This beta uses [LAN Only](https://wiki.bambulab.com/en/knowledge-sharing/enable-lan-mode), LAN live view and [Developer Mode](https://wiki.bambulab.com/en/knowledge-sharing/enable-developer-mode). On the H2C display, look under **Settings → LAN Only**. If you’re switching from cloud mode, read Bambu’s warnings first. **Bambu Handy is unavailable in LAN Only mode.** Developer Mode allows local software to control the printer. Keep the printer and server off the public internet.
- **Find the printer’s IPv4 address, serial number and LAN access code.** Look on the printer display. Your router’s connected devices list can also show the addresses of the printer and computer. Keep the code private.

## 1. Get the installer

Follow the steps for **one** computer. The installer picks the right server image for your computer.

### Mac

1. Install and open [Docker Desktop for Mac](https://docs.docker.com/desktop/setup/install/mac-install/). Wait for Docker to start.
2. [Download the installer ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.0/clawprint-0.2.0.zip). Double-click it if needed. Move the extracted `clawprint-0.2.0` folder somewhere you’ll keep it.
3. Open **Terminal**. Type `cd` followed by a space, drag that folder into Terminal and press **Return**.
4. Continue with [step 2](#2-start-the-server).

### Linux

1. On your home server, install [Docker Engine](https://docs.docker.com/engine/install/) and its [Compose plugin](https://docs.docker.com/compose/install/linux/) (v2.20 or later). You’ll also need `curl` and `tar`.
2. Open a terminal on that server or connect over SSH. Check that `docker info` and `docker compose version` work.
3. In a directory you’ll keep, run the commands below. Use the copy button to get the full download link.

```sh
curl -fL https://github.com/mthole/clawprint-server/releases/download/v0.2.0/clawprint-0.2.0.tar.gz -o clawprint-0.2.0.tar.gz
tar -xzf clawprint-0.2.0.tar.gz
cd clawprint-0.2.0
```

## 2. Start the server

In the same terminal, run this command. On the first run, the installer downloads the server image before it asks for the LAN access code.

```sh
./clawprint setup
```

| Prompt | What to enter |
| --- | --- |
| Printer IPv4 address | The **H2C’s address** on your home network. |
| Docker host IPv4 address | The **Mac or Linux computer’s address** on that network. Press Return if the suggestion matches. These two addresses must be different. |
| Printer serial number | The serial number of the H2C itself. |
| Printer display name | A name you’ll recognize on your phone, or press Return for H2C. |
| LAN access code | The printer’s local access code. Nothing appears as you type. Press Return when done. |

Setup verifies the download and starts the server and camera relay. **Printer controls, automatic drying and usage deductions are off by default.** You can test everything below without starting a print.

## 3. Check the connection

Wait for setup to finish. Give the printer up to a minute to report, then run this in the same folder.

```sh
./clawprint doctor --camera
```

The check confirms that a camera frame arrived, then discards it. With **one four-slot AMS and one AMS HT**, a successful check looks like this.

> HTTPS service OK • certificate pinned<br>
> Printer commands disabled<br>
> Receiving reports • 2 AMS unit(s)<br>
> JPEG received • no image saved

**Waiting for an iPhone invite?** You’re done for now. Leave Docker running. You can close Terminal and return to the same folder when you have the app.

## 4. Pair your iPhone

1. Open your private invitation and install Clawprint through [TestFlight](https://apps.apple.com/app/testflight/id899247664).
2. On the computer, maximize the terminal window so the entire QR code fits. From the `clawprint-0.2.0` folder, run the command below.

   ```sh
   ./clawprint pair
   ```

3. On the iPhone, open **Clawprint → Scan pairing code** and scan the code from inside the app. Allow Camera and Local Network access when prompted.
4. Tap the camera to go full screen, pinch to zoom, then close the camera and tap a spool for details. Close and reopen the app to confirm it reconnects.

Each QR code is **single-use and expires in five minutes**. Run the command again for a fresh code or another phone. Keep the code out of screenshots and messages. On a trusted Mac with Universal Clipboard, you can also run `./clawprint pair --text | pbcopy` and tap **Paste** in Clawprint.

## Notifications

On **server 0.2.0** and **TestFlight 0.2 build 3** or later, choose **Turn On** after pairing and allow notifications in iOS. You can also opt in later.

1. On your home Wi-Fi, open **Clawprint → … → Settings → Print notifications**.
2. Turn it on and tap **Send Test Notification**. Look for **Clawprint test** on your iPhone. This works with printer controls disabled and no print running.
3. For progress on the Lock Screen, allow **Live Activities** in iPhone Settings. A real print starts the activity.

Leave the computer awake and online. Alerts can reach you away from home. Viewing video and using controls still requires a connection to your home network. The optional hosted relay handles notification identifiers, event types and progress. Printer credentials, filenames and video stay local. [See what’s shared](SECURITY.md#optional-notifications).

## Upgrade

Already paired with 0.1.0? Update Clawprint in TestFlight. On the **same Docker host**, extract the new installer alongside the old one. Between prints, back up the old folder and Docker volumes. From the parent folder, run these commands if the two folders still have their original names.

```sh
./clawprint-0.1.0/clawprint stop
cp -p clawprint-0.1.0/.env clawprint-0.2.0/.env
cd clawprint-0.2.0
./clawprint start
./clawprint doctor --camera
```

Keep the same Docker project and volumes. Skip setup and pairing. Your existing phones can now opt in from Settings. If you customized the old Compose file, review [the upgrade notes](ARCHITECTURE.md#persistence-and-updates) first.

## Troubleshooting

<details>
<summary>Print notifications are missing</summary>

Check the app and server versions above. Connect the iPhone to home Wi-Fi for setup. Allow notifications in iPhone Settings, check Focus and Notification Center, then retry the test after 30 seconds. Both devices need outbound HTTPS to `push.highstormlabs.com`. No router ports need to be opened. [More help](QUICKSTART.md#notifications)

</details>

<details>
<summary>Terminal can’t find the installer</summary>

Run `ls` in Terminal. You should see `clawprint` and `compose.yaml`. If you downloaded the source by mistake, use the [installer ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.0/clawprint-0.2.0.zip).

</details>

<details>
<summary>Docker isn’t available</summary>

Open Docker Desktop on the Mac or start Docker Engine on Linux. Check that `docker info` and `docker compose version` work on the computer running the server.

</details>

<details>
<summary>Mac setup reports an unbound variable</summary>

Download the [current installer ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.0/clawprint-0.2.0.zip) again.

</details>

<details>
<summary>No recent printer status</summary>

Check the two IPs, printer serial, LAN access code and printer settings. Run `./clawprint setup` again to correct the same printer’s settings.

</details>

<details>
<summary>Reports work but the camera doesn’t</summary>

Check LAN live view on the printer. Close other live viewers, then retry `./clawprint doctor --camera`.

</details>

<details>
<summary>The iPhone won’t connect</summary>

Check Wi-Fi and Local Network permission. Avoid guest Wi-Fi. Allow TCP 8443 from the phone to the computer and generate a fresh QR code.

</details>

## Stop and restart

Run these commands from the installer folder. Keep the folder and its hidden `.env` file.

- `./clawprint status` shows the server and camera relay.
- `./clawprint stop` stops both services.
- `./clawprint start` brings them back with the same settings.

Pairings and inventory live in Docker volumes. **Deleting the volumes erases that data.**

## More features

You can view job history, check AMS temperature and humidity, and edit local balances for spools that don’t report an amount.

- [Manage devices, opt into controls or troubleshoot the network](QUICKSTART.md)
- [Review security and data storage](SECURITY.md)
- [Understand the architecture, limitations and upgrade process](ARCHITECTURE.md)
- [Explore the Swift printer library](https://github.com/mthole/BambuKit)

This pilot targets one H2C per installation. The portable package has been tested with simulated H2C reports and video on Linux amd64 and arm64. Firmware and network setups vary. If you report a problem, include the failed step, host type, firmware and AMS count. Omit serial numbers, access codes, QR codes, camera images and full logs.

<details>
<summary>Build from source and run the tests</summary>

```sh
git clone https://github.com/mthole/clawprint-server.git
cd clawprint-server
git checkout v0.2.0
./clawprint build
./clawprint setup
```

The Dockerfile pins the Swift dependencies through `Package.resolved`. The build context uses an allowlist. To run the checks from a source checkout, use Swift 6.3, Python 3.10+ and Docker Compose.

```sh
swift test -j 3
python3 Tests/Smoke/test_installer.py
python3 Tests/Smoke/test_usage.py
./clawprint build
python3 Tests/Smoke/test_stack.py
```

The last test runs an isolated, loopback-only simulated printer, camera and two clients. It checks TLS, pairing, video, feature gates, revocation, restarts and cleanup. The fixture generates a video pattern locally and uses synthetic reports. Run the stack test on a development machine with an available Docker subnet.

</details>

## License

MIT. See [LICENSE](LICENSE) and [third-party notices](NOTICE.md). This is an independent project and is unaffiliated with Bambu Lab.
