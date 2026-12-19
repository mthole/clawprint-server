# Clawprint for Bambu Lab printers

**Keep your Bambu Lab printer in LAN Only mode and follow your prints from a native iPhone app.** Your printer talks to a small Linux server at home. The camera, job names and printer credentials stay on your network.

- **Follow a print from your Lock Screen.** A Live Activity shows progress and the estimated finish. Opt into push notifications to hear about pauses, failures and finished prints, even when you’re away.
- **Share the camera.** Watch from the app, a browser and Home Assistant at the same time. Everyone shares one camera connection per printer.
- **Plan the next print.** See which spools are loaded, track the balance on untagged rolls and check AMS humidity. Get an early warning if a print is likely to run out. You can opt into usage estimates and automatic drying separately.

**[Install on Linux](#install-on-linux)** · [iPhone](#iphone) · [Web dashboard](#web-dashboard) · [Home Assistant](#home-assistant) · [Filament check](#will-this-print-run-out) · [Upgrade](#upgrade) · [Help](#troubleshooting)

> [!NOTE]
> **The installer includes the web dashboard.** Start in your browser right away. The iPhone beta requires a private [TestFlight](https://testflight.apple.com/) invitation and iOS 27 or later. Use Clawprint 0.2 build 9 or later for multiple printers and Lock Screen warnings.

**Already using Clawprint?** [Upgrade to 0.7.1](#upgrade) between prints. Keep the same pairing. A single printer opens directly. One Linux server can also monitor [up to four compatible printers](#add-another-printer).

## How it works

![Each printer sends status reports and a shared camera feed to Clawprint Server on Linux. The iPhone, web browser and Home Assistant connect locally. An optional relay sends progress and alerts through Apple to your phone.](docs/how-it-works.svg)

The server runs in Docker and listens for printer updates while your phone sleeps. On home Wi-Fi you can open the camera, check history or use the controls you’ve enabled in the app. Pair a read-only browser for a shared display, or give your own browser access to spool edits and printer controls. The optional Home Assistant integration adds camera, spool balances, humidity, drying status and print events alongside your existing sensors and automations.

For [optional notifications](SECURITY.md#optional-notifications), the server sends event and progress data to the Clawprint relay, which delivers updates through Apple. You can leave your router’s incoming ports closed. Live video and controls still need a connection to your home network.

## Before you start

- **Choose a Linux server that stays awake** (x86-64 or ARM64). Keep it, the printer and your viewing devices on the same trusted network for setup. Downloads and optional alerts need internet access.
- **Find the printer’s IPv4 address, serial number and LAN access code** on the printer display. You’ll also need the Linux server’s LAN address. Reserve both addresses in your router if you can. Keep the code private.

### Do I need Developer Mode?

**Leave it off for monitoring.** On the H2C, enable **Settings → LAN Only → LAN Only Liveview** for video if available. [Check the connection](#3-check-the-connection) after setup to see what your firmware supports.

- **Already in LAN Only?** That should be enough for print and AMS status, plus alerts. Some models have a separate Liveview setting.
- **Using Bambu Handy?** Try monitoring with Handy still connected. Depending on firmware, [local reports and video can work in cloud mode](https://bambubar.app/printers/h2c). Switching to [LAN Only](https://wiki.bambulab.com/en/knowledge-sharing/enable-lan-mode) disconnects Handy.
- **Want to pause prints or control drying?** Plan on LAN Only plus [Developer Mode](https://wiki.bambulab.com/en/knowledge-sharing/enable-developer-mode). It gives local software broader control of the printer. Read [Bambu’s security guidance](https://blog.bambulab.com/firmware-update-introducing-new-authorization-control-system-2/) and [enable controls separately in Clawprint](QUICKSTART.md#options-after-the-test).

## Install on Linux

### 1. Get the installer

Install [Docker Engine](https://docs.docker.com/engine/install/) and its [Compose plugin](https://docs.docker.com/compose/install/linux/) (v2.20 or later). Check that `docker info` and `docker compose version` work on the server. You’ll also need `curl`, `tar` and `sha256sum`.

In a terminal on the server, choose a folder you’ll keep and run the commands below. The [Linux installer](https://github.com/mthole/clawprint-server/releases/download/v0.7.1/clawprint-0.7.1.tar.gz) automatically selects the right image for your CPU.

```sh
curl -fL https://github.com/mthole/clawprint-server/releases/download/v0.7.1/clawprint-0.7.1.tar.gz -o clawprint-0.7.1.tar.gz &&
echo '65e9d65c4a9b9eb1ef20b14a3df8580b7523b09cc7de6b25cdd0934205a9cfc1  clawprint-0.7.1.tar.gz' | sha256sum -c - &&
tar -xzf clawprint-0.7.1.tar.gz &&
cd clawprint-0.7.1
```

### 2. Start the server

In the same terminal, run this command. On the first run, the installer downloads the server image before it asks for the LAN access code.

```sh
./clawprint setup
```

| Prompt | What to enter |
| --- | --- |
| Printer IPv4 address | The **printer’s address** on your home network. |
| Docker host IPv4 address | The **Linux server’s address** on that network. Press Return if the suggestion matches. These two addresses must be different. |
| Printer serial number | The serial number on the printer itself. |
| Printer display name | A name you’ll recognize on your phone, such as Workshop. |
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

1. Open **Clawprint → … → Settings → Notifications**.
2. Turn on **Print notifications** and tap **Send Test Notification**. Look for **Clawprint test**. You can do this with the printer idle and controls off.
3. Allow **Live Activities** in iPhone Settings. The next print will show progress on the Lock Screen.

In build 9 or later, the Live Activity replaces the ETA with a warning when the printer needs help. For example, an empty AMS slot can show **Purging** while the printer is still moving, then **Refill** when it pauses. Tap the activity to open that printer. The ETA returns when the problem clears, even if the percentage hasn't changed.

The optional push relay shows a short warning category on the Lock Screen. Detailed messages, fault codes and slot names stay on the local connection. Open **… → Print history & alerts** for details. Three H2C mainboard codes without descriptions appear in **Mainboard diagnostics** during normal operation. A pause, failure, print error or specific warning message brings them back into the alert list.

In **Settings → Notifications**, open **Default alert types** or **Alert types** and choose which events should reach this iPhone. For example, leave **Paused for a refill** on and turn **Runout detected** off to hear about a filament change only when the printer needs you. Other phones, Live Activities and print history keep their own behavior.

**Check the first layer** waits for 15 seconds of continued printing after the layer counter changes from 1 to 2. It asks you to look for lifting or gaps. A pause, inspection or gap in printer reports can delay or skip the reminder.

In **Settings → Personality**, choose a personality for the selected printer. A setup admin can share a pack with all its iPhone and browser viewers or choose Quiet. Other packs stay on the phone. Earlier builds keep the choice local. [See how sharing works](QUICKSTART.md#choose-a-printer-personality).

Leave the server awake and online. [See what’s shared](SECURITY.md#optional-notifications).

## Web dashboard

For a desk monitor or tablet, run this in the installer folder.

```sh
./clawprint web
```

1. Open the **HTTPS address** printed in the terminal. The installer creates a local certificate. If the browser warns about it, compare its SHA-256 fingerprint with the one in the terminal before continuing. Stop if they differ or you can’t verify the certificate.
2. Enter the **browser code** within five minutes. It works once. Run the command again for another browser.
3. Watch the camera, open it full screen, follow the current job and check temperatures and spool details. A viewer stays read-only even if printer controls are on.

**To make changes from a trusted computer**, run `./clawprint web --edit` on the server. Choose **Editor** at sign-in or click **View only** on an existing dashboard, then enter the new code. Each browser needs its own pairing. An upgrade keeps every existing viewer read-only.

- Click a spool to set its remaining grams or percentage, replace it, or move it to storage. Open an alert to dismiss or restore it across Clawprint. The printer can still report a dismissed condition.
- With [printer controls enabled](QUICKSTART.md#options-after-the-test), you can also pause, resume or stop a job, change the chamber light, control drying and assign supported profiles to untagged rolls while idle. Review and confirm the requested change, then watch for the printer to report it.

The browser stays signed in for 30 days. Sign out on shared computers. Use `./clawprint viewers` to list browsers and camera clients, then `./clawprint viewers revoke ID` to remove one.

### Camera startup

One stream serves every Clawprint viewer. On a fresh install the server opens it on demand. If you check often, keep a few seconds of video in memory to start playback faster. Choose the setting once on the Linux server. It applies to the iPhone, browser and Home Assistant.

| Run in the installer folder | When the server keeps video ready |
| --- | --- |
| `./clawprint camera-mode on-demand` | Only while viewers need it, plus a short idle timeout. This is the default. |
| `./clawprint camera-mode printing` | Throughout a print, including pauses. Between jobs it opens on demand. |
| `./clawprint camera-mode always` | Whenever the printer camera is reachable, including while the printer is idle. |

Run `./clawprint camera-mode` to check your setting. Changing it briefly restarts the relay. **Always** uses continuous local bandwidth and one camera slot. The live buffer stays in RAM. [Event snapshots](SECURITY.md#trust-boundaries) are handled separately.

## Home Assistant

Add the [Clawprint integration](https://github.com/mthole/clawprint-homeassistant) to put the camera, AMS humidity and drying temperatures, spool balances and print events on your dashboard. It reads the same data as the app with a separate viewer account.

1. Install the integration on your Home Assistant host and restart Home Assistant Core.
2. In the Clawprint Server folder, run `./clawprint homeassistant home`. Keep the code private.
3. In **Settings → Devices & services → Add integration → Clawprint**, paste that code. Check **Live camera** and a spool reading. Try the [example dashboard](https://github.com/mthole/clawprint-homeassistant#example-dashboard).

Keep your existing Bambu sensors and controls as needed. Choose a single owner for each drying policy, inventory deduction and notification. For video alone, the built-in [Generic Camera option](QUICKSTART.md#camera-only) also works.

## Will this print run out?

Enter the original net weight and current balance for each untagged spool in the app or an editor browser. Enable optional file access on your server with `./clawprint usage on`. When Clawprint can match a slice to the current job, it compares the grams needed in each bay with that roll’s available estimate. The web dashboard flags shortages and opted-in phones can receive a warning. Missing data stays unknown.

**Internal storage can hide a print from the server.** The [optional Bambu Studio helper](QUICKSTART.md#prints-on-internal-storage) can supply the matching estimate over SSH. It sends a hash of the job title, plate, layer count, time and weights. The model stays on your computer.

Choose automatic deductions separately in **Filament & drying** on the phone. Clawprint updates a tracked roll once the print finishes successfully.

**Changed a spool mid-print?** Open the affected spool before the job finishes. If you use iPhone build 4 or 5, use the [web editor](#web-dashboard) to confirm the swap. With a verified runout and layer data, Clawprint can mark the old roll empty and deduct just the estimated usage after the swap. [Choose the right weight and confirm the estimate](QUICKSTART.md#after-a-runout).

## Upgrade

**Already paired? Keep the app installed.** Upgrade the server on the same Linux host, then update Clawprint in TestFlight. Keep the original installer folder and Docker volumes. Skip `setup`, `pair` and `rotate`.

These commands cover standard installs from 0.1 through 0.7.0 with the default `clawprint` project. If you changed Compose, use a different project name or run a development build, review [the migration notes](ARCHITECTURE.md#moving-from-060) first.

**Using automatic drying?** Server 0.7.1 recognizes idle AMS 2 Pro units that 0.7.0 could miss. If you enabled auto-dry, an eligible unit can start after a fresh 30 minutes above your threshold. Existing holds stay in place. Check **… → Filament & drying → Auto-dry** before switching, and review each selected unit after reconnecting.

If your old version hides the unit and you want to keep heating off, turn off Auto-dry before upgrading. If the whole Auto-dry tab is missing, you can run `./clawprint controls off` in the old folder between prints. This restarts monitoring, disables controls for all printers and clears automatic drying and queued profile changes. Re-enable only the features you want after the upgrade.

### 1. Download while the old server runs

Open a terminal **inside your current Clawprint folder**, where `./clawprint status` works. The commands use your current folder, so you do not have to edit a version number. The new folder goes beside it. Run each block as a whole, including the parentheses.

```sh
(
  set -eu
  test -f .env && test -x ./clawprint || { echo "Open your current Clawprint folder first."; exit 1; }
  cd ..
  test ! -e clawprint-0.7.1 || { echo "The new folder already exists. Check it before continuing."; exit 1; }
  curl -fL https://github.com/mthole/clawprint-server/releases/download/v0.7.1/clawprint-0.7.1.tar.gz -o clawprint-0.7.1.tar.gz
  echo '65e9d65c4a9b9eb1ef20b14a3df8580b7523b09cc7de6b25cdd0934205a9cfc1  clawprint-0.7.1.tar.gz' | sha256sum -c -
  tar -xzf clawprint-0.7.1.tar.gz
  ./clawprint-0.7.1/clawprint prepare
)
```

### 2. Switch between prints

Wait for the printer and any drying cycles to finish. Close open editors. In the **same terminal and original folder**, run the following block. It stops monitoring briefly, saves the two volumes in a private archive, then starts the upgrade. The backup contains access credentials and images. Keep it local and protected.

```sh
(
  set -eu
  umask 077
  new=../clawprint-0.7.1
  test -f .env && test -x "$new/clawprint" && test ! -e "$new/.env" || { echo "Check the old and new folders."; exit 1; }
  server=$(docker compose --env-file .env -f compose.yaml ps -q server)
  test -n "$server" || { echo "The old server needs to be running."; exit 1; }
  test "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$server")" = clawprint
  test "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$server")" = "$(pwd -P)"
  docker volume inspect clawprint_data clawprint_printer >/dev/null
  "$new/clawprint" prepare
  cp -p .env "$new/.env"
  backup=$(mktemp -d ./before-0.7.1.XXXXXX)
  ./clawprint stop
  docker run --rm --network none --read-only --entrypoint tar \
    -v clawprint_data:/data:ro -v clawprint_printer:/printer:ro \
    clawprint-server:0.7.1 -C / -czf - data printer > "$backup/volumes.tar.gz"
  tar -tzf "$backup/volumes.tar.gz" >/dev/null
  echo "Backup verified in $backup"
  cd "$new"
  ./clawprint start
  ./clawprint printers
  ./clawprint doctor --camera
)
```

### 3. Check the phone

1. In **TestFlight → Clawprint**, tap **Update** for **0.2 (9)** or later. Open Clawprint on home Wi-Fi. Confirm the camera, original printer, AMS and balances. For a printer without video, check `./clawprint doctor` separately.
2. If you use alerts, open **… → Settings → Notifications** and tap **Send Test Notification**. Check that Live Activities are enabled in iPhone Settings. The next print starts the Live Activity.
3. Refresh any open dashboards. Existing Home Assistant connections keep the original printer. The [0.2 integration](https://github.com/mthole/clawprint-homeassistant/releases/tag/v0.2.0) is optional for one printer.

**Use the new directory from now on.** From the same terminal, run `cd ../clawprint-0.7.1`. Keep the previous folder and backup until everything checks out.

**If a step fails**, stop at the first error. A camera-only failure can mean video is disabled. If the new server has started, **do not start the old version against migrated data**. See [recovery](ARCHITECTURE.md#restoring-a-pre-upgrade-backup) before changing inventory or starting a print.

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

Run `./clawprint doctor` and check the printer’s LAN address. If another device can still reach the printer, run `ip route get PRINTER_IP` on the Linux host, replacing `PRINTER_IP` with the printer’s address. An unexpected `br-…` interface can mean a Docker network overlaps your printer’s subnet. Check the owning project’s network settings before changing anything. Once the route is restored, Clawprint reconnects automatically.

For a new installation, check both IPs, the printer serial, LAN access code and printer settings. Run `./clawprint setup` again only to correct the same printer’s settings.

</details>

<details>
<summary>Reports work but the camera doesn’t</summary>

Run `./clawprint doctor` to check reports alone. If those pass, check **LAN Only Liveview** where available and the [camera port for your printer](#which-bambu-printers-work), close other camera viewers and retry `./clawprint doctor --camera`. You can pair and use status and alerts while you troubleshoot video.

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

The portable package has been tested with simulated H2C reports and video on Linux amd64 and arm64. Firmware and network setups vary. If you report a problem, include the failed step, host type, firmware and AMS count. Omit serial numbers, access codes, QR codes, camera images and full logs.

## Which Bambu printers work?

Clawprint Server 0.7 accepts any Bambu Lab printer that publishes compatible local status reports. Start with `./clawprint doctor`. A working camera, a second nozzle and an AMS are all optional. You can mix models on one server.

| Printer family | What to try first | Camera connection from the server |
| --- | --- | --- |
| H2C | Our hardware-tested baseline. Check both nozzles and any attached AMS units. | Live video on TCP 322 |
| H2D, H2S, X1 series, P2S | Compare job and temperature readings with the printer display. | Live video on TCP 322 where enabled |
| A1, A1 mini, P1P, P1S | Check the single nozzle and bed. | Refreshing snapshots on TCP 6000 |
| Other or newer models | Check reports first. Clawprint accepts a new serial prefix without a software update. | Tries TCP 322. Status works independently. |

The table describes the [camera protocols](https://github.com/Doridian/OpenBambuAPI/blob/main/video.md) the server tries. We tested single-nozzle and H-series reports together with simulated printers. Other physical models and firmware versions still need confirmation. Reported sensors determine which readings appear. A humidity level such as **3/5** is separate from a measured percentage. Automatic drying requires a supported dryer, measured humidity and explicit opt-in. Print controls, file access and usage estimates depend on [what the printer exposes](QUICKSTART.md#options-after-the-test).

## Add another printer

**One printer? You’re done.** Clawprint opens the camera and job directly. **All printers** appears only when your device can see two or more machines.

**To add another printer**, first designate a trusted iPhone once. Run `./clawprint devices` on the server, match the **Device ID** in **… → Settings → Connection**, then run `./clawprint printers admin PHONE_ID on`. A shared proxy installation can use `proxy` for the whole login.

- **On iPhone**, open **… → Settings → Connection → Add printer**. Enter a name, private IPv4 address, serial number and LAN access code. Confirm the address.
- **On the web**, open the gear and choose **Add printer**. On the admin iPhone, choose **Settings → Connection → Approve browser** and enter the eight digits shown on the dashboard. The form opens in that browser. Approval lasts for the current browser login.

The server checks for a matching report before saving. The new printer starts in view-only mode and appears on the admin phone and its approved browsers. [See setup, sharing and revocation](QUICKSTART.md#add-a-second-printer) for other devices and roles.

Older iPhone betas and the 0.1 Home Assistant integration keep using the original printer. Use TestFlight build 9 or later and [Home Assistant integration 0.2](https://github.com/mthole/clawprint-homeassistant/releases/tag/v0.2.0) to follow additional printers. Each extra printer needs a grant. Notification choices stay personal.

<details>
<summary>Run the development checks</summary>

The Dockerfile pins the Swift dependencies through `Package.resolved`. The build context uses an allowlist. To run the checks from a source checkout, use Swift 6.3, Python 3.10+ and Docker Compose.

```sh
swift test -j 3
python3 -m unittest discover -s Tests/Smoke -p 'test_*.py'
./clawprint build
python3 Tests/Smoke/test_stack.py
python3 Tests/Smoke/test_viewers.py
python3 Tests/Smoke/test_editors.py
python3 Tests/Smoke/test_camera_modes.py
python3 Tests/Smoke/test_accounting.py
python3 Tests/Smoke/test_enrollment.py
python3 Tests/Smoke/test_multiple.py
python3 Tests/Smoke/test_models.py
```

To build from source, clone [this repository](https://github.com/mthole/clawprint-server), switch to the desired tag and run `./clawprint build` on the target Linux host. Use a separate host or tag for development work. An existing local image with the release tag takes precedence over downloads.

Run the Docker tests one at a time on a development machine with an available Docker subnet. They use loopback ports, a simulated printer and a local video pattern. They cover pairing, read-only access, editor confirmations and revocation, camera sharing, recovery and idle shutdown, FTPS accounting and a same-color replacement.

The two-printer test uses identical names and jobs, different video sources, a forced reconnect and a restart. For the optional browser test, make `playwright-core` available to Node, set `CHROME_PATH` to Chromium and run `python3 Tests/Smoke/test_browser.py`. Run `CLAWPRINT_MIXED=1 python3 Tests/Smoke/test_browser.py` for an A1-style camera and an H-series camera on the same dashboard. These checks use isolated Compose projects, synthetic printer reports and disposable volumes.

With the 0.7.0 image available locally, run `python3 Tests/Smoke/test_upgrade.py --from-version 0.7.0` to check that the current release retains phone pairing and leaves notifications off until enabled.

With `clawprint-server:0.4.0` and your development image available locally, run `python3 Tests/Smoke/test_swap_upgrade.py` to test a mid-print upgrade. It confirms a previously saved replacement in the web editor, restarts the test server and verifies that repeated finish reports deduct the post-swap amount just once.

</details>

## License

MIT. See [LICENSE](LICENSE) and [third-party notices](NOTICE.md). This is an independent project and is unaffiliated with Bambu Lab.
