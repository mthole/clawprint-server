# Clawprint for Bambu Lab printers

**New installation?** Start at [Install](#install). **Already running Clawprint?** Use the [0.7.1 upgrade instructions](https://github.com/mthole/clawprint-server/blob/v0.7.1/README.md#upgrade) to keep your pairing, video settings and spool balances. Run `./clawprint prepare` in the new folder to download the image before stopping the old server.

Monitor a Bambu Lab printer in LAN Only mode on your iPhone and in a browser. Add the camera, spool balances and drying status to Home Assistant with its own read-only account. The Linux server runs on your network and uses the printer’s LAN access code.

## Before you start

- Use a Linux host (amd64 or arm64) with Docker Engine, Compose v2.20 or later, curl, tar and sha256sum. Keep the host awake.
- Use a trusted home network. The phone must reach the host on TCP 8443. The host needs TCP 8883 for local reports. For the optional camera, allow TCP 6000 for A1, A1 mini, P1P and P1S, or TCP 322 for printers with LAN video. Never forward these ports from the internet.
- Have your printer’s local IP address, serial number and LAN access code handy. Reserve the host and printer IPs in your router if you can.
- **Monitor first.** Try the existing printer mode with Developer Mode off. LAN Only should suffice for reports. For video, check **Settings → LAN Only → LAN Only Liveview** if available. [Some H2C firmware](https://bambubar.app/printers/h2c) also permits both while cloud-connected, so you can try this before giving up Bambu Handy. Enabling LAN Only disconnects Handy.
- For the phone, use the **Clawprint 0.2 beta (build 4 or later)** through TestFlight on iOS 27 or later. You can open the web dashboard before the invitation arrives.

## Install

On the Linux server, open a terminal in the extracted folder containing `clawprint` and `compose.yaml`. Run the commands interactively, one at a time.

```sh
./clawprint setup
```

Enter the printer IP first. The **Docker host** is the Linux server, and the suggested IP should be its address on your home network. Press Return to accept a suggestion. Use the serial number shown on the printer itself. Nothing appears while you type the access code. The installer checks the server image against its bundled SHA-256 checksum and pins the camera relay by digest.

Give the printer up to a minute to report, then check the connection.

```sh
./clawprint doctor --camera
```

The check should confirm HTTPS, show how many AMS units reported, and receive a JPEG. Zero AMS units is fine. One AMS and one AMS HT count as **two** units. The check discards the image. To check reports without the camera, run `./clawprint doctor`. If only the video check fails, you can still pair and use status and alerts.

## Web dashboard

Run `./clawprint web` in the installer folder. Open the printed HTTPS address and compare the server’s SHA-256 fingerprint with the certificate shown by your browser before proceeding through a local certificate warning. Stop if you can’t verify it. Enter the code on that page within five minutes. A new code replaces the previous unused one for the same role.

The default **View only** dashboard shows the camera, current print, temperatures and AMS trays. Tap a spool for details. A1 and P1 cameras show timestamped snapshots that refresh automatically. If live video stops on other models, the dashboard tries to show dated snapshots while it reconnects. Close the tab or sign out when you’re done. Each browser session lasts up to 30 days and is independent of the iPhone app.

For your own trusted computer, run `./clawprint web --edit`. Choose **Editor** at sign-in or select **View only** in the dashboard header and enter the new code. A code works only for the selected role. An editor can update local inventory and dismiss or restore active printer warnings in Clawprint. Dismissal is shared across clients. You can still see what the printer reports, and a warning that clears and returns appears again. Blocking conditions stay visible.

[Enable printer controls](#options-after-the-test) to let editors control the print, drying and chamber light or assign a supported profile and color to an idle untagged tray. Check the confirmation before sending any change. A sent command can take time to appear. Check the printer before trying again.

Use `./clawprint viewers` to list sessions and `./clawprint viewers revoke ID` to disconnect one. Sign out on shared machines.

## Camera startup

Run `./clawprint camera-mode` to see the server preference. Use `./clawprint camera-mode printing` to keep video ready during active and paused prints, or `./clawprint camera-mode always` to leave the shared camera running whenever reachable. Both reuse the same upstream connection. To return to the default idle timeout, run `./clawprint camera-mode on-demand`. Set this between prints because changing the preference briefly reconnects the server.

## Home Assistant

Install the [Clawprint integration](https://github.com/mthole/clawprint-homeassistant) for printer status, AMS sensors, balances, events and video. Restart Home Assistant Core after installation. Run `./clawprint homeassistant home` here and paste the full viewer code into **Settings → Devices & services → Add integration → Clawprint**. The code includes the pinned server identity and a read-only credential. Treat it like a password. Run `./clawprint viewers revoke ha-home` to revoke this example.

### Camera only

For a camera card alongside your existing sensors and graphs, run `./clawprint camera homeassistant` once. In **Settings → Devices & services → Add integration → [Generic Camera](https://www.home-assistant.io/integrations/generic/)**, enter the printed stream source, username and password in separate fields. Pick Basic authentication. Use HTTPS on a trusted network. The camera account has no app permissions.

- **Live video** uses the `/live/stream.ts` URL. If you leave the Still image URL blank, Home Assistant can generate stills from the stream. This can keep the camera active while it refreshes thumbnails.
- **Direct stills** use `/live/frame.jpeg`. Supply this URL if Home Assistant trusts the server certificate. For a local certificate it can’t verify, use just the stream URL. Check the security notes about media clients in [SECURITY.md](SECURITY.md#viewer-access).
- **Switch a dashboard** by checking the preview, finishing setup and choosing the new camera on the picture card. Set the camera view to **Live**. Keep the original camera for rollback, close old direct viewers and check whether any dashboards or notifications still use it.
- **Keep the password private.** The server displays it once. Use `./clawprint viewers` to list camera accounts and browser sessions and `./clawprint viewers revoke camera-homeassistant` to revoke this account. Run the creation command again to replace a lost password, then update Home Assistant. Use a separate name for each camera client.

If Home Assistant manages heat or inventory, decide which system owns each task before enabling it in Clawprint.

## Pair an iPhone

```sh
./clawprint pair
```

Open Clawprint on the same network, choose **Scan pairing code**, allow Camera and Local Network access, and scan the terminal. Do not use the iPhone’s Camera app for this step. A code works once and expires after five minutes. Generate another for each additional phone. Keep the code private.

If scanning is awkward, maximize Terminal before running the command again. An 80-column window with 40 visible lines gives the code room to fit. Keep codes out of messages and screenshots.

## Add a second printer

Clawprint Server 0.7 supports up to four compatible Bambu Lab printers, including mixed models, on one Linux host. Each device pairs once. If it sees just one printer, it opens that printer directly. **All printers** appears when it can see at least two. A tab already showing a printer stays there. A link to a removed or unavailable printer never opens a different camera.

### From the app or dashboard

1. [Install the server](#install) and connect its first printer. On an existing installation, keep your current pairing. Use TestFlight build 9 or later for printer setup. The original printer is visible to every paired client within its role.
2. **Choose a setup admin once.** Open **… → Settings → Connection** on the paired iPhone. Match the **Device ID** with `./clawprint devices` on the server. Run `./clawprint printers admin PHONE_ID on`, replacing `PHONE_ID` with that ID. The phone can now add printers directly and approve browsers. On an advanced installation with a shared bearer, `proxy` designates everyone who uses that login.
3. **On iPhone**, choose **… → Settings → Connection → Add printer**. **On the web**, open the gear and choose **Add printer**. On first use, open **Settings → Connection → Approve browser** on the admin phone and enter the eight digits from your own browser. Confirm on the phone. The code expires in five minutes. The approval lasts until browser sign-out, revocation or session expiry.
4. Enter a display name, the printer’s private IPv4 address, its serial number and LAN access code. Look in the printer’s network settings and device information. Confirm the address before sending the code. Clawprint checks for a matching status report, then opens the printer for viewing. On failure, recheck the details and re-enter the code. A duplicate serial or IP address is rejected.
5. Check the camera and AMS against the intended machine. Existing printers keep reporting during setup. Video can reconnect briefly when the camera list changes.

The admin login and its approved browsers can view printers added through that login. Existing controls and Home Assistant permissions stay separate. New printers start with controls, automatic deductions, drying and alerts off. Use the same Settings menu from a printer or from **All printers**. If none are visible, use **Add printer** on the empty screen.

**Manage access.** Use `./clawprint printers admin PHONE_ID off` to remove setup authority and the linked browser approvals. Direct grants stay in place. Use `./clawprint viewers revoke VIEWER_ID` to sign out one browser. To share an existing printer or to connect without making a phone an admin, choose **Connect through the server owner** in the browser or follow the non-admin iPhone guide. Match the device ID on the screen before running `./clawprint printers connect CLIENT` and confirm the selection in the terminal.

### From the terminal

Use this path to set up a private printer before deciding which clients to share it with, or to manage access for Home Assistant and cameras.

1. Pair your phone or browser and verify the original machine. **Every new pairing can see the original printer.** Use separate credentials for each person, browser and integration.
2. Run `./clawprint printers add`. Enter the second printer’s private IPv4 address, serial, display name and LAN code at the prompts. The code stays hidden. Clawprint verifies the printer and briefly reconnects all monitoring. Printing continues.
3. Run the three listing commands below. Copy the new printer’s short ID and the client ID you want to authorize. The new machine starts with zero grants, controls and file accounting off, and camera video on demand.
4. Grant access, then reload the dashboard. Confirm the name, video, AMS configuration and temperatures against the intended printer. If the names match, use the short identifying suffix in the overview to tell them apart.

```sh
./clawprint printers
./clawprint devices
./clawprint viewers
```

For example, if the new printer is `2a4c181e` and the phone is `a2c7c6f59a48`, grant the phone read-only access like this.

```sh
./clawprint printers grant 2a4c181e a2c7c6f59a48
```

Reuse the command with a browser ID such as `web-eed31cd40abe`, an editor ID, or the name of an existing integration such as `ha-home`. Only a phone or an editor can receive `--edit`. A grant takes effect without a restart. Revoking and regranting access requires fresh notification consent. Repeating an unchanged grant leaves current consent intact.

| Goal | Example command |
| --- | --- |
| Allow this phone to edit inventory and use enabled controls | `./clawprint printers grant 2a4c181e a2c7c6f59a48 --edit` |
| Remove only this phone’s access to that printer | `./clawprint printers revoke 2a4c181e a2c7c6f59a48` |
| Rename the printer | `./clawprint printers rename 2a4c181e "Workshop"` |
| Update its IP or LAN code for the same serial | `./clawprint printers update 2a4c181e` |
| Keep its camera ready during jobs | `./clawprint printers camera-mode 2a4c181e printing` |
| Pause monitoring and later reconnect | `./clawprint printers disable 2a4c181e` and `./clawprint printers enable 2a4c181e` |

**Controls and accounting.** The top-level `./clawprint controls on` and `./clawprint usage on` switches affect the original printer and set the maximum access for the installation. For each additional machine, you must also opt in with `./clawprint printers controls 2a4c181e on` or `./clawprint printers usage 2a4c181e on`. Turning a top-level switch off blocks that feature everywhere. Turning it back on restores existing per-printer choices. Configure drying and deductions separately on the printer’s own screen. Settings and connection changes briefly restart monitoring for all printers.

**On the phone and web.** The star in All printers marks your favorite, and the phone widget follows that choice. Each browser tab keeps its own printer. In TestFlight build 9 or later, choose which additional printers can send updates.

**Home Assistant.** Grant its existing reader access to each additional printer and use the [multi-printer integration](https://github.com/mthole/clawprint-homeassistant/releases/tag/v0.2.0). It keeps the original entities and adds devices as they appear. For a camera-only reader, grant its ID (for example `camera-homeassistant`), run `./clawprint printers list --full` and use `/live/printers/UUID/stream.ts` and `/live/printers/UUID/frame.jpeg` on the same HTTPS origin. Replace `UUID` with the entire ID. Keep the existing Basic credentials in their dedicated fields.

**Retiring a printer.** Choose `disable` for a temporary pause. `./clawprint printers remove 2a4c181e` permanently retires that ID and its grants. Local history stays on disk. Re-adding a removed machine starts a new history and requires new grants. Neither command stops a print or a dryer. Check the physical machine first. Legacy links always refer to the original printer and become unavailable when it is disabled or removed.

## First test

1. Check the printer name, job state and temperatures against the printer.
2. Tap the camera, pinch to zoom and close the full-screen view. Check that the image keeps moving.
3. Compare the colors of the four AMS trays and the single HT tray. Tap a spool for details.
4. Quit and reopen Clawprint. It should reconnect without another scan.
5. Optionally run `./clawprint stop`, then `./clawprint start`. Your pairing and inventory should survive.

The default is read-only **for the printer**. Paired phones and editor browsers can still see the camera and edit manual balances. There is no need to start a print, send a command, or heat a spool to test it. Print history is available in the app.

## Notifications

The server works locally with alerts off. For optional push alerts and Live Activities, use this server release and Clawprint **0.2 build 4** or newer. [Upgrade both sides](https://github.com/mthole/clawprint-server/blob/main/README.md#upgrade) if you used the previous beta. Set this up separately for each iPhone.

1. Connect to home Wi-Fi. Accept the offer after scanning your code, or go to **… → Settings → Notifications → Print notifications** (older builds put the switch directly in Settings). Allow notifications in the iOS prompt.
2. Tap **Send Test Notification** in Settings. Check for **Clawprint test**. The test sends one notification without operating the printer. Wait at least 30 seconds between tests.
3. Allow Live Activities in iPhone Settings for Lock Screen progress during real prints. Focus, alert settings and iOS delivery limits can affect what appears.
4. Disable **Print notifications** whenever you want. The server operator can block hosted notifications for everyone with `./clawprint notifications off`. Use `./clawprint notifications on` to allow them again. This can resume existing subscriptions and restarts the server briefly.

On the next print, look for progress on the Lock Screen. With the latest app and relay, an active problem replaces the estimate with a short action such as **Refill**. Open Clawprint on the home network for full details. The app keeps the printer’s raw diagnostic codes under **… → Print history & alerts**. A test notification verifies alerts only. It does not start a Live Activity.

### Choose what reaches your phone

On home Wi-Fi, open **… → Settings → Notifications** and choose **Default alert types** or **Alert types**. On builds 6 and 7, open **… → Settings → Alert types** instead. All 14 alert types start on. Choose **Needs attention** to keep warnings and pauses, or choose individual events and tap **Save**. You can turn off **Runout detected** and keep **Paused for a refill** if you only want to be called over when the printer needs you. Each phone has its own choices. Saving them leaves enrollment, print history and Live Activities alone.

**Check the first layer** is a reminder to inspect your plate. Clawprint waits until the printer has reported both the first and second layers and kept printing for 15 seconds. An inspection, a pause or interrupted reports can delay or skip the reminder. A very short print may finish without it.

In TestFlight build 9 or later, **… → Settings → Notifications** groups the settings for this iPhone. **Printer updates** lets you choose which printers to follow and customize their alerts.

The hosted relay handles Apple delivery using outbound connections. The computer and phone need outbound HTTPS to `clawprint-push.crashprone.com` during setup, and the iPhone must be able to reach Apple. If setup stalls, check the host clock, DNS, firewall and iPhone permissions. Reopen the app on home Wi-Fi and retry. A sleeping computer can’t report events. The camera, history and controls still require a route to your server.

The relay receives event types, timing, progress, random event identifiers and notification routing information. Files, camera images, printer names and LAN credentials stay on your network. See [Security and privacy](SECURITY.md#optional-notifications).

### Choose a printer personality

Each printer starts on **Quiet**. With Server 0.7 and TestFlight build 9 or later, everyone who can see the printer shares its portraits and messages on iPhone and the web. On the dashboard, open the printer, then the gear and **Personality** to preview them.

1. On a [setup admin’s iPhone](#add-a-second-printer), open the printer and choose **… → Settings → Personality**. From **All printers**, choose the printer by name under **Printer personalities** in Settings.
2. Preview a built-in pack or one from **My packs**. You can create or import a pack privately first.
3. To share, choose **Use on printer…**, review the printer name and confirm **Set personality**. Choose **Quiet** to turn off the shared messages.

The server saves the chosen name, four lines and display artwork. Editing or deleting a local pack leaves the shared copy alone. Confirm again to publish edits. Other printers, notification preferences and controls stay unchanged. Earlier versions use the phone’s local selection.

## Paired phones

Run `./clawprint devices` to list device IDs and pairing dates in UTC. Generate a separate code for each phone. Use `./clawprint revoke DEVICE_ID` with the 12-character ID to remove one phone. To replace the server certificate and disconnect **all** phones, browsers and camera accounts, run `./clawprint rotate` and confirm the prompt.

## Options after the test

For pause, stop and AMS control, some firmware, including on the H2C, needs **LAN Only → Developer Mode** in addition to the Clawprint controls setting. This relaxes [Bambu’s authorization checks](https://blog.bambulab.com/firmware-update-introducing-new-authorization-control-system-2/) for local software. Use only on a trusted network. Optional file access can also depend on firmware permissions. Editing a local balance, viewing history and receiving alerts require no printer control privileges.

- `./clawprint controls on` allows **every paired phone and editor browser** to send supported printer commands. Review `./clawprint devices` and `./clawprint viewers` first. To block them, run `./clawprint controls off`.
- Automatic drying starts disabled. Only units with drying capability offer heating controls. An ordinal humidity level (1–5) cannot trigger drying. It additionally requires an explicit choice of units and threshold in **Filament & drying → Auto-dry**. The local policy requires 30 continuous minutes above the threshold and a verified material plan for every occupied tray. A print error, a serious hardware alert or an empty extruder during printing resets that wait. Dismissing an alert leaves the underlying condition in place. Untagged rolls block automatic starts. Leave it off if another system manages drying. Disabling automatic starts does not stop an active cycle.
- To track a roll that lacks a printer estimate, tap it and enter the original net weight and current balance. For optional print file estimates, run `./clawprint usage on`, then enable deductions in **Filament & drying**. TCP 990 and passive FTPS data connections must work from the Docker host. A shortage check needs a matching slice, plate and tray mapping. A deduction also needs a successful finish and an unchanged roll or a [confirmed replacement](#after-a-runout). For [internal storage](#prints-on-internal-storage) you can supply an estimate from Studio. Missing or ambiguous usage is held for review. This feature is experimental. Compare estimated usage with the slicer before relying on it. Choose one inventory system for deductions.

Changing server options restarts the relay briefly. Do this between jobs. These commands never intentionally stop a print.

## After a runout

Clawprint can split a single-filament print across two manually tracked rolls. It needs usage estimates and deductions enabled, one recorded runout and a matching slice with layer data.

1. Replace the roll at the printer. Note the grams of filament on the replacement **when you load it**, excluding the spool. Check that printing resumes from the intended tray.
2. Before the print finishes, tap that spool in the [web editor](#web-dashboard) or iPhone app. **Using iPhone build 4 or 5?** Use the web editor. Choose **Edit balance** if you already saved the replacement on your phone, or **Track this roll** if the bay has no manual balance. **Replace roll** records a different physical spool.
3. Choose the timing below, then check the layer and estimated deduction before confirming.

| Weight entered | Web editor | iPhone 0.2 build 6 or later |
| --- | --- | --- |
| At loading | **When loaded at layer …** | Turn **Weight when loaded** on |
| Already adjusted for the entire print | **Already adjusted for this print** | Turn **Weight when loaded** off |

With the loading weight, Clawprint marks the spent roll empty. A 400 g refill with 120 g of printing left will show 400 g until the print finishes successfully, then about 280 g. Keep the same timing choice for further edits. Saving from an older app can cancel the pending deduction.

Clawprint estimates usage from the midpoint of the runout layer in the sliced extrusion data. The exact position in that layer and extra purge waste are unknown. **Only have a weight measured partway through the rest of the job?** Weigh again after printing and enter the final balance. Do the same if the estimate is missing, you change rolls again or the job is canceled.

## Prints on internal storage

Some H2C jobs are visible on the printer but missing from its FTPS file listing. The server can still report progress and detect a printer-reported runout. To add a per-bay shortage check, supply the slice that Bambu Studio sent to the printer.

1. Run `./clawprint usage on` in the Linux installer folder. Turn on deductions separately in the app if you want automatic inventory changes.
2. Copy `scripts/studio.py` from the installer to the computer running Studio. It uses Python 3.10 or later and the standard library. For a remote server, use your existing trusted SSH connection to the Linux host. Replace `print-box` with your SSH alias. The SSH account needs permission to run Docker.
3. Choose one method below. Keep Bambu Studio open while the server receives the first printer reports.

### Watch a Studio session on macOS

Start this in a terminal on your Mac **before sending a new print**.

```sh
python3 studio.py --follow print-box
```

If you have more than one printer, target the one receiving this job. For example, use `python3 studio.py --follow print-box --printer 2a4c181e`. Use a single destination for a Studio session and stop the helper before switching printers. For a one-off estimate, pass the printer ID to `./clawprint import-slice 2a4c181e` on the server. The server rejects ambiguous imports and never redirects an unqualified import to a replacement printer.

Leave that terminal open. The helper checks new local Studio slices, waits for a stable file and forwards small estimates to the standard `clawprint-server-1` container. It uses noninteractive SSH with an already verified host key. Use `--container NAME` if your server container has a different name. Press Control-C to stop. Nothing is scheduled or installed in the background.

### Send one estimate

Once the print has started, run this on the computer with the original sliced file. Replace the folder with the directory containing your server’s installer or development checkout. Include the destination ID for a multi-printer server.

```sh
python3 studio.py "/path/to/plate.gcode.3mf" | ssh print-box 'cd clawprint-0.7.1 && ./clawprint import-slice'
```

On a Mac you can omit the filename to try Studio’s open session. For a local slice on the server, use `python3 scripts/studio.py /path/to/plate.gcode.3mf | ./clawprint import-slice` in the installer folder.

The helper sends a job-title hash, file timestamp, plate and layer numbers, total weight, per-filament weights and, when available, cumulative grams by layer. It sends no model geometry, paths or G-code. Keep clocks synchronized. The matching file must be from within 30 minutes before the server observed the print or two minutes after. Copying a file can change its timestamp.

Look for confirmation in the terminal and check the web dashboard. If the job, selected plate, layer count, weights or tray mapping cannot be verified, leave the balance for manual review. A mismatch cannot overwrite an existing estimate. Slicer weights are estimates. Confirm the actual amount before relying on a low roll.

## Troubleshooting

<details>
<summary>Docker unavailable</summary>

Start Docker and run `docker info` and `docker compose version` on the same machine.

</details>

<details>
<summary>Cannot bind the host address</summary>

Choose the Docker host’s private IPv4 address. Check that port 8443 is free. Run setup again if necessary.

</details>

<details>
<summary>HTTPS works, no report</summary>

Check printer IP, serial and LAN access code, then the printer’s network settings and VLAN rules. Use `./clawprint setup` to correct settings for the same printer.

</details>

<details>
<summary>The computer sees the printer but Docker cannot</summary>

Check for a Docker subnet that overlaps the printer’s network, especially on hosts with many Compose projects. Check the route on the host and in Docker before changing printer settings.

</details>

<details>
<summary>No camera</summary>

Check TCP 6000 for A1 and P1 snapshot cameras, or LAN video access and TCP 322 for other models. Confirm the printer serial if snapshots fail. Close other live viewers, then run `./clawprint doctor --camera`.

</details>

<details>
<summary>Can’t pair</summary>

Check Local Network permission in iPhone Settings, the Wi-Fi network and host firewall. Use a fresh code. Confirm you have Clawprint 0.2 or newer.

</details>

<details>
<summary>Certificate expired or host IP changed</summary>

After confirming the host and updating setup if needed, run `./clawprint rotate`. This invalidates phone pairings, browser sessions, invites, camera accounts and Home Assistant codes. Reconnect your viewers and check the new certificate.

</details>

<details>
<summary>Missing or unavailable controls</summary>

Check [the printer and server settings](#options-after-the-test). Enabling the app’s controls cannot grant permissions that printer firmware withholds. The app also waits for fresh status.

</details>

<details>
<summary>A phone is lost</summary>

Run `./clawprint devices` and then `./clawprint revoke DEVICE_ID`. If unsure which phone, rotate the certificate and pair the remaining phones again.

</details>

Keep the extracted folder and its hidden `.env` on the Docker host. Avoid sharing it. The printer code, local identity, inventory and pairing records persist in the Docker volumes. `./clawprint stop` keeps them. **Deleting the volumes loses that data.**

For feedback, share the host type, Clawprint version, printer firmware, AMS counts and which step failed. Leave out serial numbers, access codes, QR codes, tokens, full logs and camera images.
