# Clawprint for Bambu Lab H2C

**Keep your H2C in LAN Only mode and follow your prints from a native iPhone app.** Your printer talks to a small Linux server at home. The camera, job names and printer credentials stay on your network.

- **Follow a print from your Lock Screen.** A Live Activity shows progress and the estimated finish. Opt into push notifications to hear about pauses, failures and finished prints, even when you’re away.
- **Share the camera.** Watch from the app, a browser and Home Assistant at the same time. Clawprint opens one video connection to the H2C for all of them.
- **Plan the next print.** See which spools are loaded, track the balance on untagged rolls and check AMS humidity. You can opt into usage estimates and automatic drying separately.

**[Install on Linux](#install-on-linux)** · [iPhone](#iphone) · [Web dashboard](#web-dashboard) · [Home Assistant](#home-assistant) · [Upgrade](#upgrade) · [Help](#troubleshooting)

> [!NOTE]
> **The installer includes the read-only web dashboard.** The iPhone beta requires a private [TestFlight](https://testflight.apple.com/) invitation, Clawprint 0.2 build 4 or later, and iOS 27 or later. You can use the browser right away.

## How it works

![The H2C sends printer and AMS reports and one camera stream to Clawprint Server on Linux. The iPhone, web browser and Home Assistant connect locally. An optional relay sends progress and alerts through Apple to your phone.](docs/how-it-works.svg)

The server runs in Docker and listens for printer updates while your phone sleeps. On home Wi-Fi you can open the camera, check history or use the controls you’ve enabled in the app. The browser has a read-only view. Home Assistant can use the same camera alongside your existing sensors and automations.

For [optional notifications](SECURITY.md#optional-notifications), the server sends event and progress data to the Clawprint relay, which delivers updates through Apple. You can leave your router’s incoming ports closed. Live video and controls still need a connection to your home network.

## Before you start

- **Choose a Linux server that stays awake** (x86-64 or ARM64). Keep it, the printer and your viewing devices on the same trusted network for setup. Downloads and optional alerts need internet access.
- **Find the H2C’s IPv4 address, serial number and LAN access code** on the printer display. You’ll also need the Linux server’s LAN address. Reserve both addresses in your router if you can. Keep the code private.

### Do I need Developer Mode?

**Leave it off for monitoring.** On the H2C, enable **Settings → LAN Only → LAN Only Liveview** for video if available. [Check the connection](#3-check-the-connection) after setup to see what your firmware supports.

- **Already in LAN Only?** That should be enough for print and AMS status, plus alerts. The camera uses the separate Liveview setting.
- **Using Bambu Handy?** Try monitoring with Handy still connected. Depending on firmware, [local reports and video can work in cloud mode](https://bambubar.app/printers/h2c). Switching to [LAN Only](https://wiki.bambulab.com/en/knowledge-sharing/enable-lan-mode) disconnects Handy.
- **Want to pause prints or control drying?** Plan on LAN Only plus [Developer Mode](https://wiki.bambulab.com/en/knowledge-sharing/enable-developer-mode). It gives local software broader control of the printer. Read [Bambu’s security guidance](https://blog.bambulab.com/firmware-update-introducing-new-authorization-control-system-2/) and [enable controls separately in Clawprint](QUICKSTART.md#options-after-the-test).

## Install on Linux

### 1. Get the installer

Install [Docker Engine](https://docs.docker.com/engine/install/) and its [Compose plugin](https://docs.docker.com/compose/install/linux/) (v2.20 or later). Check that `docker info` and `docker compose version` work on the server. You’ll also need `curl`, `tar` and `sha256sum`.

In a terminal on the server, choose a folder you’ll keep and run the commands below. The [Linux installer](https://github.com/mthole/clawprint-server/releases/download/v0.3.1/clawprint-0.3.1.tar.gz) automatically selects the right image for your CPU.

```sh
curl -fL https://github.com/mthole/clawprint-server/releases/download/v0.3.1/clawprint-0.3.1.tar.gz -o clawprint-0.3.1.tar.gz &&
tar -xzf clawprint-0.3.1.tar.gz &&
cd clawprint-0.3.1
```

### 2. Start the server

In the same terminal, run this command. On the first run, the installer downloads the server image before it asks for the LAN access code.

```sh
./clawprint setup
```

| Prompt | What to enter |
| --- | --- |
| Printer IPv4 address | The **H2C’s address** on your home network. |
| Docker host IPv4 address | The **Linux server’s address** on that network. Press Return if the suggestion matches. These two addresses must be different. |
| Printer serial number | The serial number of the H2C itself. |
| Printer display name | A name you’ll recognize on your phone, or press Return for H2C. |
| LAN access code | The printer’s local access code. Nothing appears as you type. Press Return when done. |

Setup verifies the download and starts the server and camera relay. **Printer controls, automatic drying and usage deductions are off by default.** You can test everything below without starting a print.

### 3. Check the connection

Wait for setup to finish. Give the printer up to a minute to report, then run this in the same folder.

```sh
./clawprint doctor --camera
```

This checks printer reports, retrieves one camera frame and discards it. For status only, run `./clawprint doctor` without `--camera`. With **one four-slot AMS and one AMS HT**, a successful check looks like this.

> HTTPS service OK • certificate pinned<br>
> Printer commands disabled<br>
> Receiving reports • 2 AMS unit(s)<br>
> JPEG received • no image saved

## iPhone

1. Install Clawprint using your [TestFlight](https://apps.apple.com/app/testflight/id899247664) invitation.
2. On the Linux server, expand the terminal window so the entire QR code fits. From the installer folder, run the command below.

   ```sh
   ./clawprint pair
   ```

3. Open **Clawprint → Scan pairing code** on your iPhone. Allow Camera and Local Network access and scan the QR code from inside Clawprint.
4. Check the printer name, pinch to zoom in full-screen video and tap a spool for details. Close and reopen the app to confirm it reconnects.

Each QR code works once and expires in five minutes. Run the command again for another phone. Keep codes out of screenshots and messages.

### Notifications

Choose **Turn On** after pairing and allow notifications in iOS, or opt in later on your home Wi-Fi.

1. Open **Clawprint → … → Settings → Print notifications**.
2. Turn it on and tap **Send Test Notification**. Look for **Clawprint test**. You can do this with the printer idle and controls off.
3. Allow **Live Activities** in iPhone Settings. The next print will show progress on the Lock Screen.

Leave the server awake and online. [See what’s shared](SECURITY.md#optional-notifications).

## Web dashboard

For a desk monitor or tablet, run this in the installer folder.

```sh
./clawprint web
```

1. Open the **HTTPS address** printed in the terminal. The installer creates a local certificate. If the browser warns about it, compare its SHA-256 fingerprint with the one in the terminal before continuing. Stop if they differ or you can’t verify the certificate.
2. Enter the **browser code** within five minutes. It works once. Run the command again for another browser.
3. Watch the camera, open it full screen, follow the current job and check temperatures and spool details. The dashboard stays read-only even if you’ve enabled iPhone controls.

The browser stays signed in for 30 days. Sign out on shared computers. Use `./clawprint viewers` to list browsers and camera clients, then `./clawprint viewers revoke ID` to remove one.

## Home Assistant

Keep your existing printer sensors, humidity graphs and automations. To show the shared video on your dashboard, give Home Assistant its own camera-only account.

```sh
./clawprint camera homeassistant
```

1. In **Settings → Devices & services → Add integration**, choose [Generic Camera](https://www.home-assistant.io/integrations/generic/).
2. Enter **Stream source**, **Username** and **Password** in their separate fields. Choose **Basic** authentication over HTTPS. The password appears once. Keep it out of dashboard YAML.
3. Leave **Still image URL** blank for the first test. Home Assistant can make snapshots from the stream. The first image after the camera goes idle can take several seconds.
4. Check the preview, then select the new camera on the dashboard’s picture card and set **Camera view** to **Live**. Keep the original camera available while you verify playback.
5. If your notifications include photos, point those images at the new camera too. Close old direct camera views so they stop using printer connections.

For faster snapshots, enter the **Still image URL** from the terminal if Home Assistant trusts the server certificate. [More camera options](QUICKSTART.md#home-assistant)

This account can only read the camera. Remove its access with `./clawprint viewers revoke camera-homeassistant`.

If you use automatic drying or filament deductions, let one system handle each task so both systems don’t act on the same report.

## Upgrade

[Download and extract](#1-get-the-installer) the new installer next to the existing folder on the **same Linux server**. Keep your existing volumes and pairing. If you use notifications, update the app in TestFlight to 0.2 build 4 or later.

Between prints, back up the previous folder and volumes. From the directory containing both folders, set `old` to your existing version (0.1.0, 0.2.0, 0.2.1 or 0.3.0) and run the following commands.

```sh
old=clawprint-0.3.0
"$old/clawprint" stop &&
cp -p "$old/.env" clawprint-0.3.1/.env &&
cd clawprint-0.3.1 &&
./clawprint start &&
./clawprint doctor --camera
```

Open the app and confirm it reconnects. Use `./clawprint web` for the [new browser dashboard](#web-dashboard). If you customized the old Compose file, review [the upgrade notes](ARCHITECTURE.md#persistence-and-updates) first.

## Troubleshooting

<details>
<summary>Print notifications are missing</summary>

First [upgrade both sides](#upgrade) if the server predates 0.2.1 or the phone is on build 3 or earlier. Connect the iPhone to home Wi-Fi for setup. Allow notifications in iPhone Settings, check Focus and Notification Center, then retry the test after 30 seconds. Both devices need outbound HTTPS to `clawprint-push.crashprone.com`. No router ports need to be opened. [More help](QUICKSTART.md#notifications)

</details>

<details>
<summary>Terminal can’t find the installer</summary>

Run `ls` in Terminal. You should see `clawprint` and `compose.yaml`. If you downloaded the source by mistake, use the [Linux installer](#1-get-the-installer).

</details>

<details>
<summary>Docker isn’t available</summary>

Start Docker Engine on the Linux server. Check that `docker info` and `docker compose version` work on the computer running the server.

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
git checkout v0.3.1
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
python3 Tests/Smoke/test_viewers.py
```

The last two tests run isolated simulated printers on loopback. They check pairing, viewer permissions, simultaneous playback over a single upstream connection, idle shutdown, revocation and restarts. The fixture generates a video pattern locally and uses synthetic reports. Run the stack test on a development machine with an available Docker subnet.

</details>

## License

MIT. See [LICENSE](LICENSE) and [third-party notices](NOTICE.md). This is an independent project and is unaffiliated with Bambu Lab.
