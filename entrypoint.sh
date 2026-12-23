#!/bin/sh
set -eu

# Runtime state directory. It may be a tmpfs, the container's own layer, or a
# named volume shared with a read-only monitor, so it can outlive a run: every
# marker that describes "this run" is cleared below, before anything is judged.
# Paths are overridable so tests/stall-watchdog.sh can run the supervisor
# against a fake `ob` in a temp dir; production uses the defaults.
OBSIDI_RUN="${OBSIDI_RUN:-/run/obsidi}"
OBSIDI_VAULT="${OBSIDI_VAULT:-/vault}"
OBSIDI_CONFIG="${OBSIDI_CONFIG:-/config}"
# Root-owned and not writable by uid 99. Only root writes here, except the
# sync pipe (uid 99's `ob` writes into it): a directory uid 99 could write
# would let it plant a symlink that root's touch, > and chown below follow.
mkdir -p "$OBSIDI_RUN"
chown 0:0 "$OBSIDI_RUN"
chmod 0755 "$OBSIDI_RUN"

# $SYNCED is touched only when `ob` prints the exact line `Fully synced`, so its
# age answers "when did this server last finish a sync with the remote". A
# stamp left by an earlier run must not vouch for this one, and a stale
# `unconfigured` marker must not outlive the configuration being fixed (the
# preflight below re-creates it while the vault is still unconfigured).
SYNCED="$OBSIDI_RUN/synced"
# Every file this script creates, removed first: rm on a symlink removes the
# link, so anything an earlier image left (when uid 99 owned the directory)
# cannot redirect a write. -r, so a directory left at one of these names is
# removed too instead of failing the start under `set -e`.
rm -rf "$SYNCED" "$OBSIDI_RUN/unconfigured" "$OBSIDI_RUN/heartbeat" \
    "$OBSIDI_RUN/heartbeat.json" "$OBSIDI_RUN/stalled" "$OBSIDI_RUN/sync.pipe" \
    "$OBSIDI_RUN/connecting"

log() {
    # Structured JSON log to stdout so Docker log drivers capture it cleanly
    level="$1"; shift
    printf '{"level":"%s","ts":"%s","msg":"%s"}\n' \
        "$level" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

log info "Starting obsidi-headless sync container"
log info "obsidian-headless version: $(su-exec 99:100 ob --version 2>/dev/null || echo 'unknown')"

# ---------------------------------------------------------------------------
# Preflight: fix volume permissions (entrypoint runs as root)
#
# Only entries not already owned by 99:100 are changed. chown(2) updates an
# inode's ctime even when the owner is unchanged, so a blanket `chown -R` at
# every start marks every note in the vault "changed" to anything that judges
# backup freshness by ctime (Obsidian Sync keeps a note's original mtime, so
# ctime is the only reliable change signal).
# ---------------------------------------------------------------------------
find "$OBSIDI_VAULT" "$OBSIDI_CONFIG" \( ! -user 99 -o ! -group 100 \) \
    -exec chown -h 99:100 {} +

# ---------------------------------------------------------------------------
# Preflight: verify /vault is configured for Obsidian Sync
# ---------------------------------------------------------------------------
# ob sync-status exits 0 when configured, 3 when unconfigured.
# Run as the unprivileged user so it reads from the right $HOME (/config).
if ! SYNC_STATUS=$(su-exec 99:100 ob sync-status --path "$OBSIDI_VAULT" 2>/dev/null); then
    log fatal "No sync configuration found for $OBSIDI_VAULT. Run 'ob sync-setup --path /vault' inside the container (see README First-Run Setup)."
    touch "$OBSIDI_RUN/unconfigured"
    # Rate-limit the crashloop so logs stay readable; exit 78 = EX_CONFIG
    sleep 30
    exit 78
fi

log info "Sync configuration verified for $OBSIDI_VAULT"

# ---------------------------------------------------------------------------
# Preflight: refuse a widened sync filter in bidirectional mode
#
# `ob` tracks the remote files its --file-types / --configs filter excludes.
# Once the filter allows them, `ob` can read "known remote, absent locally" as a
# local deletion and delete them from the remote vault, and so from every
# device. mirror-remote downloads such files instead. pull-only pushes nothing,
# but may leave them missing, so it does not make a later bidirectional start
# safe.
#
# The record holds the filter entries known to be safe, one per line. It lives
# in ob's own state directory for this vault, so `ob sync-unlink`, which drops
# the remote-file state, drops the record too. uid 99 owns that directory, so
# uid 99 does the reading and writing: root would follow a planted symlink.
# ---------------------------------------------------------------------------
status_field() { printf '%s\n' "$SYNC_STATUS" | sed -n "s/^ *$1: //p"; }
refuse_filters() {
    log fatal "$1"
    # Rate-limited like the unconfigured case; exit 78 = EX_CONFIG
    sleep 30
    exit 78
}
save_filters() {
    # shellcheck disable=SC2016  # expanded by the inner shell
    su-exec 99:100 sh -c 'mkdir -p "$1" && printf "%s\n" "$2" > "$1/obsidi-filters.tmp" \
        && mv -f "$1/obsidi-filters.tmp" "$1/obsidi-filters"' sh "$STATE_DIR" "$1" \
        || log warn "Could not record the sync filters in $STATE_DIR"
}

SYNC_MODE=$(status_field 'Sync mode')
FILE_TYPES=$(status_field 'File types')
CONFIGS=$(status_field 'Configs')
VAULT_ID=$(status_field Vault | sed -n 's/^.*(\([A-Za-z0-9_-]*\))$/\1/p')
# Set only while a mirror-remote run has yet to download a widened filter's files.
FILTERS_AFTER_SYNC=""

if [ -n "$FILE_TYPES" ] && [ -n "$CONFIGS" ] && [ -n "$VAULT_ID" ]; then
    STATE_DIR="${XDG_CONFIG_HOME:-$OBSIDI_CONFIG/.config}/obsidian-headless/sync/$VAULT_ID"
    case "$CONFIGS" in none*) CONFIGS="" ;; esac
    FILTERS=$({
        printf '%s\n' "$FILE_TYPES" | tr -d ' ' | tr ',' '\n' | sed 's/^/file-type /'
        [ -z "$CONFIGS" ] || printf '%s\n' "$CONFIGS" | tr -d ' ' | tr ',' '\n' | sed 's/^/config /'
    })
    if RECORDED=$(su-exec 99:100 cat "$STATE_DIR/obsidi-filters" 2>/dev/null); then
        NL='
