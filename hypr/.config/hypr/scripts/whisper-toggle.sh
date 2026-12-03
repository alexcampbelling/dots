#!/usr/bin/env bash
set -euo pipefail
umask 077

: "${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is required}"
STATE_DIR="$XDG_RUNTIME_DIR/whisper"
mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"

# Transcript history is persistent; only the live recording state stays in the
# per-session runtime directory.
LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/whisper"
mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR"

STATE_FILE="$STATE_DIR/state"
RECORDING="$STATE_DIR/recording.raw"
PIDFILE="$STATE_DIR/record.pid"
WAV="$STATE_DIR/recording.wav"
MODE_FILE="$STATE_DIR/mode"
CLIPBOARD_HASH_FILE="$STATE_DIR/clipboard.sha256"
LOG="$LOG_DIR/whisper.log"
MIC="@DEFAULT_SOURCE@"
BACKEND_FILE="$STATE_DIR/backend"

# Keep existing logs owner-only too (older versions created them 0644).
if [ -e "$LOG" ]; then
    chmod 600 "$LOG" 2>/dev/null || true
fi

# Waybar's custom/whisper module uses "signal": 9, so every state change must
# poke it to re-run whisper-status.sh (otherwise the icon waits up to 1s).
refresh_waybar() {
    pkill -RTMIN+9 -x waybar 2>/dev/null || true
}

set_state() {
    printf '%s\n' "$1" > "$STATE_FILE"
    refresh_waybar
}

# `type` (default) types; `clipboard` copies; `paste` copies and sends the
# platform-appropriate paste shortcut. The mode is chosen when recording starts;
# either key stops an active recording and honors that stored mode.
REQUESTED_MODE="${1:-type}"
case "$REQUESTED_MODE" in
    type|clipboard|paste) ;;
    *)
        echo "[$(date -Iseconds)] ERROR: Unknown dictation mode: $REQUESTED_MODE" >> "$LOG"
        notify-send -t 5000 "Whisper" "Unknown dictation mode: $REQUESTED_MODE" --icon=dialog-error || true
        exit 2
        ;;
esac

BACKEND="${WHISPER_BACKEND:-cloud}"
if [ -f "$BACKEND_FILE" ]; then
    BACKEND=$(cat "$BACKEND_FILE")
fi

LOCAL_MODEL="${WHISPER_MODEL:-$HOME/.local/share/whisper-models/ggml-tiny.en-q5_1.bin}"

local_whisper_ready() {
    command -v whisper-cli >/dev/null 2>&1 && [ -r "$LOCAL_MODEL" ]
}

resolve_source() {
    if [ "$MIC" = "@DEFAULT_SOURCE@" ]; then
        pactl get-default-source 2>/dev/null || printf '%s' "$MIC"
    else
        printf '%s' "$MIC"
    fi
}

source_state() {
    local source="$1"
    pactl list sources 2>/dev/null | awk -v s="$source" '
        /^Source #/ { state=""; name="" }
        $1=="State:" { state=$2 }
        $1=="Name:" { name=$2; if (name==s) { print state; exit } }
    '
}

bluez_card_for_source() {
    local source="$1" card
    case "$source" in
        bluez_input.*)
            card="bluez_card.${source#bluez_input.}"
            printf '%s\n' "${card//:/_}"
            ;;
        *) return 1 ;;
    esac
}

card_profile() {
    local card="$1"
    pactl list cards 2>/dev/null | awk -v c="$card" '
        /^Card #/ { in_card=0 }
        $1=="Name:" && $2==c { in_card=1 }
        in_card && $1=="Active" && $2=="Profile:" { print $3; exit }
    '
}

mic_ready() {
    local source="$1" card profile state
    if card=$(bluez_card_for_source "$source"); then
        profile=$(card_profile "$card")
        [[ "$profile" == headset-head-unit* ]]
        return
    fi
    state=$(source_state "$source")
    [ "$state" = "RUNNING" ]
}

clipboard_matches_result() {
    local current
    current=$(timeout 0.3 wl-paste --no-newline --type text 2>/dev/null) || return 1
    [ "$current" = "$RESULT" ]
}

