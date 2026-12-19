# syntax=docker/dockerfile:1
FROM swift:6.3-noble AS build
WORKDIR /src
COPY Package.swift Package.resolved ./
RUN swift package resolve --force-resolved-versions
COPY Sources ./Sources
COPY Tests/ClawprintServiceTests/ Tests/ClawprintServiceTests/
RUN swift --version && swift build -j 3 -c release --static-swift-stdlib --disable-automatic-resolution && \
    mkdir -p /out && bin="$(swift build -c release --show-bin-path)" && \
    cp "$bin/clawprint-server" /out/ && strip --strip-unneeded /out/clawprint-server && \
    cp -R "$bin/BambuKit_BambuKit.resources" /out/ && \
    cp -R "$bin/ClawprintServer_ClawprintService.resources" /out/ && \
    mkdir -p /out/licenses && \
    find .build/checkouts -mindepth 2 -maxdepth 2 -type f \
        \( -iname 'license*' -o -iname 'notice*' -o -iname 'copying*' \) \
        -exec cp --parents {} /out/licenses/ \;

# Fetch the pinned browser player at build time only. No CDN traffic from a LAN viewer.
FROM ubuntu:noble AS hls
ADD --checksum=sha256:abcddc768851c45d70afb3edade9b3e5a2307e2d8380232446b0d51073e1a14e https://registry.npmjs.org/hls.js/-/hls.js-1.7.5.tgz /hls.tgz
RUN tar -xzf /hls.tgz package/dist/hls.light.min.js package/LICENSE

FROM ubuntu:noble AS runtime
LABEL org.opencontainers.image.source="https://github.com/mthole/clawprint-server"
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates openssl qrencode python3-minimal libpython3-stdlib \
    && rm -rf /var/lib/apt/lists/* && install -d -m 700 -o 1000 -g 1000 /data /printer && touch /data/.initialized /printer/.initialized
COPY --from=build /out/ /app/
# SwiftPM preserves the checkout's file mode. The service runs as UID 1000.
RUN chmod 0444 /app/ClawprintServer_ClawprintService.resources/PrinterRoots.pem
COPY --chmod=755 packaging/entrypoint /app/entrypoint
COPY --chmod=644 packaging/*.py scripts/studio.py /app/
COPY --chmod=644 LICENSE /app/
COPY --from=hls /package/LICENSE /app/licenses/hls.js/LICENSE
COPY --from=hls /package/dist/hls.light.min.js /app/web/hls.light.min.js
COPY --chmod=644 Web/index.html Web/monitor.css Web/monitor.js Web/editor.js Web/apple-touch-icon.png Web/favicon.ico /app/web/
USER 1000:1000
ENV CLAWPRINT_DATA=/data PORT=8443 PYTHONDONTWRITEBYTECODE=1
EXPOSE 8443
HEALTHCHECK --interval=20s --start-period=8s --timeout=6s CMD ["/app/entrypoint","health"]
ENTRYPOINT ["/app/entrypoint"]