'
        ADDED=""; KEPT=""
        while IFS= read -r entry; do
            case "$NL$RECORDED$NL" in
                *"$NL$entry$NL"*) KEPT="${KEPT:+$KEPT$NL}$entry" ;;
                *) ADDED="${ADDED:+$ADDED, }$entry" ;;
            esac
        done <<EOF
$FILTERS
EOF
        if [ -z "$ADDED" ]; then
            save_filters "$FILTERS"
        else
            case "$SYNC_MODE" in
                mirror-remote)
                    log info "Sync filter widened ($ADDED); mirror-remote downloads those files, and the new filter is recorded at the first Fully synced"
                    save_filters "$KEPT"
                    FILTERS_AFTER_SYNC="$FILTERS" ;;
                pull-only)
                    log warn "Sync filter widened ($ADDED) in pull-only mode, which may not download files ob already tracks; a bidirectional start stays refused until a mirror-remote run completes (see README Changing Sync Filters)"
                    save_filters "$KEPT" ;;
                *)
                    if [ "${ALLOW_FILTER_CHANGE:-}" = 1 ]; then
                        log warn "Sync filter widened ($ADDED); starting because ALLOW_FILTER_CHANGE=1"
                        save_filters "$FILTERS"
                    else
                        refuse_filters "Sync filter widened ($ADDED) in $SYNC_MODE mode. Starting could delete those files from the remote vault and every device. Undo the change with 'ob sync-config' and start again, then follow README Changing Sync Filters. ALLOW_FILTER_CHANGE=1 starts anyway."
                    fi ;;
            esac
        fi
    else
        log info "No recorded sync filter for this vault; recording the current one"
        save_filters "$FILTERS"
    fi
elif [ "${ALLOW_FILTER_CHANGE:-}" = 1 ]; then
    log warn "Could not read the sync filters from 'ob sync-status'; starting because ALLOW_FILTER_CHANGE=1"
else
    refuse_filters "Could not read the sync filters from 'ob sync-status', so a widened filter would go unnoticed and could delete remote files. ALLOW_FILTER_CHANGE=1 starts anyway."
fi