copy_result_to_clipboard() {
    if ! command -v wl-copy >/dev/null 2>&1; then
        echo "[$(date -Iseconds)] ERROR: wl-copy is not installed" >> "$LOG"
        notify-send -t 5000 "Whisper dictation" "Transcription succeeded, but wl-copy is not installed. The text is in $LOG." --icon=dialog-error || true
        return 1
    fi
    if ! printf '%s' "$RESULT" | wl-copy; then
        echo "[$(date -Iseconds)] ERROR: Failed to copy transcription to clipboard" >> "$LOG"
        notify-send -t 5000 "Whisper dictation" "Transcription succeeded, but copying to the clipboard failed. The text is in $LOG." --icon=dialog-error || true
        return 1
    fi
    if ! printf '%s' "$RESULT" | sha256sum | awk '{print $1}' > "$CLIPBOARD_HASH_FILE"; then
        echo "[$(date -Iseconds)] ERROR: Failed to save the clipboard fingerprint" >> "$LOG"
        notify-send -t 5000 "Whisper dictation" "Transcription is in the clipboard, but its status fingerprint could not be saved. The text is in $LOG." --icon=dialog-error || true
        return 1
    fi
    return 0
}

active_window_class() {
    command -v hyprctl >/dev/null 2>&1 || return 1
    hyprctl activewindow -j 2>/dev/null | jq -r '.class // empty' 2>/dev/null
}

is_terminal_class() {
    case "$1" in
        *term*|*Term*|kitty|Alacritty|alacritty|foot|wezterm|*wezterm*|*ghostty*|XTerm|xterm|URxvt|konsole|tilix|st)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

paste_shortcut() {
    local terminal="$1"
    if command -v ydotool >/dev/null 2>&1; then
        if [ "$terminal" -eq 1 ]; then
            ydotool key -d 2 29:1 42:1 47:1 47:0 42:0 29:0
        else
            ydotool key -d 2 29:1 47:1 47:0 29:0
        fi
        return
    fi
    if command -v wtype >/dev/null 2>&1; then
        if [ "$terminal" -eq 1 ]; then
            wtype -M ctrl -M shift v -m shift -m ctrl
        else
            wtype -M ctrl v -m ctrl
        fi
        return
    fi
    return 1
}

if [ "$BACKEND" = "local" ] && ! local_whisper_ready; then
    echo "[$(date -Iseconds)] ERROR: Local Whisper is not configured" >> "$LOG"
    set_state error
    echo "cloud" > "$BACKEND_FILE"
    notify-send -t 7000 "Whisper local mode unavailable" \
        "Run install.sh with --profile local-whisper, then download the tiny.en model to ~/.local/share/whisper-models/. Switched back to cloud mode." \
        --icon=dialog-error
    exit 1
fi

