#!/usr/bin/env bash

: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is required}"
STATE_DIR="$XDG_RUNTIME_DIR/whisper"
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

STATE_FILE="$STATE_DIR/state"
BACKEND_FILE="$STATE_DIR/backend"
MODE_FILE="$STATE_DIR/mode"
CLIPBOARD_HASH_FILE="$STATE_DIR/clipboard.sha256"

STATE="idle"
if [ -f "$STATE_FILE" ]; then
    STATE=$(cat "$STATE_FILE")
fi

BACKEND="cloud"
if [ -f "$BACKEND_FILE" ]; then
    BACKEND=$(cat "$BACKEND_FILE")
fi

MODE="type"
if [ -f "$MODE_FILE" ]; then
    MODE=$(cat "$MODE_FILE")
fi
case "$MODE" in
    type|clipboard) ;;
    *) MODE="type" ;;
esac

idle_json() {
    case "$BACKEND" in
        cloud)
            echo "{\"text\":\"\uf131\",\"tooltip\":\"Whisper: idle — cloud mode (right-click to switch)\",\"class\":\"inactive\"}"
            ;;
        *)
            echo "{\"text\":\"\uf131\",\"tooltip\":\"Whisper: idle — local mode (right-click to switch)\",\"class\":\"inactive\"}"
            ;;
    esac
}

clipboard_holds_transcription() {
    [ -f "$CLIPBOARD_HASH_FILE" ] || return 1
    command -v wl-paste >/dev/null 2>&1 || return 1
    command -v sha256sum >/dev/null 2>&1 || return 1

    local stored current
    stored=$(cat "$CLIPBOARD_HASH_FILE" 2>/dev/null) || return 1
    [ -n "$stored" ] || return 1

    if ! current=$(timeout 0.5 wl-paste --no-newline --type text 2>/dev/null); then
        return 1
    fi

    current=$(printf '%s' "$current" | sha256sum | awk '{print $1}') || return 1
    [ "$stored" = "$current" ]
}

case "$STATE" in
    preparing)
        echo "{\"text\":\"\uf110\",\"tooltip\":\"Whisper: preparing microphone ($BACKEND, $MODE mode)...\",\"class\":\"preparing\"}"
        ;;
    recording)
        echo "{\"text\":\"\uf130\",\"tooltip\":\"Whisper: recording ($BACKEND, $MODE mode)\",\"class\":\"recording\"}"
        ;;
    transcribing)
        echo "{\"text\":\"\uf252\",\"tooltip\":\"Whisper: transcribing ($BACKEND)\",\"class\":\"transcribing\"}"
        ;;
    clipboard)
        if clipboard_holds_transcription; then
            echo "{\"text\":\"\uf0ea\",\"tooltip\":\"Whisper: transcription in clipboard — Ctrl+V / Ctrl+Shift+V to paste\",\"class\":\"clipboard\"}"
        else
            idle_json
        fi
        ;;
    error)
        echo "{\"text\":\"\uf131\",\"tooltip\":\"Whisper: error ($BACKEND)\",\"class\":\"error\"}"
        ;;
    idle|*)
        idle_json
        ;;
esac
