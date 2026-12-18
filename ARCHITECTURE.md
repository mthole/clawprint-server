# Local deployment

```text
iPhone ────────────┐
Web dashboard ─────┼─ HTTPS :8443 ─ Clawprint ── MQTT/TLS :8883 ── H2C
Home Assistant ────┘                │    └────── FTPS :990 (opt-in)
(status and video)                  └─ loopback ─ go2rtc ─ RTSPS :322
```

On Linux amd64 and arm64, the Swift service publishes the single HTTPS port. The camera container shares the service’s network namespace and listens on loopback. The go2rtc API and RTSP re-serving stay private.

## Shared video

All Clawprint clients use the same named go2rtc source. It opens one RTSPS connection shared by all downstream viewers. One reader drains the H.264 transport stream into a bounded memory buffer, splits at keyframes and uses presentation timestamps for duration. The phone and web dashboard receive relative HLS playlists with the same immutable media segments. One slow browser or a retry can’t drain another viewer’s data. Each request is authorized independently. Home Assistant can consume the same bytes as a continuous MPEG-TS response over HTTPS. Still requests share a short-lived frame cache.

By default the reader winds down after eight seconds without viewers. The `printing` mode holds it open while fresh telemetry indicates an active or paused job. The `always` mode continuously requests video and backs off after failures. A viewer can retry immediately. The in-memory ring is limited to 14 segments and 24 MiB. The sidecar releases the printer camera when its consumers are gone. A preloaded Home Assistant camera, a thumbnail refresh or a still for an event can also open the camera. Other software pointed directly at the H2C still makes its own connections.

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

The server requests a full report on connect, merges status updates and reconnects with backoff. Printer-reported spool balances take precedence. Opening a previously closed door after a matching completed job clears the finished presentation while retaining event history.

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

### Per-phone choices and first-layer timing

Starting with 0.6, `GET /v1/state` advertises `supportsAlertOptions` when a phone can read and save its alert choices. Send an authenticated `POST /v1/notification-options` with `{}` to read, or `{"options":{"muted":["firstLayer","runoutNotice"]}}` to replace the muted set. The result is the saved options. The public server uses the authenticated phone pairing. It rejects an explicit device token, browser sessions, camera and Home Assistant credentials. The direct APNs installation additionally needs its existing registration in the body.

Choices stay on the local server. The default is an empty muted set. Selection never opts a device in. Revoking and pairing again starts with the defaults. Each event stays available in history, including the runout notice and the pause for replacement. A muted event with a Live Activity change travels as a progress update with no alert or event ID. Otherwise the server skips delivery for that pairing. An explicit test notification is independent of these choices.

The wire name `firstLayerDone` is unchanged. The first-layer prompt needs live reports for layer 1, a transition to layer 2 and 15 seconds of continued printing without an inspection, fault or pause. A long gap breaks the observation. The same result is exposed as `firstLayerChecked` to keep the phone’s optional tip in sync. This is a prompt for visual inspection. It cannot certify adhesion.

## Persistence and updates

The stable Compose project name is `clawprint`. Keep the same Docker host, project name, volumes and hidden `.env` when updating. Record customizations, stop the previous release, back up the volumes privately, and copy the new installer files alongside the existing `.env`. Start the new version and verify with `./clawprint doctor --camera`. Avoid two active relays for one printer. Keep the previous installer and volume backups until verified.

To inspect an existing inventory in isolation, use the image’s `check-data` command with the data volume mounted **read-only** at `/data` and Docker networking disabled. It validates inventory and notification state and reports aggregate counts. It cannot verify camera, push delivery or the actual printer. Never publish a volume backup.

## Verifying the Studio helper

The installer ships the tracked `scripts/studio.py` as a standalone file. The Docker build copies the same file beside the accounting worker in `/app`. Both paths call the same layer parser. The release script reads an allowlist of ordinary files and creates only one generated entry, `SHA256SUMS`.

Run `python3 -B Tests/Smoke/test_release.py` to check the archive contents, reproducibility and standalone helper without Docker. For checkout-only work on `packaging/usage.py`, include `scripts` on the module path. This checks the shared parser without starting the worker or contacting a printer.

```sh
PYTHONPATH=packaging:scripts python3 -B -c 'import studio, usage; assert usage.cumulative is studio.cumulative'
```
