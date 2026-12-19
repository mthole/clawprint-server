#!/bin/sh
# The server updates /printer/sources atomically. Reload the camera process
# only when this list changes. Existing printer monitoring stays connected.
set -eu
umask 077
current() {
    if [ -f /printer/sources ]; then cat /printer/sources; fi
    if [ -f /printer/original-off ]; then printf 'disabled\n'; fi
}
render() {
    if [ -f /printer/original-off ]; then
        sed '/^  printer:/d' /config/go2rtc.yaml > /tmp/clawprint.yaml
    else
        if [ -f /printer/code ]; then
            PRINTER_ACCESS_CODE="$(cat /printer/code)"
            export PRINTER_ACCESS_CODE
        fi
        cp /config/go2rtc.yaml /tmp/clawprint.yaml
    fi
    if [ -f /printer/sources ]; then
        while read -r key host; do
            case "$key" in *[!a-f0-9-]*|'') exit 1;; esac
            case "$host" in *[!0-9.]*|'') exit 1;; esac
            [ -r "/printer/$key.code" ] || continue
            tag=$(echo "$key" | tr -d '-')
            value=$(cat "/printer/$key.code")
            case "$value" in *[!a-zA-Z0-9]*|'') continue;; esac
            export "CP_$tag=$value"
            printf '  cp_%s: "rtspx://bblp:${CP_%s}@%s:322/streaming/live/1"\n' "$tag" "$tag" "$host" >> /tmp/clawprint.yaml
        done < /printer/sources
    fi
}
# Run each generation in a subshell so obsolete camera credentials go away.
trap 'kill "$child" 2>/dev/null || true; wait "$child" || true; exit 0' TERM INT
while :; do
    generation=$(current)
    (render && exec /usr/local/bin/go2rtc -config /tmp/clawprint.yaml) &
    child=$!
    while kill -0 "$child" 2>/dev/null; do
        sleep 2
        [ "$(current)" = "$generation" ] || break
    done
    if ! kill -0 "$child" 2>/dev/null; then wait "$child" || true; exit 1; fi
    kill "$child" 2>/dev/null || true
    wait "$child" || true
done
