# Clawprint for H2C

**[Start with the step-by-step Mac and Linux guide](https://github.com/mthole/clawprint-server/blob/main/README.md)** to download the installer, answer each prompt and check the expected output. If you already have the installer, start below.

This beta connects one Bambu Lab H2C to Clawprint on your iPhone. The server stays on your network. Setup uses Docker and the printer’s own LAN access code. Home Assistant is optional.

## Before you start

- Use a Mac running Docker Desktop or an Intel, AMD or ARM64 Linux host with Docker Engine and Docker Compose v2.20 or later. Keep the host awake.
- Use a trusted home network. The phone must reach the host on TCP 8443. The host must reach the printer on TCP 8883 and 322. Never forward these ports from the internet.
- Have your H2C’s local IP address, serial number and LAN access code handy. Reserve the host and printer IPs in your router if you can.
- This beta targets an H2C already configured for LAN Only and Developer Mode. [Bambu Lab explains the security implications of this mode](https://cdn1.bambulab.com/trust-center/file/bambulab-security-whitepaper-en.pdf#page=15). If this changes how you use your printer, stop here and decide whether local access suits you.
- For the phone, use the **Clawprint 0.2 beta (build 2 or later)** through TestFlight on iOS 27 or later. You can finish the server check before the invitation arrives.

## Install

Open Terminal in the extracted folder containing both `clawprint` and `compose.yaml`. On Linux use a shell on the Docker host. Run the commands interactively, one at a time.

```sh
./clawprint setup
```

Enter the printer IP first. The **Docker host** is the Mac or home server, and the suggested IP should be its address on your home network. Press Return to accept a suggestion. Use the serial number shown on the printer itself. Nothing appears while you type the access code. The installer checks the server image against its bundled SHA-256 checksum and pins the camera relay by digest.

Give the printer up to a minute to report, then check the connection.

```sh
./clawprint doctor --camera
```

The check should confirm HTTPS, show how many AMS units reported, and receive a JPEG. One AMS and one AMS HT count as **two** units. The check discards the image. If it fails, see Troubleshooting below.

## Pair

```sh
./clawprint pair
```

Open Clawprint on the same network, choose **Scan pairing code**, allow Camera and Local Network access, and scan the terminal. Do not use the iPhone’s Camera app for this step. A code works once and expires after five minutes. Generate another for each additional phone. Keep the code private.

If scanning is awkward, maximize Terminal before running the command again. An 80-column window with 40 visible lines gives the code room to fit. On a trusted Mac with Universal Clipboard, `./clawprint pair --text | pbcopy` lets you tap **Paste** in Clawprint. Over SSH from that Mac, run the pairing command remotely and pipe its output into the Mac’s local `pbcopy`. Keep codes out of messages, screenshots and clipboard history.

## First test

1. Check the printer name, job state and temperatures against the printer.
2. Tap the camera, pinch to zoom and close the full-screen view. Check that the image keeps moving.
3. Compare the colors of the four AMS trays and the single HT tray. Tap a spool for details.
4. Quit and reopen Clawprint. It should reconnect without another scan.
5. Optionally run `./clawprint stop`, then `./clawprint start`. Your pairing and inventory should survive.

The default is read-only **for the printer**. Paired phones can still see the camera, history and inventory and edit manual balances. There is no need to start a print, send a command, or heat a spool to test it. Push notifications and Live Activities are unavailable in this local beta. Print history is available in the app.

## Paired phones

Run `./clawprint devices` to list device IDs and pairing dates in UTC. Generate a separate code for each phone. Use `./clawprint revoke DEVICE_ID` with the 12-character ID to remove one phone. To replace the server certificate and unpair **all** phones, run `./clawprint rotate` and confirm the prompt.

## Options after the test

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

After confirming the host and updating setup if needed, run `./clawprint rotate`. This invalidates all phone pairings and invites. Pair each phone again.

</details>

<details>
<summary>Missing or unavailable controls</summary>

The printer stays read-only until controls are enabled. The app also waits for fresh status.

</details>

<details>
<summary>A phone is lost</summary>

Run `./clawprint devices` and then `./clawprint revoke DEVICE_ID`. If unsure which phone, rotate the certificate and pair the remaining phones again.

</details>

Keep the extracted folder and its hidden `.env` on the Docker host. Avoid sharing it. The printer code, local identity, inventory and pairing records persist in the Docker volumes. `./clawprint stop` keeps them. **Deleting the volumes loses that data.**

For feedback, share the host type, Clawprint version, printer firmware, AMS counts and which step failed. Leave out serial numbers, access codes, QR codes, tokens, full logs and camera images.