# --- If already recording: stop, transcribe, paste ---
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    RECORD_PID=$(cat "$PIDFILE")

    MODE=$(cat "$MODE_FILE" 2>/dev/null || echo type)
    case "$MODE" in
        type|clipboard|paste) ;;
        *) MODE=type ;;
    esac

    # The user has stopped, so show the transcribing spinner right away.
    set_state transcribing

    # Keep recording briefly longer to catch the audio tail still in the
    # PipeWire pipeline; 0.3s was verified not to clip the last word.
    sleep 0.3

    kill "$RECORD_PID" 2>/dev/null || true
    rm -f "$PIDFILE"
    # Wait for pw-record to exit and close the file instead of a fixed 0.2s
    # sleep; it normally exits within a few milliseconds. The loop caps the
    # wait at 0.5s in case it ignores SIGTERM.
    for _ in {1..50}; do
        kill -0 "$RECORD_PID" 2>/dev/null || break
        sleep 0.01
    done

    echo "[$(date -Iseconds)] Stopped recording (backend: $BACKEND)" >> "$LOG"

    if [ ! -s "$RECORDING" ]; then
        echo "[$(date -Iseconds)] WARNING: No audio captured" >> "$LOG"
        rm -f "$RECORDING"
        set_state idle
        exit 0
    fi

    RAW_BYTES=$(stat -c%s "$RECORDING" 2>/dev/null || echo 0)
    DURATION_TENTHS=$((RAW_BYTES * 10 / 32000))
    DURATION="$((DURATION_TENTHS / 10)).$((DURATION_TENTHS % 10))"
    echo "[$(date -Iseconds)] Raw audio: $RAW_BYTES bytes (~${DURATION}s)" >> "$LOG"

    if ! ffmpeg -hide_banner -loglevel error -y -f s16le -ar 16000 -ac 1 -i "$RECORDING" "$WAV" 2>>"$LOG"; then
        echo "[$(date -Iseconds)] ERROR: Failed to convert recording" >> "$LOG"
        rm -f "$RECORDING" "$WAV"
        set_state error
        exit 1
    fi
    rm -f "$RECORDING"

    case "$BACKEND" in
        cloud)
            if ! RESULT=$("$HOME/.config/hypr/scripts/whisper-cloud.sh" "$WAV"); then
                rm -f "$WAV"
                set_state error
                exit 1
            fi
            ;;
        local)
            if ! RESULT=$(whisper-cli -m "$LOCAL_MODEL" -f "$WAV" --no-timestamps --language en 2>>"$LOG"); then
                rm -f "$WAV"
                set_state error
                notify-send -t 5000 "Whisper local mode failed" "Check the local model and whisper.cpp installation." --icon=dialog-error
                exit 1
            fi
            ;;
        *)
            rm -f "$WAV"
            set_state error
            notify-send -t 5000 "Whisper backend error" "Unknown backend: $BACKEND" --icon=dialog-error
            exit 1
            ;;
    esac
    rm -f "$WAV"

    RESULT=$(printf '%s' "$RESULT" | sed 's/^\[.*\] *//' | tr -s '[:space:]' ' ' | sed 's/^ *//;s/ *$//')

    echo "[$(date -Iseconds)] Transcription: ${RESULT:-<empty>}" >> "$LOG"

    if [ -z "$RESULT" ]; then
        set_state idle
        exit 0
    fi

    case "$MODE" in
        clipboard|paste)
            if ! copy_result_to_clipboard; then
                set_state error
                exit 1
            fi

            if [ "$MODE" = "clipboard" ]; then
                echo "[$(date -Iseconds)] Copied transcription to clipboard" >> "$LOG"
                notify-send -t 3000 "Whisper" "Transcription copied — Ctrl+V / Ctrl+Shift+V to paste" --icon=edit-paste || true
                set_state clipboard
                exit 0
            fi

            # Auto-paste mode. Wait for the just-copied text to be readable so
            # we never paste the previous clipboard contents.
            CLIPBOARD_READY=false
            for _ in {1..20}; do
                if clipboard_matches_result; then
                    CLIPBOARD_READY=true
                    break
                fi
                sleep 0.02
            done
            if [ "$CLIPBOARD_READY" != true ]; then
                echo "[$(date -Iseconds)] ERROR: Clipboard did not become ready for automatic paste" >> "$LOG"
                notify-send -t 5000 "Whisper" "Transcription copied, but the clipboard was not ready for automatic paste. Paste manually with Ctrl+V or Ctrl+Shift+V." --icon=edit-paste || true
                set_state clipboard
                exit 1
            fi

            WINDOW_CLASS=$(active_window_class || true)
            if is_terminal_class "$WINDOW_CLASS"; then
                PASTE_TERMINAL=1
                PASTE_KEYS="Ctrl+Shift+V"
            else
                PASTE_TERMINAL=0
                PASTE_KEYS="Ctrl+V"
            fi

            if paste_shortcut "$PASTE_TERMINAL"; then
                echo "[$(date -Iseconds)] Copied and pasted transcription (class: ${WINDOW_CLASS:-unknown}, keys: ${PASTE_KEYS})" >> "$LOG"
                set_state clipboard
                exit 0
            fi

            echo "[$(date -Iseconds)] ERROR: Failed to send automatic paste shortcut (class: ${WINDOW_CLASS:-unknown})" >> "$LOG"
            notify-send -t 5000 "Whisper" "Transcription copied, but automatic paste failed. Paste manually with Ctrl+V or Ctrl+Shift+V." --icon=edit-paste || true
            set_state clipboard
            exit 1
            ;;
        type)
            # ydotool injects through uinput, so every client (Chromium, Firefox,
            # X11, terminals) receives real key events. wtype is the fallback for
            # machines where the ydotool daemon is not available.
            if command -v ydotool >/dev/null 2>&1 \
                && printf '%s' "$RESULT" | ydotool type -H 2 -d 2 -f -; then
                :
            elif command -v wtype >/dev/null 2>&1 \
                && printf '%s' "$RESULT" | wtype -; then
                :
            else
                echo "[$(date -Iseconds)] ERROR: Both ydotool and wtype failed to type the transcription" >> "$LOG"
                notify-send -t 5000 "Whisper dictation" "Transcription succeeded, but no typing backend worked. Is ydotoold running?" --icon=dialog-error || true
                set_state error
                exit 1
            fi
            set_state idle
            exit 0
            ;;
    esac
