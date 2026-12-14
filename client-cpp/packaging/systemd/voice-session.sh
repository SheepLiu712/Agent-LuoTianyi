#!/bin/sh
# Run in the compositor/login user's manager, with its socket and authorization.
set -eu
reject() {
    printf 'agentluo voice session: %s; use agentluo-voice.service for headless voice.\n' "$1" >&2
    if [ "$mode" = --check ]; then exit 1; fi
    exit 78
}
mode=${1:---check}
case "$mode" in --check|--run) ;; *) reject 'expected --check or --run' ;; esac
if [ -z "${XDG_RUNTIME_DIR:-}" ] || [ ! -d "$XDG_RUNTIME_DIR" ] || [ ! -w "$XDG_RUNTIME_DIR" ]; then
    reject 'XDG_RUNTIME_DIR is missing or inaccessible'
fi
driver=${SDL_VIDEODRIVER:-}
if [ -z "$driver" ]; then
    if [ -n "${WAYLAND_DISPLAY:-}" ]; then driver=wayland; else driver=x11; fi
fi
case "$driver" in
    wayland)
        [ -n "${WAYLAND_DISPLAY:-}" ] || reject 'WAYLAND_DISPLAY is missing'
        case "$WAYLAND_DISPLAY" in
            /*) socket=$WAYLAND_DISPLAY ;;
            *) socket=$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY ;;
        esac
        [ -S "$socket" ] && [ -r "$socket" ] && [ -w "$socket" ] || reject 'Wayland socket is unavailable'
        ;;
    x11)
        case "${DISPLAY:-}" in
            :*|unix:*) local_display=${DISPLAY#unix}; number=${local_display#:}; number=${number%%.*} ;;
            *) reject 'DISPLAY must name a local X11 display (:N or unix:N)' ;;
        esac
        case "$number" in ''|*[!0-9]*) reject 'invalid local X11 display' ;; esac
        [ -S "/tmp/.X11-unix/X$number" ] || reject 'X11 socket is unavailable'
        if [ -z "${XAUTHORITY:-}" ] && [ -n "${HOME:-}" ]; then XAUTHORITY=$HOME/.Xauthority; fi
        [ -n "${XAUTHORITY:-}" ] && [ -r "$XAUTHORITY" ] || reject 'readable XAUTHORITY is required'
        export XAUTHORITY
        ;;
    *) reject 'SDL_VIDEODRIVER must be wayland or x11; direct KMSDRM requires board integration' ;;
esac
if [ "$mode" = --check ]; then exit 0; fi
export SDL_VIDEODRIVER=$driver
exec /usr/bin/agentluo-cpp --profile /usr/share/agentluo/profiles/tspi3m-voice.json \
    --module-dir /usr/lib/agentluo/modules
