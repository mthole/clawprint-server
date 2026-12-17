# Clawprint for H2C

**[Start with the step-by-step Linux guide](https://github.com/mthole/clawprint-server/blob/main/README.md)** to download the installer, answer each prompt and check the expected output. If you already have the installer, start below.

Monitor an H2C in LAN Only mode on your iPhone and in a browser. You can also share the camera with Home Assistant. The Linux server runs on your network and uses the printer’s LAN access code.

## Before you start

- Use a Linux host (amd64 or arm64) with Docker Engine, Compose v2.20 or later, curl, tar and sha256sum. Keep the host awake.
- Use a trusted home network. The phone must reach the host on TCP 8443. The host must reach the printer on TCP 8883 and 322. Never forward these ports from the internet.
- Have your H2C’s local IP address, serial number and LAN access code handy. Reserve the host and printer IPs in your router if you can.
- **Monitor first.** Try the existing printer mode with Developer Mode off. LAN Only should suffice for reports. For video, check **Settings → LAN Only → LAN Only Liveview**. [Some H2C firmware](https://bambubar.app/printers/h2c) also permits both while cloud-connected, so you can try this before giving up Bambu Handy. Enabling LAN Only disconnects Handy.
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

The check should confirm HTTPS, show how many AMS units reported, and receive a JPEG. One AMS and one AMS HT count as **two** units. The check discards the image. To check reports without the camera, run `./clawprint doctor`. If only the video check fails, you can still pair and use status and alerts.

## Web dashboard

Run `./clawprint web` in the installer folder. Open the printed HTTPS address and compare the server’s SHA-256 fingerprint with the certificate shown by your browser before proceeding through a local certificate warning. Stop if you can’t verify it. Enter the code on that page within five minutes. A new code replaces the previous unused one.

The read-only dashboard shows the camera, current print, temperatures and AMS trays. Tap a spool for details. If live video stops, the dashboard tries to show dated snapshots while it reconnects. Close the tab or sign out when you’re done. Each browser session lasts up to 30 days and is independent of the iPhone app.

## Home Assistant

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

## First test

1. Check the printer name, job state and temperatures against the printer.
2. Tap the camera, pinch to zoom and close the full-screen view. Check that the image keeps moving.
3. Compare the colors of the four AMS trays and the single HT tray. Tap a spool for details.
4. Quit and reopen Clawprint. It should reconnect without another scan.
5. Optionally run `./clawprint stop`, then `./clawprint start`. Your pairing and inventory should survive.

The default is read-only **for the printer**. Paired phones can still see the camera, history and inventory and edit manual balances. There is no need to start a print, send a command, or heat a spool to test it. Print history is available in the app.

## Notifications

The server works locally with alerts off. For optional push alerts and Live Activities, use this server release and Clawprint **0.2 build 4** or newer. [Upgrade both sides](https://github.com/mthole/clawprint-server/blob/main/README.md#upgrade) if you used the previous beta. Set this up separately for each iPhone.

1. Connect to home Wi-Fi. Accept the offer after scanning your code, or go to **… → Settings → Print notifications**. Allow notifications in the iOS prompt.
2. Tap **Send Test Notification** in Settings. Check for **Clawprint test**. The test sends one notification without operating the printer. Wait at least 30 seconds between tests.
3. Allow Live Activities in iPhone Settings for Lock Screen progress during real prints. Focus, alert settings and iOS delivery limits can affect what appears.
4. Disable **Print notifications** whenever you want. The server operator can block hosted notifications for everyone with `./clawprint notifications off`. Use `./clawprint notifications on` to allow them again. This can resume existing subscriptions and restarts the server briefly.

The hosted relay handles Apple delivery using outbound connections. The computer and phone need outbound HTTPS to `clawprint-push.crashprone.com` during setup, and the iPhone must be able to reach Apple. If setup stalls, check the host clock, DNS, firewall and iPhone permissions. Reopen the app on home Wi-Fi and retry. A sleeping computer can’t report events. The camera, history and controls still require a route to your server.

The relay receives event types, timing, progress, random event identifiers and notification routing information. Files, camera images, printer names and LAN credentials stay on your network. See [Security and privacy](SECURITY.md#optional-notifications).

## Paired phones

Run `./clawprint devices` to list device IDs and pairing dates in UTC. Generate a separate code for each phone. Use `./clawprint revoke DEVICE_ID` with the 12-character ID to remove one phone. To replace the server certificate and disconnect **all** phones, browsers and camera accounts, run `./clawprint rotate` and confirm the prompt.

## Options after the test

For pause, stop and AMS control, the H2C normally needs **LAN Only → Developer Mode** in addition to the Clawprint controls setting. This relaxes [Bambu’s authorization checks](https://blog.bambulab.com/firmware-update-introducing-new-authorization-control-system-2/) for local software. Use only on a trusted network. Optional file access can also depend on firmware permissions. Editing a local balance, viewing history and receiving alerts require no printer control privileges.

- `./clawprint controls on` allows **every paired phone** to send supported printer commands. Review `./clawprint devices` first. To block them, run `./clawprint controls off`.
- Automatic drying starts disabled. It additionally requires an explicit choice of units and threshold in **Filament & drying → Auto-dry**. The local policy requires 30 continuous minutes above the threshold and a verified material plan for every occupied tray. Untagged rolls block automatic starts. Leave it off if another system manages drying. Disabling automatic starts does not stop an active cycle.
- To track a roll that lacks a printer estimate, tap it and enter the original net weight and current balance. For optional print file estimates, run `./clawprint usage on`, then enable deductions in **Filament & drying**. TCP 990 and passive FTPS data connections must work from the Docker host. An estimate needs a matching cached job, plate, mapping and successful finish. Missing or ambiguous usage is held for review. This feature is experimental. Compare estimated usage with the slicer before relying on it. Choose one inventory system for deductions.

Changing server options restarts the relay briefly. Do this between jobs. These commands never intentionally stop a print.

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

Check LAN video access and TCP 322. Close other live viewers, then run `./clawprint doctor --camera`.

</details>

<details>
<summary>Can’t pair</summary>

Check Local Network permission in iPhone Settings, the Wi-Fi network and host firewall. Use a fresh code. Confirm you have Clawprint 0.2 or newer.

</details>

<details>
<summary>Certificate expired or host IP changed</summary>

After confirming the host and updating setup if needed, run `./clawprint rotate`. This invalidates phone pairings, browser sessions, invites and camera accounts. Reconnect your viewers and check the new certificate.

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