# ---------------------------------------------------------------------------
# Heartbeat supervisor
#
# Wraps `ob sync --continuous` to write a liveness file that the HEALTHCHECK
# can timestamp-check independent of vault file activity.
#
# Strategy:
#   1. Run ob sync --continuous, capturing stdout to a pipe.
#   2. A background reader tees output to the terminal AND updates
#      /run/obsidi/heartbeat on every output line. Nothing else touches it.
#   3. A background 60s poller calls ob sync-status and writes JSON to
#      /run/obsidi/heartbeat.json. It does NOT touch the heartbeat file: a
#      poller that did would mask a hung sync (ob sync-status prints only
#      static config, never connection state).
#   4. A stall watchdog checks the heartbeat age every 60s. Past
#      OBSIDI_STALL_SECONDS (default 900) it kills the sync process, the
#      script exits non-zero, and the restart policy brings the container back.
#      It holds fire during OBSIDI_STARTUP_GRACE, except while the last line is
#      `Connecting...`: a quiet first sync has already connected.
#
# A healthy ob sync --continuous prints a line at least every 30s, so silence
# means a stall. The HEALTHCHECK (300s) reports unhealthy in the window before
# the watchdog fires.
# ---------------------------------------------------------------------------

HEARTBEAT="$OBSIDI_RUN/heartbeat"
HEARTBEAT_JSON="$OBSIDI_RUN/heartbeat.json"
STALLED="$OBSIDI_RUN/stalled"
CONNECTING="$OBSIDI_RUN/connecting"

# Positive-integer env knob with a logged fallback.
positive_int() {
    name="$1"; value="$2"; default="$3"
    case "$value" in
        ''|*[!0-9]*|0*)
            log warn "$name='$value' is not a positive integer; using $default" >&2
            echo "$default" ;;
        *) echo "$value" ;;
    esac
}
STALL_SECONDS=$(positive_int OBSIDI_STALL_SECONDS "${OBSIDI_STALL_SECONDS:-900}" 900)
WATCHDOG_INTERVAL=$(positive_int OBSIDI_WATCHDOG_INTERVAL "${OBSIDI_WATCHDOG_INTERVAL:-60}" 60)
POLL_INTERVAL=$(positive_int OBSIDI_POLL_INTERVAL "${OBSIDI_POLL_INTERVAL:-60}" 60)
STARTUP_GRACE=$(positive_int OBSIDI_STARTUP_GRACE "${OBSIDI_STARTUP_GRACE:-1800}" 1800)
KILL_GRACE=$(positive_int OBSIDI_KILL_GRACE "${OBSIDI_KILL_GRACE:-30}" 30)
START_TS=$(date +%s)

# Write an initial heartbeat so the healthcheck start-period doesn't see a
# missing file and immediately fail.
touch "$HEARTBEAT"

write_heartbeat_json() {
    status_out=$(su-exec 99:100 ob sync-status --path "$OBSIDI_VAULT" 2>&1 || true)
    # Extract "Vault:" line for a display name; fall back to path if absent
    remote_vault=$(printf '%s' "$status_out" | grep -m1 'Vault:' | sed 's/.*Vault: //' | tr -d '[:space:]' || echo 'unknown')
    printf '{"ts":"%s","state":"syncing","remote_vault":"%s"}\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$remote_vault" \
        > "$HEARTBEAT_JSON"
}

write_heartbeat_json

# Poller: runs ob sync-status every 60s to confirm the remote is reachable.
# Runs as root so it can write to /run/obsidi; su-exec is used for the ob call.
heartbeat_poller() {
    while true; do
        sleep "$POLL_INTERVAL"
        write_heartbeat_json
    done
}

heartbeat_poller &
POLLER_PID=$!

# Run ob sync --continuous as the unprivileged user via su-exec + tini.
# stdout is piped through a reader that updates the heartbeat file on any line.
# We use a named pipe so exec semantics are preserved for signal handling.
SYNC_PIPE="$OBSIDI_RUN/sync.pipe"
# A restart (docker start) can reuse a run dir that is not tmpfs: clear the
# previous run's pipe and stall marker so mkfifo cannot fail and the stale
# marker cannot taint this run.
rm -f "$SYNC_PIPE" "$STALLED"
# 0600 and owned by uid 99: its `ob` writes, root's reader reads, and a monitor
# sharing the run dir read-only cannot open it and steal lines.
mkfifo -m 0600 "$SYNC_PIPE"
chown 99:100 "$SYNC_PIPE"

