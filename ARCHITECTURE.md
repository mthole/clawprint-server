# Local deployment

```text
iPhone ────────────┐
Web dashboard ─────┼─ HTTPS :8443 ─ Clawprint ── MQTT/TLS :8883 ── Bambu Lab printer
Home Assistant ────┘                │    └────── FTPS :990 (opt-in)
(status and camera)                 │    └────── JPEG/TLS :6000 (A1, P1)
                                    └─ loopback ─ go2rtc ─ RTSPS :322 (video)
```

On Linux amd64 and arm64, the Swift service publishes the single HTTPS port. The camera container shares the service’s network namespace and listens on loopback. The go2rtc API and RTSP re-serving stay private.

## Printers in one installation

Clawprint Server 0.7 runs up to four Bambu Lab printers in one process, with one listening port, TLS identity, pairing store and private go2rtc container. Each printer has its own MQTT session, state, event history, camera buffer, usage worker, inventory and drying policy. The server has no selected printer. The browser chooses in the tab, the phone chooses in its own navigation and Home Assistant polls each authorized device.

```text
iPhone  ──────────────┐                  ┌─ printer A ─ MQTT, 3MF, ledger, alerts
Browser ──────────────┼─ HTTPS ─ grants ─┤
Home Assistant ───────┘                  └─ printer B ─ MQTT, 3MF, ledger, alerts
                               one loopback go2rtc ── camera A / camera B
```

