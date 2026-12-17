# Local deployment

```text
iPhone ── HTTPS :8443 ── Clawprint ────────── MQTT/TLS :8883 ── H2C
                         │       └───────── FTPS :990 (opt-in)
                         └── 127.0.0.1:1984 ── go2rtc ── RTSPS :322
```

The Swift service is the only published container. The camera relay shares its network namespace and listens on loopback. Clawprint exposes a restricted list of HLS resources and JPEG frames. The general go2rtc API and RTSP re-serving stay private.

## Interfaces

- `GET /health` reports process health. Use `./clawprint doctor` to confirm the printer is reporting.
- `POST /pair` exchanges a short-lived invitation for one phone credential. Authenticate the certificate from the local code before exchanging anything. Redirects must be refused.
- Authenticated `/v1/state`, `/v1/events` and `/v1/snapshot.jpg` supply the dashboard. A camera-only key is scoped to that phone. `DELETE /v1/pairing` revokes the caller.
- `POST /v1/filament` applies revision-checked inventory edits. `POST /v1/commands` also requires explicit operator opt-in and a fresh report. A command acknowledgement confirms dispatch. Check subsequent printer status for the physical result.
- See the [versioned protocol types](https://github.com/mthole/BambuKit/tree/0.1.0/Sources/BambuKit) and [integration test](Tests/Smoke/test_stack.py) for the wire format.

## What the printer supplies

The server requests a full report on connect, merges status updates and reconnects with backoff. Printer-reported spool balances take precedence. Opening a previously closed door after a matching completed job clears the finished presentation while retaining event history.

Manual estimates are local inventory. The optional usage worker uses implicit FTPS, downloads a bounded matching 3MF into memory, and reads only the selected plate’s slice metadata. It does not extract an archive to disk or upload to the printer. Unsupported tasks, old cache files, missing FTPS commands, skipped objects in slice metadata, ambiguous matches, inconsistent weights, incomplete mappings and changed rolls can prevent settlement. A slicer estimate cannot measure purges, splices, failures or physical swaps perfectly. Review uncertain jobs. Further testing on physical H2C firmware is needed.

Host controls and automatic drying are separate. The local policy requires a full set of tray reports, known occupancy, tagged rolls with drying instructions, fresh observations and an explicit unit choice. A manual stop places the unit on hold. Disabling future starts leaves running cycles under printer control.

## Home Assistant

The distributed install does not poll a Home Assistant API or need HA helpers, MQTT mirroring, add-ons or credentials. Home Assistant can keep its own dashboard for household graphs. Designate a single owner for automatic drying and balance deductions. Duplicate writers can start heat or double-count usage.

The source retains a file bridge and optional push implementation for existing operators with their own infrastructure. The standalone Compose project uses separate volumes, refuses existing bridge data and never asks for Apple signing keys. The hosted option uses a separate, opt-in protocol.

## Notifications

Build 4 and server 0.2.1 agree on the beta host. The server advertises `notificationRelay:clawprint-push.crashprone.com` in its features. The iPhone checks the whole value against its own fixed host. It never takes a registration URL from the LAN. If the versions disagree, local features remain available. Update both clients to enable alerts.

1. The paired iPhone asks its local server for `GET /v1/relay`. It verifies the public Ed25519 route derived from that pairing and asks the user for permission. A server with `CLAWPRINT_RELAY=0` in its environment omits the entire interface.
2. The official app signs a one-time challenge with Apple App Attest and registers the route and its APNs targets with the hosted service over HTTPS. The home server never receives the Apple device token.
3. `POST /v1/relay/enable` verifies the registration with a signed request and remembers consent for that one pairing. `POST /v1/relay/test` sends a test alert and `POST /v1/relay/disable` removes the local subscription and requests remote removal. These local endpoints require a valid phone credential.
4. The server sends signed event and progress messages to `https://clawprint-push.crashprone.com/v1/send` in a separate task. Messages use random IDs and a limited set of structured fields. The hosted service constructs Apple payloads, rejects replays and manages a separate activity channel for each participating phone. Only that phone can retrieve its channel from the local status endpoint.
5. Server restarts restore subscriptions from the data volume. Removing a pairing blocks new sends. Local monitoring, video and controls work independently of internet delivery. See [privacy and retention](SECURITY.md#optional-notifications).

## Persistence and updates

The stable Compose project name is `clawprint`. Keep the same Docker host, project name, volumes and hidden `.env` when updating. Record customizations, stop the previous release, back up the volumes privately, and copy the new installer files alongside the existing `.env`. Start the new version and verify with `./clawprint doctor --camera`. Avoid two active relays for one printer. Keep the previous installer and volume backups until verified.

To inspect an existing inventory in isolation, use the image’s `check-data` command with the data volume mounted **read-only** at `/data` and Docker networking disabled. It validates inventory and notification state and reports aggregate counts. It cannot verify camera, push delivery or the actual printer. Never publish a volume backup.