# Reader: stamp heartbeat on every output line from ob sync, and $SYNCED only
# on the exact `Fully synced` line (a trailing CR tolerated). The heartbeat
# alone cannot tell syncing from a `Connecting...` / `Disconnected` loop, which
# prints just as often. An exact match, not a substring, so a file named
# `Fully synced.md` in an upload line cannot stamp it.
# $CONNECTING exists while the last line is `Connecting...`. `ob` always prints
# another line when that connect succeeds or fails, so silence there is a hang.
# The heartbeat is stamped before the marker changes; the watchdog reads them in
# the opposite order, so it never pairs a new marker with an old heartbeat.
# `stdbuf -oL` is not available on Alpine/busybox; we rely on the fact that
# ob sync --continuous writes line-buffered output to a tty-ish pipe.
CR=$(printf '\r')
(
    while IFS= read -r line; do
        printf '%s\n' "$line"
        touch "$HEARTBEAT"
        case "${line%"$CR"}" in
            'Fully synced')
                touch "$SYNCED"
                if [ -n "$FILTERS_AFTER_SYNC" ]; then
                    save_filters "$FILTERS_AFTER_SYNC"
                    FILTERS_AFTER_SYNC=""
                fi ;;
        esac
        case "${line%"$CR"}" in
            'Connecting...') touch "$CONNECTING" ;;
            *) if [ -f "$CONNECTING" ]; then rm -f "$CONNECTING"; fi ;;
        esac
    done < "$SYNC_PIPE"
) &
READER_PID=$!

# Run ob sync --continuous, redirecting stdout into the named pipe.
# We do NOT exec here so the shell stays alive to run the cleanup trap.
# tini is launched as a child; Docker sends SIGTERM to PID 1 (this shell),
# which the trap converts into a clean shutdown of all children.
# shellcheck disable=SC2016  # $1 must expand in the inner shell, not here
su-exec 99:100 tini -- sh -c 'exec ob sync --continuous --path "$1" > '"$SYNC_PIPE"' 2>&1' sh "$OBSIDI_VAULT" &
SYNC_PID=$!

# Stall watchdog: stop the sync process when the reader has not stamped the
# heartbeat for STALL_SECONDS. Before STARTUP_GRACE seconds after start it acts
# only on a hung connect ($CONNECTING), because a first full sync can be quiet.
# It sends SIGTERM, then SIGKILL after KILL_GRACE seconds if the process is still
# alive.
file_mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}
stall_watchdog() {
    while true; do
        sleep "$WATCHDOG_INTERVAL"
        # Read the marker before the heartbeat (see the reader above).
        if [ -f "$CONNECTING" ]; then connecting=1; else connecting=0; fi
        age=$(( $(date +%s) - $(file_mtime "$HEARTBEAT") ))
        up=$(( $(date +%s) - START_TS ))
        if [ "$age" -gt "$STALL_SECONDS" ] \
            && { [ "$up" -gt "$STARTUP_GRACE" ] || [ "$connecting" -eq 1 ]; }; then
            log fatal "obsidi: no output from ob sync for ${age}s (limit ${STALL_SECONDS}s); exiting so the container restarts"
            touch "$STALLED"
            kill "$SYNC_PID" 2>/dev/null || true
            waited=0
            while kill -0 "$SYNC_PID" 2>/dev/null && [ "$waited" -lt "$KILL_GRACE" ]; do
                sleep 1
                waited=$((waited + 1))
            done
            if kill -0 "$SYNC_PID" 2>/dev/null; then
                log fatal "obsidi: ob sync ignored SIGTERM for ${KILL_GRACE}s; sending SIGKILL"
                kill -KILL "$SYNC_PID" 2>/dev/null || true
            fi
            return 0
        fi
    done
}
stall_watchdog &
WATCHDOG_PID=$!

# Trap signals so we clean up background jobs when Docker sends SIGTERM/SIGINT.
cleanup() {
    kill "$SYNC_PID" 2>/dev/null || true
    kill "$POLLER_PID" 2>/dev/null || true
    kill "$WATCHDOG_PID" 2>/dev/null || true
    kill "$READER_PID" 2>/dev/null || true
    rm -f "$SYNC_PIPE"
}
trap cleanup INT TERM

# Wait for the sync process; propagate its exit code.
# `|| EXIT_CODE=$?` keeps `set -e` from aborting on a non-zero (killed) sync,
# so the stall check and cleanup below always run.
EXIT_CODE=0
wait "$SYNC_PID" || EXIT_CODE=$?
cleanup
# A watchdog kill must exit non-zero whatever the killed process reported.
if [ -f "$STALLED" ] && [ "$EXIT_CODE" -eq 0 ]; then
    EXIT_CODE=1
fi
exit "$EXIT_CODE"
