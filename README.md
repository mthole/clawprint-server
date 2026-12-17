# Clawprint Server

Monitor a Bambu Lab H2C from an iPhone on your home network. One Docker Compose project runs the Clawprint API and a private camera relay. The phone pairs directly with your server. No Bambu account, Home Assistant, public hostname, Apple developer account or inbound internet access is required for the local configuration.

**Pilot scope** · One H2C per project, dynamic AMS trays, iPhone app distributed separately via invite-only TestFlight. The portable package has been exercised against a simulated H2C with one four-tray AMS and one AMS HT. Real installations and firmware versions can differ.

## Quick start

Use Docker Desktop on a Mac or Docker Engine with the Compose plugin on Linux. Choose an always-on host on the same trusted LAN as your printer. Check [requirements and the printer’s LAN settings](QUICKSTART.md#before-you-start) before starting.

[Download the installer](https://github.com/mthole/clawprint-server/releases/download/v0.1.0/clawprint-0.1.0.zip) and extract it. Or run this from a terminal on the Docker host in a new directory.

```sh
curl -fL https://github.com/mthole/clawprint-server/releases/download/v0.1.0/clawprint-0.1.0.tar.gz -o clawprint-0.1.0.tar.gz
tar -xzf clawprint-0.1.0.tar.gz
cd clawprint-0.1.0
./clawprint setup
```

The installer chooses the Linux arm64 or amd64 image for the Docker engine. Enter the printer IP, Docker host IP, printer serial, display name and LAN code when prompted. The code is hidden as you type.

```sh
./clawprint doctor --camera
./clawprint pair
```

Expect a recent report, your number of AMS units and a JPEG check. In **Clawprint 0.2 (2) or newer**, tap **Scan pairing code**. Each code is single-use and lasts five minutes. Don’t share the QR code, LAN code or configuration files. The doctor check works without an iPhone.

[Full setup, options and troubleshooting](QUICKSTART.md) · [Security and data](SECURITY.md) · [Architecture and limitations](ARCHITECTURE.md)

## What works locally

| Feature | How it works |
| --- | --- |
| Printer status | Direct MQTT over TLS, job, progress, layers, temperatures and error history |
| Video | A single RTSPS relay with HLS and still images, available to paired phones |
| AMS | Trays, remaining estimates, climate and drying status from the printer |
| Manual inventory | Local balances for rolls without printer-reported levels |
| Print controls | Disabled on first install. Enable explicitly on the host |
| Auto-dry | Separate opt-in per unit. Requires verifiable material instructions |
| Usage estimates | Experimental. Requires host and in-app opt-in, matching local print metadata and an unambiguous mapping |
| Home Assistant | Optional. The installer runs independently and imports nothing from an existing installation |
| Apple notifications and Live Activities | Unavailable in local mode. No developer signing keys are distributed |

The iOS client is a separate private beta. You can run the server checks without access to it. Third-party apps can use the typed [BambuKit](https://github.com/mthole/BambuKit) protocol.

## Build from source

```sh
git clone https://github.com/mthole/clawprint-server.git
cd clawprint-server
git checkout installer-0.1.0-r2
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
```

The last test runs an isolated, loopback-only simulated printer, camera and two clients. It checks TLS, pairing, video, feature gates, revocation, restarts and cleanup. The fixture generates a video pattern locally. It has no route to a physical printer.

## License

MIT. See [LICENSE](LICENSE) and [third-party notices](NOTICE.md). This is an independent project and is unaffiliated with Bambu Lab.
