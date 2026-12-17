# Security and privacy

**Use a trusted private network.** Do not port-forward the API, MQTT, FTPS or the camera. The packaged service binds HTTPS to the host address you choose. Firewall it to your own clients. A private VPN with appropriate access controls can extend reachability. The installer creates no cloud tunnel, remote administration account or shared vendor password.

## Trust boundaries

- LAN Only and Developer Mode affect printer access controls. Read [Bambu Lab’s security whitepaper](https://cdn1.bambulab.com/trust-center/file/bambulab-security-whitepaper-en.pdf#page=15) before changing those settings. The local printer links use TLS, but the service does not validate the printer’s self-issued MQTT, FTPS or RTSPS certificate. Someone who can impersonate the printer on that network could obtain the LAN code. Keep the printer and server on trusted or appropriately isolated segments.
- Clawprint generates a per-installation certificate. Its SHA-256 fingerprint and a single-use random invitation are conveyed by QR. Scan only a code generated on **your own server**. The iOS app checks the leaf certificate and private origin before transmitting the invitation. No system-wide CA installation is required.
- Keep terminal scrollback, screen sharing and clipboard access in mind when pairing. Never attach a QR, access code, API token, camera URL, pairing record, complete log or printer file to an issue.
- A paired phone can see camera images, jobs and history and edit the local inventory. If you enable controls, **all** paired phones receive those controls. Check `./clawprint devices` first. Revoke lost devices. New requests, including video requests, lose access immediately after revocation. A previously buffered frame or an offline widget may remain visible.
- The short-lived invitation and the device credentials are hashed on the server. The phone stores its credential and certificate fingerprint in Keychain. The camera uses a separate derived key. Treat camera URLs as credentials.
- The printer access code is stored in the local `printer` Docker volume, separate from `.env`. It must be available to the relay at runtime. Docker administrators can read these volumes and processes. Restrict Docker access and protect backups.
- The `data` volume stores the certificate and key, pairing hashes, filament state, local job metadata, events and event snapshots. Snapshot retention is approximately one day, with cleanup on use or restart. Event history and inventory persist. The optional FTPS worker keeps print archives in memory. No photos or credentials are bundled with the installer.
- Rotate the one-year certificate before expiry or when changing the host address. `./clawprint rotate` replaces it and unpairs phones. Retired identity files remain in the protected data volume for operator recovery. Update the LAN code on the printer if it was disclosed, then run setup again.

## Reporting

Report a suspected vulnerability privately to the repository owner. Give a minimal description and affected release. Do not share reproduction details publicly before a fix is available.
