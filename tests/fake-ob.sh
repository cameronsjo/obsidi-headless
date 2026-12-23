#!/bin/sh
# Fake `ob` for tests. FAKE_OB_MODE: chatty (line/sec), hang (one line, then
# silence: a connect that never finishes), quiet (connects, then silence, as in
# a first full sync), silent (no output at all), hang-term (one line, then
# silence that ignores SIGTERM), synced (`Fully synced` every second),
# synced-crlf (the same with a trailing CR), connecting (a reconnect loop that
# never syncs), lookalike (lines that contain `Fully synced` but are not that
# line). FAKE_OB_UNCONFIGURED=1 makes sync-status exit 3, as ob does for a vault
# with no sync configuration.
# FAKE_OB_SYNC_MODE, FAKE_OB_TYPES and FAKE_OB_CONFIGS set what sync-status shows;
# FAKE_OB_NO_FILTERS=1 leaves the filter lines out.
case "$1" in
    --version) echo fake; exit 0 ;;
    sync-status)
        [ "${FAKE_OB_UNCONFIGURED:-0}" = 1 ] && exit 3
        echo "Sync Configuration:"
        echo "  Vault: fake (v1)"
        echo "  Sync mode: ${FAKE_OB_SYNC_MODE:-bidirectional}"
        [ "${FAKE_OB_NO_FILTERS:-0}" = 1 ] && exit 0
        echo "  File types: ${FAKE_OB_TYPES:-image, audio, pdf, video}"
        echo "  Configs: ${FAKE_OB_CONFIGS:-none (config syncing disabled)}"
        exit 0 ;;
esac
[ "$FAKE_OB_MODE" = silent ] && exec sleep 300
echo "Connecting..."
case "$FAKE_OB_MODE" in
    chatty) while :; do sleep 1; echo "tick"; done ;;
    hang) exec sleep 300 ;;
    quiet) echo "Connection successful. Detecting changes..."; exec sleep 300 ;;
    hang-term) trap '' TERM; while :; do sleep 1; done ;;
    synced) while :; do sleep 1; echo "Fully synced"; done ;;
    synced-crlf) while :; do sleep 1; printf 'Fully synced\r\n'; done ;;
    connecting) while :; do sleep 1; echo "Disconnected"; echo "Connecting..."; done ;;
    lookalike)
        while :; do
            sleep 1
            echo "Upload failed Fully synced.md"
            echo "Fully synced."
            echo " Fully synced"
        done ;;
esac
