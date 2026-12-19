# Security and privacy

**Use a trusted private network.** Do not port-forward the API, MQTT, FTPS or the camera. The packaged service binds HTTPS to the host address you choose. Firewall it to your own clients. A private VPN with appropriate access controls can extend reachability. The installer creates no cloud tunnel, remote administration account or shared vendor password.

## Trust boundaries

- LAN Only and Developer Mode affect printer access controls. Read [Bambu Lab’s security whitepaper](https://cdn1.bambulab.com/trust-center/file/bambulab-security-whitepaper-en.pdf#page=15) before changing those settings. The local printer links use TLS, but the service does not validate the printer’s self-issued MQTT, FTPS or RTSPS certificate. Someone who can impersonate the printer on that network could obtain the LAN code. Keep the printer and server on trusted or appropriately isolated segments.
- The A1 and P1 snapshot reader on TCP 6000 separately checks the certificate chain against [Bambu Lab printer roots](NOTICE.md) and matches the configured serial before sending the access code. A failed check stops the camera. MQTT, FTPS and RTSPS keep the trust assumptions above.
- Clawprint generates a per-installation certificate. Its SHA-256 fingerprint and a single-use random invitation are conveyed by QR. Scan only a code generated on **your own server**. The iOS app checks the leaf certificate and private origin before transmitting the invitation. No system-wide CA installation is required.
- Keep terminal scrollback, screen sharing and clipboard access in mind when pairing. Never attach a QR, access code, API token, camera URL, pairing record, complete log or printer file to an issue.
- A paired phone can see camera images, jobs and history and edit the local inventory. If you enable controls, **all** paired phones and editor browsers receive those controls. Check `./clawprint devices` and `./clawprint viewers` first. Revoke lost devices. New requests, including video requests, lose access immediately after revocation. A previously buffered frame or an offline widget may remain visible.
- The short-lived invitation and the device credentials are hashed on the server. The phone stores its credential and certificate fingerprint in Keychain. The camera uses a separate derived key. Treat camera URLs as credentials.
- The printer access code is stored in the local `printer` Docker volume, separate from `.env`. It must be available to the relay at runtime. Docker administrators can read these volumes and processes. Restrict Docker access and protect backups.
- The `data` volume stores the certificate and key, pairing hashes, filament state, local job metadata, events and event snapshots. Snapshot retention is approximately one day, with cleanup on use or restart. Event history and inventory persist. The optional FTPS worker keeps print archives in memory. No photos or credentials are bundled with the installer.
- Rotate the one-year certificate before expiry or when changing the host address. `./clawprint rotate` replaces it, unpairs phones and revokes browser, camera and Home Assistant access. Retired identity files remain in the protected data volume for operator recovery. Update the LAN code on the printer if it was disclosed, then run setup again.

## Multiple printers

New pairings can see the original machine within their role. Each additional printer has separate grants. A read grant permits viewing only. Granting `--edit` to a phone or editor allows inventory changes and any controls enabled by policy.

Only the server operator can designate a [setup admin](QUICKSTART.md#add-a-second-printer). Use a trusted phone. A shared proxy bearer represents one login, so everyone who has it shares setup authority. An admin can send a printer’s LAN code to the private IPv4 address they enter on TCP 8883. Confirm the address on the physical printer first. Clawprint checks credentials and a matching status report before saving, but the MQTT connection does not authenticate the printer’s self-signed certificate. Keep this on a trusted network.

A browser needs a signed-in session and an eight-digit challenge approved on the phone. Only approve the code displayed on your own trusted screen. This lets the browser add printers and view machines added by that admin for the lifetime of the login. Printer control and editing roles are separate. Sign out or revoke the browser when finished. Removing an admin also invalidates its browser approvals. Explicit grants can be revoked independently.

**Shared personalities.** A setup admin with access to a printer can share one personality from an iPhone. Only confirm artwork and messages you want all current and future viewers of that printer to see. This includes paired browsers, even in view-only mode. The server stores the selected name, messages and resized display pixels in the printer’s data directory. Treat backups accordingly. The original file and local library stay on the phone. Camera accounts, Home Assistant and the push relay receive no pack. Browser setup approval does not permit publishing. Choose **Quiet** to remove the current display copy. Someone who has already seen it may have saved it.

The short ID shown by the guided setup path is public to that client and cannot authenticate it. Verify it against `./clawprint devices` or `./clawprint viewers` before authorizing a device. Enter a LAN code only on the paired HTTPS service, in the paired app or at the hidden server prompt. Protect the printer volume, which contains access codes for the service and camera process.

Disabling a printer suspends access and monitoring. Removing it retires its identifier and grants and removes its installer-managed access code. Its historical records remain in the data volume. These actions send no physical stop command. Protect backups, including those made before migration. For a lost phone or browser, revoke its entire credential.

## Viewer access

- Browser codes work once for five minutes. Verify the server’s HTTPS certificate fingerprint against your terminal before entering a code. The browser receives a Secure, HttpOnly, SameSite=Strict cookie for up to 30 days. Users with access to that browser profile can see live video, the current job name, temperatures and spool details. Sign out when sharing a computer.
- `./clawprint web` creates a viewer. `./clawprint web --edit` grants inventory and alert changes, plus supported controls whenever you enable them. Only pair an editor in a private browser profile you trust. All tabs in that profile share its session. Upgrading a server preserves existing viewers’ read-only role. Review editor sessions before enabling controls. A command already sent to the printer cannot be recalled by revoking a browser.
- Each named camera account uses a random password with HTTP Basic authentication over HTTPS. The server stores a hash. The camera client needs the password, so protect that client and its configuration backups. Keep credentials out of URLs, logs and dashboards. A camera account can read video and stills only.
- The [HA integration](https://github.com/mthole/clawprint-homeassistant) verifies the server identity on status and camera requests. Its code contains a dedicated read-only key. Home Assistant stores the code, so protect its backups. To disconnect the example named home, run `./clawprint viewers revoke ha-home`.
- Some media clients don’t verify the server certificate on every video connection. In particular, Home Assistant’s Generic Camera can use different TLS settings for the still image and the stream. Use a trusted, isolated network. If you require verified server identity for a media client, confirm that its decoder validates the certificate before giving it credentials.
- Use `./clawprint viewers` and `./clawprint viewers revoke ID` to disconnect a browser, camera or Home Assistant account. The server rechecks access for each HLS request and each new segment of a continuous feed. A client can still display buffered video. View-only browsers, cameras and Home Assistant cannot change inventory, dismiss warnings or control a printer. No browser session grants phone API or history access.
- Live video is buffered in memory. The optional `always` and `printing` modes can keep one local camera connection open with no viewers. They do not create a video recording. The browser loads its player from the local service. The server’s existing event snapshots are separate from the live feed.

## Optional Studio helper

The helper reads local single-plate Studio archives and sends only the title hash, timestamp, plate, layer count and weights. A hash can reveal a predictable title by comparison. Send estimates only to your own server. The foreground `--follow` option requires an existing verified SSH host and noninteractive Docker access. Leave it closed if you do not want to forward new estimates. The server stores a matching estimate with the local job identity for accounting.

## Optional notifications

Pairing alone does not enroll a phone. When you opt in, the app verifies this installation with Apple App Attest and registers its Apple notification tokens directly with the Clawprint relay at `clawprint-push.crashprone.com`. Your server signs requests for the public key associated with that pairing. The public installer has no Apple signing key. No inbound internet service is required.

- The relay receives a per-pairing public key, proof of app authenticity, Apple routing tokens, random event and print identifiers, event type and time, and optional progress, layer count and estimated finish. It constructs the messages that Apple delivers. Apple and the HTTPS edge provider process network traffic, which can include IP addresses.
- The relay also receives an opaque identifier for each extra printer followed by a phone. Revoking its grant invalidates that identifier. Delivery cleanup can retain an encrypted channel and the last progress values for up to a day to retry ending a Live Activity after an outage.
- Printer names and serial numbers, job names, print files, LAN codes, pairing credentials, camera data and commands are excluded from this protocol. A compatible relay accepts a fixed attention category for Live Activities. The relay supplies the wording. Detailed fault messages, diagnostic codes and spool names stay local. Consider hiding Lock Screen previews on a shared device.
- The service encrypts delivery tokens and Live Activity channels at rest. It retains short-lived delivery identifiers to suppress duplicates. Disabling a phone clears its delivery targets when the relay receives the revocation. Verification records expire after 90 days without renewal. Open Clawprint on your home network periodically to renew.
- Turn off **Print notifications** in the app to opt out, or revoke a lost phone on your server. A disconnected server may be unable to notify the relay of a revocation. Previously queued alerts can still arrive. Blocking relay use with `./clawprint notifications off` pauses sending for the whole server and preserves existing choices.
- Notifications are best effort. Network failures, power loss and iOS settings may delay or suppress them. Continue to supervise the printer.

## Reporting

Report a suspected vulnerability privately to the repository owner. Give a minimal description and affected release. Do not share reproduction details publicly before a fix is available.