fi

# --- Not recording: start recording ---
if [ -f "$PIDFILE" ]; then
    kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE"
fi

printf '%s\n' "$REQUESTED_MODE" > "$MODE_FILE"
echo "[$(date -Iseconds)] Recording requested (mic: $MIC, backend: $BACKEND, mode: $REQUESTED_MODE)" >> "$LOG"
set_state preparing

READY_START=$(date +%s%N)

# Native PipeWire capture (pw-record): goes straight through PipeWire's own
# protocol. Replaces `parec`, which negotiated a PulseAudio-compat shm
# stream through pipewire-pulse first — that extra layer does its own
# memfd/SCM_RIGHTS passing. Fewer fd transports = fewer in-flight fds.
if [ "$MIC" = "@DEFAULT_SOURCE@" ]; then
    pw-record --format=s16 --rate=16000 --channels=1 "$RECORDING" 2>>"$LOG" &
else
    pw-record --target="$MIC" --format=s16 --rate=16000 --channels=1 "$RECORDING" 2>>"$LOG" &
fi
RECORD_PID=$!
echo "$RECORD_PID" > "$PIDFILE"
echo "[$(date -Iseconds)] Record PID: $RECORD_PID" >> "$LOG"

# Bluetooth headsets start in A2DP (playback-only) and need to switch to HFP
# before the mic exists. Other sources are ready as soon as they report
# RUNNING. Do not start the "recording" state until that actually happens.
SOURCE=$(resolve_source)
READY=false
for _ in {1..60}; do
    if [ ! -f "$PIDFILE" ]; then
        # A second press stopped us while we were still preparing.
        exit 0
    fi
    if ! kill -0 "$RECORD_PID" 2>/dev/null; then
        rm -f "$PIDFILE" "$RECORDING"
        set_state error
        echo "[$(date -Iseconds)] ERROR: Recording failed to start (source: ${SOURCE:-unknown})" >> "$LOG"
        notify-send -t 5000 "Whisper" "Recording failed to start. Check the input source." --icon=dialog-error || true
        exit 1
    fi
    if mic_ready "$SOURCE"; then
        READY=true
        break
    fi
    sleep 0.05
done

if [ "$READY" != true ]; then
    kill "$RECORD_PID" 2>/dev/null || true
    rm -f "$PIDFILE" "$RECORDING"
    set_state error
    echo "[$(date -Iseconds)] ERROR: Microphone did not become ready in time (source: ${SOURCE:-unknown})" >> "$LOG"
    notify-send -t 5000 "Whisper" "Microphone did not become ready. Check the input source." --icon=dialog-error || true
    exit 1
fi

if [ ! -f "$PIDFILE" ]; then
    exit 0
fi
if ! kill -0 "$RECORD_PID" 2>/dev/null; then
    rm -f "$PIDFILE" "$RECORDING"
    set_state error
    echo "[$(date -Iseconds)] ERROR: Recording exited before it became ready (source: ${SOURCE:-unknown})" >> "$LOG"
    notify-send -t 5000 "Whisper" "Recording exited before it became ready." --icon=dialog-error || true
    exit 1
fi

READY_END=$(date +%s%N)
READY_MS=$(( (READY_END - READY_START) / 1000000 ))
READY_SEC=$(printf '%d.%03d' "$((READY_MS / 1000))" "$((READY_MS % 1000))")
echo "[$(date -Iseconds)] Mic ready after ${READY_SEC}s (source: ${SOURCE:-unknown})" >> "$LOG"
set_state recording