- `GET /v2/printers` lists only granted machines. The installation UUID and immutable printer UUID form the address. Names can change or repeat. `GET /v2/printers/{id}/state` returns a status, permissions and a review token. Commands, dismissals and filament changes must include the reviewed `X-Clawprint-Target`. A different job, connection or grant invalidates it. Inventory changes also check the revision. Scoped responses identify the printer with `X-Clawprint-Printer`.
- `GET /watch/printers` and `GET /ha/printers` use their own credentials and projections. Each client follows its own scoped status and camera URLs. A browser editor must still prepare and confirm every change. Legacy paths remain pinned to the original ID, even after removal.
- Pairing gives access to the original. Additional grants are bound to individual credential hashes. Renewing a client credential requires new grants. On advanced installations using a shared bearer, `proxy` represents **all** holders of that bearer. It cannot isolate people who share it.
- A designated setup admin can add printers at `/v2/printers/setup/add` or approve one browser at `/v2/printers/setup/approve`. The web dashboard requests a five-minute code at `/watch/printers/setup/request`. Its `/watch/printers/setup/add` call checks the session, origin, installation and current owner approval. Browser approval grants viewing of that owner’s setup additions. Explicit exclusions take priority over inherited viewing.
- A printer directory entry includes a personality name and revision for phone and browser clients. They load the display copy on demand through `GET /v2/printers/{id}/personality` or `GET /watch/printers/{id}/personality`. Only a setup admin on a phone with the current printer grant receives a write target. A conditional `POST` on the phone route checks that target against the grant, setup authority and previous revision. The server writes `printers/{id}/personality.json` atomically. A damaged record leaves monitoring available and blocks edits. Clients render plain text and optional fixed-size RGBA pixels in memory.
- Setup verifies a status report before taking the catalog lock. An unpublished UUID is journaled for crash recovery. The server stores its code separately, prepares the runtime, commits the catalog by atomic rename and publishes a new route table. Existing monitors keep running. The camera sidecar reloads when the alias list changes. Other connection or policy changes from the operator CLI can restart the service. Access checks read the current grants on each request. See the [operator guide](QUICKSTART.md#add-a-second-printer).

## Shared video

Each printer has one camera reader. The server chooses the transport independently of status and pairing. Recognized A1 and P1 serial prefixes use a TLS connection to port 6000. The reader verifies the printer certificate and serial, then requests JPEGs. It rejects frames over 8 MiB, holds only a recent image in memory for viewers and closes after ten seconds of inactivity. A new MQTT session invalidates the previous image. The server advertises `cameraJPEG` to the app and `framesOnly` to the web and Home Assistant clients. These printers expose snapshots without HLS or MPEG-TS streams.

All other printers use a named go2rtc source for video. It opens one RTSPS connection shared by all downstream viewers. One reader drains the H.264 transport stream into a bounded memory buffer, splits at keyframes and uses presentation timestamps for duration. The phone and web dashboard receive relative HLS playlists with the same immutable media segments. One slow browser or a retry can’t drain another viewer’s data. Each request is authorized independently. Home Assistant can consume the same bytes as a continuous MPEG-TS response over HTTPS. Still requests share a short-lived frame cache.

By default the video reader winds down after eight seconds without viewers. The `printing` mode holds it open while fresh telemetry indicates an active or paused job. The `always` mode continuously requests video and backs off after failures. A viewer can retry immediately. Each printer’s in-memory ring is limited to 14 segments and 24 MiB. The sidecar releases the printer camera when its consumers are gone. A preloaded Home Assistant camera, a thumbnail refresh or a still for an event can also open the camera. Other software pointed directly at the printer still makes its own connections.

## Interfaces

- `GET /health` reports process health. Use `./clawprint doctor` to confirm the printer is reporting.
- `GET /` serves local monitor assets. `POST /watch/login` consumes a one-use browser code. `GET /watch/status` and `GET /watch/camera/…` require that browser’s cookie. `POST /watch/logout` revokes it. The status response includes the current job name and AMS data and omits phone credentials, event history, internal print IDs and file paths.
- Viewer and editor invites are separate. On the editor routes the server checks the session role, HTTPS transport, same origin, JSON content type and a dedicated request header. `POST /watch/edit/prepare` validates an allowlisted operation against a fresh report and returns the exact confirmation and a 45-second, session-bound ticket. `POST /watch/edit/confirm` consumes that ticket once, rechecks the plan and applies the same control policy as a phone. Inventory edits also check the ledger revision. See the [editor tests](Tests/Smoke/test_editors.py).
- `POST /watch/edit/alerts` and `POST /v1/alerts` mark or restore one reported occurrence in Clawprint. The server merges live HMS and print errors separately from event history. A new occurrence, a server restart or a long reporting gap can surface a warning again. No acknowledgement command goes to the printer.
- Basic authentication on `/live/stream.ts`, `/live/frame.jpeg` and `/live/stream.m3u8` is scoped to named camera accounts. Continuous MPEG-TS works with decoders that lose request options between HLS playlists.
- `GET /ha/status` serves a versioned read-only projection with unit and bay IDs, sensor values, policy, supply information and recent typed events. The scoped HA credential also reads shared video. It cannot access phone endpoints, filenames, print commands or inventory writes.
- `POST /pair` exchanges a short-lived invitation for one phone credential. Authenticate the certificate from the local code before exchanging anything. Redirects must be refused.
- Authenticated `/v1/state`, `/v1/events` and `/v1/snapshot.jpg` supply the dashboard. A camera-only key is scoped to that phone. `DELETE /v1/pairing` revokes the caller.
- `POST /v1/filament` applies revision-checked inventory edits. `POST /v1/commands` also requires explicit operator opt-in and a fresh report. A command acknowledgement confirms dispatch. Check subsequent printer status for the physical result.
- See the [versioned protocol types](https://github.com/mthole/BambuKit/tree/0.4.0/Sources/BambuKit) and [integration test](Tests/Smoke/test_stack.py) for the wire format.

## What the printer supplies

The server requests a full report on connect, merges status updates and reconnects with backoff. Packed extruder readings take precedence over flat single-nozzle fields. Unmarked reports with state, progress, bed and nozzle readings replace the previous baseline. Smaller messages merge into it. A global active tray must match a present bay. An ordinal AMS humidity level stays separate from relative humidity. Printer-reported spool balances take precedence. On printers that report the door, opening a previously closed door after a matching completed job clears the finished presentation while retaining event history.

Manual estimates are local inventory. The optional usage worker uses implicit FTPS, downloads a bounded matching 3MF into memory, and reads the selected plate’s slice metadata and, when supported, its extrusion moves. It does not extract an archive to disk or upload to the printer. Unsupported tasks, old cache files, missing FTPS commands, skipped objects in slice metadata, ambiguous matches, inconsistent weights, incomplete mappings and changed rolls can prevent settlement. A slicer estimate cannot measure purges, splices, failures or physical swaps perfectly. Review uncertain jobs. Further testing on physical H2C firmware is needed.

[Studio estimates](QUICKSTART.md#prints-on-internal-storage) cover files a printer does not expose over FTPS. The operator command requires one verified hash, time, plate and layer match, maps the slicer indices onto live bays and rejects conflicting totals. The coordinator persists the first reliable comparison for the job so restarts do not emit a second warning. A manual estimate comes from the assigned roll. RFID mass needs a reported capacity and a percentage near the start. On a confirmed runout with a single unambiguous manual spool, the ledger parks its last estimate for review. Ambiguous splits are flagged. An identical color on a replacement does not make it the same roll.

For supported single-filament slices, the worker normalizes relative extrusion moves against the declared filament length and mass. A matching Studio receipt can add cumulative grams to the same estimate. After a single confirmed runout, the replacement balance can be tied to the midpoint of that layer. The server persists the roll identity and planned remainder, empties the parked roll on confirmation and debits the replacement once on a verified finish. A missing curve, another change or ambiguous evidence leaves the job for review. See [the runout flow](QUICKSTART.md#after-a-runout).

Host controls and automatic drying are separate. The local policy requires a full set of tray reports, known occupancy, tagged rolls with drying instructions, fresh observations and an explicit unit choice. A manual stop places the unit on hold. Disabling future starts leaves running cycles under printer control.

## Home Assistant

Home Assistant can use the [Clawprint integration](https://github.com/mthole/clawprint-homeassistant) for verified status and video, or a [camera-only viewer](QUICKSTART.md#camera-only). The integration polls every 15 seconds and uses the current event list as its baseline after setup or a connection gap. The standalone installer reads its own printer reports directly. Designate a single owner for automatic drying and balance deductions. Duplicate writers can start heat or double-count usage.

The source retains a file bridge and optional push implementation for existing operators with their own infrastructure. The standalone Compose project uses separate volumes, refuses existing bridge data and never asks for Apple signing keys. The hosted option uses a separate, opt-in protocol.

## Notifications

Clawprint 0.2 builds 4–7 use the same beta host as server 0.2.1 and later. The server advertises `notificationRelay:clawprint-push.crashprone.com` in its features. The iPhone checks the whole value against its own fixed host. It never takes a registration URL from the LAN. If the versions disagree, local features remain available. Update both clients to enable alerts.

1. The paired iPhone asks its local server for `GET /v1/relay`. It verifies the public Ed25519 route derived from that pairing and asks the user for permission. A server with `CLAWPRINT_RELAY=0` in its environment omits the entire interface.
2. The official app signs a one-time challenge with Apple App Attest and registers the route and its APNs targets with the hosted service over HTTPS. The home server never receives the Apple device token.
3. `POST /v1/relay/enable` verifies the registration with a signed request and remembers consent for that one pairing. `POST /v1/relay/test` sends a test alert and `POST /v1/relay/disable` removes the local subscription and requests remote removal. These local endpoints require a valid phone credential.
4. The server sends signed event and progress messages to `https://clawprint-push.crashprone.com/v1/send` in a separate task. Messages use random IDs and a limited set of structured fields. The hosted service constructs Apple payloads, rejects replays and manages a separate activity channel for each participating phone. Only that phone can retrieve its channel from the local status endpoint.
5. Server restarts restore subscriptions from the data volume. Removing a pairing blocks new sends. Local monitoring, video and controls work independently of internet delivery. See [privacy and retention](SECURITY.md#optional-notifications).

### Per-printer delivery

The app reads and changes its own subscription with `POST /v2/printers/{id}/notifications`. An extra printer requires both a current grant and explicit opt-in. A phone can follow an additional printer while silencing the original. A topic override affects only that phone and printer. Removing the override restores its per-phone defaults.

The hosted relay accepts a signed list of opaque topics through the phone’s enrollment. Each extra topic derives from a specific printer, pairing and grant. Runs and channels are independent. Revoking and regranting access creates a new topic. The relay must support this enrollment before the app can opt into a second machine. Status and video work independently.

Advanced installations with direct APNs use an installation-specific Keychain proof and increasing request sequence to carry choices across a token change. Only the proof digest is stored by the server. Sign-out invalidates the registration. A direct notification action must match both the installation and printer, and the app verifies current permissions and task identity. Unbound legacy actions require review in the app.

### Per-phone choices and first-layer timing

Starting with 0.6, `GET /v1/state` advertises `supportsAlertOptions` when a phone can read and save its alert choices. Send an authenticated `POST /v1/notification-options` with `{}` to read, or `{"options":{"muted":["firstLayer","runoutNotice"]}}` to replace the muted set. The result is the saved options. The public server uses the authenticated phone pairing. It rejects an explicit device token, browser sessions, camera and Home Assistant credentials. The direct APNs installation additionally needs its existing registration in the body.

Choices stay on the local server. The default is an empty muted set. Selection never opts a device in. Revoking and pairing again starts with the defaults. Each event stays available in history, including the runout notice and the pause for replacement. A muted event with a Live Activity change travels as a progress update with no alert or event ID. Otherwise the server skips delivery for that pairing. An explicit test notification is independent of these choices.

The wire name `firstLayerDone` is unchanged. The first-layer prompt needs live reports for layer 1, a transition to layer 2 and 15 seconds of continued printing without an inspection, fault or pause. A long gap breaks the observation. The same result is exposed as `firstLayerChecked` to keep the phone’s optional tip in sync. This is a prompt for visual inspection. It cannot certify adhesion.

## Persistence and updates

The stable Compose project name is `clawprint`. Keep the same Docker host, project name, volumes and hidden `.env` when updating. Record customizations, stop the previous release, back up the volumes privately, and copy the new installer files alongside the existing `.env`. Start the new version and verify with `./clawprint doctor --camera`. Avoid two active relays for one printer. Keep the previous installer and volume backups until verified.

To inspect an existing inventory in isolation, use the image’s `check-data` command with the data volume mounted **read-only** at `/data` and Docker networking disabled. It validates inventory and notification state and reports aggregate counts. It cannot verify camera, push delivery or the actual printer. Never publish a volume backup.

### Moving from 0.6.0

Version 0.7 migrates the original printer on first startup. Its registry lives in `/data/printers.json`, with separate state directories under `/data/printers/{id}/`. It preserves the original TLS identity, pairing, history, subscriptions and balances. Printer codes stay in the separate `printer` volume. The migration can resume after interruption. Never run both server versions against the same volumes.

1. [Download the Linux installer](https://github.com/mthole/clawprint-server/blob/v0.7.1/README.md#upgrade) into a separate folder on the same host and run `./clawprint prepare` there. Between jobs, stop the old stack with `./clawprint stop`. Make a private, restorable snapshot of both Docker volumes (`clawprint_data` and `clawprint_printer` with default Compose names) plus the installer folder and hidden `.env`. Check your actual volume names first.
2. Copy the old `.env` into the new folder with its permissions intact. Preserve the Compose project name. Review any custom volume mounts, image overrides and proxy changes. Use `./clawprint start` in the new directory. Setup is for first-time installation or reconfiguration.
3. Before changing inventory, running a print or granting access, check `./clawprint printers`, `./clawprint doctor --camera`, the existing phone pairing and the original roll balances. Then follow the [setup guide](QUICKSTART.md#add-a-second-printer).
4. If verification fails, stop the new server and restore the matching snapshot and old folder together before restarting the old version. Once balances, permissions or jobs have changed, preserve the current data and reconcile those changes before any restore. Starting an older version on an upgraded volume can silently use stale records.

### Restoring a pre-upgrade backup

Keep backups local and private. The archive from the [standard upgrade](https://github.com/mthole/clawprint-server/blob/v0.7.1/README.md#upgrade) has `data/` and `printer/` at the root. Preserve both upgraded volumes before recovery. On a stopped installation, restore the two directories into **empty** volumes with the original ownership and permissions. Reuse the original folder, `.env`, Docker project name and image together. Never combine an old ledger with a new registry. Recheck the original phone and balances before issuing commands.

## Verifying the Studio helper

The installer ships the tracked `scripts/studio.py` as a standalone file. The Docker build copies the same file beside the accounting worker in `/app`. Both paths call the same layer parser. The release script reads an allowlist of ordinary files and creates only one generated entry, `SHA256SUMS`.

Run `python3 -B Tests/Smoke/test_release.py` to check the archive contents, reproducibility and standalone helper without Docker. For checkout-only work on `packaging/usage.py`, include `scripts` on the module path. This checks the shared parser without starting the worker or contacting a printer.

```sh
PYTHONPATH=packaging:scripts python3 -B -c 'import studio, usage; assert usage.cumulative is studio.cumulative'
```
