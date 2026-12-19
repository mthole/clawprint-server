# Third-party software

Clawprint Server uses [BambuKit](https://github.com/mthole/BambuKit), including its [ha-bambulab notice](https://github.com/mthole/BambuKit/blob/0.2.1/NOTICE.md). The [ha-bambulab implementation](https://github.com/greghesp/ha-bambulab) informed interpretation of Bambu slice metadata and AMS mappings. The local worker is an independent, conservative reader.

Exact Swift dependencies are listed in [Package.resolved](Package.resolved). Top-level dependency license files and notices are included in the server image at `/app/licenses`. The Swift runtime is distributed under the [Swift project license](https://www.swift.org/LICENSE.txt). System package notices are under `/usr/share/doc` in the Ubuntu-based container.

The Compose project separately pulls [go2rtc](https://github.com/AlexxIT/go2rtc) by immutable image digest. That image includes its own [FFmpeg](https://ffmpeg.org/legal.html) distribution. Clawprint does not redistribute the camera image or Bambu Lab firmware.

The frame camera uses the [OpenBambuAPI video protocol notes](https://github.com/Doridian/OpenBambuAPI/blob/main/video.md). The five public Bambu Lab printer trust anchors in `PrinterRoots.pem` match the certificates in Bambu Studio’s `cert/printer.cer` and [OpenBambuAPI’s public bundle](https://github.com/Doridian/OpenBambuAPI/blob/main/examples/ca_cert.pem). They apply only to the TLS snapshot reader.

The browser monitor includes the unmodified light build of [hls.js 1.7.5](https://github.com/video-dev/hls.js/tree/v1.7.5) under the Apache License 2.0. Its upstream copyright notice and license are in the image at `/app/licenses/hls.js/LICENSE`.
