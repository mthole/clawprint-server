# Clawprint for Bambu Lab H2C

**Keep your H2C in LAN Only mode and still know when your print is done.** Clawprint puts the camera, print progress and AMS on your iPhone. Turn on alerts to hear about a pause or a failed print even when you’re away.

- **Check the first layer** from the couch. Tap the live camera and pinch to see whether the corners are lifting.
- **See what’s on each spool** before you start the next job. Check AMS humidity, tap a roll for details or enter a balance for filament without a tag.
- **Follow a long print on the Lock Screen.** A Live Activity shows progress and the estimated finish. Get a notification when it’s time to pick up your print.

**[Download ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.1/clawprint-0.2.1.zip)** · [Mac](#mac) · [Linux](#linux) · [Notifications](#notifications) · [Upgrade](#upgrade) · [Help](#troubleshooting)

## How it works

One Mac or Linux computer runs Clawprint Server in Docker. It stays connected to the printer while your phone sleeps, keeps a local print history and streams video when you open the camera.

![The H2C and AMS send status and video to Clawprint Server at home. The iPhone connects over home Wi-Fi. An optional Clawprint relay sends alerts and Live Activities through Apple.](docs/how-it-works.svg)

Your iPhone connects directly over home Wi-Fi for video, history and controls. If you turn on notifications, the [Clawprint relay](SECURITY.md#optional-notifications) sends alerts and Live Activities through Apple, even away from home. Video, filenames and printer credentials stay on your network.

**No Home Assistant, port forwarding or Apple developer account required.**

> [!NOTE]
> **The server is public. The iPhone app is invite-only.** You can install the server and test the camera now. To pair a phone, you’ll need an invitation to Clawprint 0.2 (build 4 or later) in [TestFlight](https://testflight.apple.com/) and an iPhone running iOS 27 or later.

## Before you start

- **Choose a computer that can stay awake.** Keep it, the printer and your iPhone on the same trusted home network for setup. Downloads and optional alerts need internet access.
- **Find the printer’s IPv4 address, serial number and LAN access code.** Look on the printer display. Your router’s connected devices list can also show the addresses of the printer and computer. Keep the code private.

### Do I need Developer Mode?

**Leave it off for monitoring.** On the H2C, enable **Settings → LAN Only → LAN Only Liveview** for video if available. [Check the connection](#3-check-the-connection) after setup to see what your firmware supports.

- **Already in LAN Only?** That should be enough for print and AMS status, plus alerts. The camera uses the separate Liveview setting.
- **Using Bambu Handy?** Try monitoring with Handy still connected. Depending on firmware, [local reports and video can work in cloud mode](https://bambubar.app/printers/h2c). Switching to [LAN Only](https://wiki.bambulab.com/en/knowledge-sharing/enable-lan-mode) disconnects Handy.
- **Want to pause prints or control drying?** Plan on LAN Only plus [Developer Mode](https://wiki.bambulab.com/en/knowledge-sharing/enable-developer-mode). It gives local software broader control of the printer. Read [Bambu’s security guidance](https://blog.bambulab.com/firmware-update-introducing-new-authorization-control-system-2/) and [enable controls separately in Clawprint](QUICKSTART.md#options-after-the-test).

## 1. Get the installer

Follow the steps for **one** computer. The installer picks the right server image for your computer.

### Mac

1. Install and open [Docker Desktop for Mac](https://docs.docker.com/desktop/setup/install/mac-install/). Wait for Docker to start.
2. [Download the installer ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.1/clawprint-0.2.1.zip). Double-click it if needed. Move the extracted `clawprint-0.2.1` folder somewhere you’ll keep it.
3. Open **Terminal**. Type `cd` followed by a space, drag that folder into Terminal and press **Return**.
4. Continue with [step 2](#2-start-the-server).

### Linux

1. On your home server, install [Docker Engine](https://docs.docker.com/engine/install/) and its [Compose plugin](https://docs.docker.com/compose/install/linux/) (v2.20 or later). You’ll also need `curl` and `tar`.
2. Open a terminal on that server or connect over SSH. Check that `docker info` and `docker compose version` work.
3. In a directory you’ll keep, run the commands below. Use the copy button to get the full download link.

```sh
curl -fL https://github.com/mthole/clawprint-server/releases/download/v0.2.1/clawprint-0.2.1.tar.gz -o clawprint-0.2.1.tar.gz
tar -xzf clawprint-0.2.1.tar.gz
cd clawprint-0.2.1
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

This checks printer reports, retrieves one camera frame and discards it. For status only, run `./clawprint doctor` without `--camera`. With **one four-slot AMS and one AMS HT**, a successful check looks like this.

> HTTPS service OK • certificate pinned<br>
> Printer commands disabled<br>
> Receiving reports • 2 AMS unit(s)<br>
> JPEG received • no image saved

**Waiting for an iPhone invite?** You’re done for now. Leave Docker running. You can close Terminal and return to the same folder when you have the app.

## 4. Pair your iPhone

1. Open your private invitation and install Clawprint through [TestFlight](https://apps.apple.com/app/testflight/id899247664).
2. On the computer, maximize the terminal window so the entire QR code fits. From the `clawprint-0.2.1` folder, run the command below.

   ```sh
   ./clawprint pair
   ```

3. On the iPhone, open **Clawprint → Scan pairing code** and scan the code from inside the app. Allow Camera and Local Network access when prompted.
4. Tap the camera to go full screen, pinch to zoom, then close the camera and tap a spool for details. Close and reopen the app to confirm it reconnects.

Each QR code is **single-use and expires in five minutes**. Run the command again for a fresh code or another phone. Keep the code out of screenshots and messages. On a trusted Mac with Universal Clipboard, you can also run `./clawprint pair --text | pbcopy` and tap **Paste** in Clawprint.

## Notifications

On **server 0.2.1** and **TestFlight 0.2 build 4** or later, choose **Turn On** after pairing and allow notifications in iOS. You can also opt in later.

1. On your home Wi-Fi, open **Clawprint → … → Settings → Print notifications**.
2. Turn it on and tap **Send Test Notification**. Look for **Clawprint test** on your iPhone. This works with printer controls disabled and no print running.
3. For progress on the Lock Screen, allow **Live Activities** in iPhone Settings. A real print starts the activity.

Leave the computer awake and online. Alerts can reach you away from home. Viewing video and using controls still requires a connection to your home network. The optional hosted relay handles notification identifiers, event types and progress. Printer credentials, filenames and video stay local. [See what’s shared](SECURITY.md#optional-notifications).

## Upgrade

For notifications, use **server 0.2.1 and iPhone build 4** or later. Earlier beta versions use a retired notification address or offer local monitoring only. Update Clawprint in TestFlight and extract the new installer next to the old folder on the **same computer**.

Between prints, back up your old folder and Docker volumes. In the folder containing both installers, run the commands below. Change the first line to `old=clawprint-0.1.0` if that’s your current version.

```sh
old=clawprint-0.2.0
"$old/clawprint" stop &&
cp -p "$old/.env" clawprint-0.2.1/.env &&
cd clawprint-0.2.1 &&
./clawprint start &&
./clawprint doctor --camera
```

Keep the same Docker project and volumes. Skip setup and pairing. Open **Print notifications** on your iPhone and send a test after upgrading. If you customized the old Compose file, review [the upgrade notes](ARCHITECTURE.md#persistence-and-updates) first.

## Troubleshooting

<details>
<summary>Print notifications are missing</summary>

First [upgrade both sides](#upgrade) if the server predates 0.2.1 or the phone is on build 3 or earlier. Connect the iPhone to home Wi-Fi for setup. Allow notifications in iPhone Settings, check Focus and Notification Center, then retry the test after 30 seconds. Both devices need outbound HTTPS to `clawprint-push.crashprone.com`. No router ports need to be opened. [More help](QUICKSTART.md#notifications)

</details>

<details>
<summary>Terminal can’t find the installer</summary>

Run `ls` in Terminal. You should see `clawprint` and `compose.yaml`. If you downloaded the source by mistake, use the [installer ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.1/clawprint-0.2.1.zip).

</details>

<details>
<summary>Docker isn’t available</summary>

Open Docker Desktop on the Mac or start Docker Engine on Linux. Check that `docker info` and `docker compose version` work on the computer running the server.

</details>

<details>
<summary>Mac setup reports an unbound variable</summary>

Download the [current installer ZIP](https://github.com/mthole/clawprint-server/releases/download/v0.2.1/clawprint-0.2.1.zip) again.

</details>

<details>
<summary>No recent printer status</summary>

Check the two IPs, printer serial, LAN access code and printer settings. Run `./clawprint setup` again to correct the same printer’s settings.

</details>

<details>
<summary>Reports work but the camera doesn’t</summary>

Run `./clawprint doctor` to check reports alone. If those pass, check **LAN Only Liveview** on the H2C, close other camera viewers and retry `./clawprint doctor --camera`. You can pair and use status and alerts while you troubleshoot video.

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
git checkout v0.2.1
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
