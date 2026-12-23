#!/bin/sh
# Runs entrypoint.sh's supervisor against a fake `ob` (plus pass-through fakes
# for su-exec, tini, chown) in a temp dir. No root, Docker, or network needed.
#   sh tests/stall-watchdog.sh
set -u
# The entrypoint records sync filters under it: keep the developer's own out of this.
unset XDG_CONFIG_HOME

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
FAILS=0
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin" "$TMP/vault" "$TMP/config"
cat > "$TMP/bin/su-exec" <<'F'
#!/bin/sh
shift
exec "$@"
F
cat > "$TMP/bin/tini" <<'F'
#!/bin/sh
shift
exec "$@"
F
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/chown"
cp "$ROOT/tests/fake-ob.sh" "$TMP/bin/ob"
chmod +x "$TMP/bin/"*

fail() { echo "FAIL: $*"; FAILS=$((FAILS + 1)); }
pass() { echo "PASS: $*"; }

# start_case <name> <mode> <stall-seconds> [run-dir-name]; sets PID, LOG, RUN
start_case() {
    RUN="$TMP/${4:-$1}.run"; LOG="$TMP/$1.log"
    FAKE_OB_MODE="$2" OBSIDI_RUN="$RUN" OBSIDI_VAULT="$TMP/vault" \
        OBSIDI_CONFIG="$TMP/config" OBSIDI_STALL_SECONDS="$3" \
        OBSIDI_WATCHDOG_INTERVAL=1 OBSIDI_POLL_INTERVAL=1 OBSIDI_STARTUP_GRACE=1 OBSIDI_KILL_GRACE=2 PATH="$TMP/bin:$PATH" \
        sh "$ROOT/entrypoint.sh" > "$LOG" 2>&1 &
    PID=$!
}

# Case (a): output every second keeps the supervisor up past the stall limit.
start_case chatty chatty 4
sleep 10
if kill -0 "$PID" 2>/dev/null; then pass "chatty ob survives past the 4s stall limit"
else fail "chatty ob was killed"; fi
kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null
if grep -q 'no output from ob sync' "$LOG"; then fail "watchdog fired on chatty ob"; fi

# Case (b): one line then silence exits non-zero within limit + slack.
LIMIT=4
start_case hang hang "$LIMIT"
i=0
while kill -0 "$PID" 2>/dev/null && [ "$i" -lt $((LIMIT + 20)) ]; do sleep 1; i=$((i + 1)); done
if kill -0 "$PID" 2>/dev/null; then
    fail "hung ob not stopped within $((LIMIT + 20))s"
    kill -KILL "$PID" 2>/dev/null
else
    wait "$PID"; rc=$?
    if [ "$rc" -ne 0 ]; then pass "hung ob stopped the script (rc=$rc) after ${i}s"
    else fail "script exited 0 on a stall"; fi
    if grep -q 'no output from ob sync for [0-9]*s (limit 4s); exiting so the container restarts' "$LOG"
    then pass "stall log line present"; else fail "stall log line missing"; fi
fi

# Case (b2): a restart in the same run dir (stale pipe + stall marker, as on a
# non-tmpfs run dir) must come up and stay up.
start_case restart chatty 4 hang
sleep 5
if kill -0 "$PID" 2>/dev/null; then pass "restart in a used run dir comes up"
else fail "restart in a used run dir exited (log: $(tail -c 300 "$LOG"))"; fi
kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null

# Case (b3): an ob that ignores SIGTERM is SIGKILLed after OBSIDI_KILL_GRACE.
start_case termproof hang-term 3
i=0
while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 25 ]; do sleep 1; i=$((i + 1)); done
if kill -0 "$PID" 2>/dev/null; then fail "SIGTERM-proof ob not stopped"; kill -KILL "$PID" 2>/dev/null
else
    wait "$PID"; rc=$?
    if [ "$rc" -ne 0 ] && grep -q 'sending SIGKILL' "$LOG"; then pass "SIGTERM-proof ob escalated to SIGKILL (rc=$rc)"
    else fail "no SIGKILL escalation (rc=$rc)"; fi
fi

# grace_case <name> <mode>: a 1s stall limit inside a 60s startup grace.
grace_case() {
    RUN="$TMP/$1.run"; LOG="$TMP/$1.log"
    FAKE_OB_MODE="$2" OBSIDI_RUN="$RUN" OBSIDI_VAULT="$TMP/vault" OBSIDI_CONFIG="$TMP/config" \
        OBSIDI_STALL_SECONDS=1 OBSIDI_STARTUP_GRACE=60 OBSIDI_WATCHDOG_INTERVAL=1 \
        OBSIDI_POLL_INTERVAL=1 OBSIDI_KILL_GRACE=2 PATH="$TMP/bin:$PATH" \
        sh "$ROOT/entrypoint.sh" > "$LOG" 2>&1 &
    PID=$!
}

# Case (b4): no kill inside the startup grace window when ob is silent after it
# connected, or before it prints anything. The second case also starts with a
# `connecting` marker from an earlier run, which must not count for this one.
mkdir -p "$TMP/grace-silent.run"; touch "$TMP/grace-silent.run/connecting"
for mode in quiet silent; do
    grace_case "grace-$mode" "$mode"
    sleep 5
    if kill -0 "$PID" 2>/dev/null; then pass "watchdog holds fire inside startup grace ($mode)"
    else fail "watchdog fired inside startup grace ($mode)"; fi
    kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null
done

# Case (b5): silence since `Connecting...` is a hung connect, not a quiet first
# sync, so the stall limit applies inside the startup grace.
grace_case grace-connect hang
i=0
while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 15 ]; do sleep 1; i=$((i + 1)); done
if kill -0 "$PID" 2>/dev/null; then
    fail "hung connect held for the whole startup grace"
    kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null
else
    wait "$PID"; rc=$?
    if [ "$rc" -ne 0 ] && grep -q 'no output from ob sync' "$LOG"
    then pass "hung connect stopped inside startup grace (rc=$rc) after ${i}s"
    else fail "hung connect: rc=$rc (log: $(tail -c 300 "$LOG"))"; fi
fi

# Case (c): invalid OBSIDI_STALL_SECONDS falls back to 900 with a log line.
start_case badenv chatty abc
sleep 3
kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null
if grep -q "OBSIDI_STALL_SECONDS='abc' is not a positive integer; using 900" "$LOG"
then pass "invalid stall value falls back to 900"; else fail "no fallback log line"; fi

# The `synced` stamp: present only after the exact `Fully synced` line.
# synced_case <name> <mode> <expect: present|absent> [prestamp]
synced_case() {
    if [ "${4:-}" = prestamp ]; then
        mkdir -p "$TMP/$1.run"; touch "$TMP/$1.run/synced"
    fi
    start_case "$1" "$2" 60
    sleep 4
    if [ -f "$RUN/synced" ]; then got=present; else got=absent; fi
    if [ "$got" = "$3" ]; then pass "synced stamp $3 for $1"
    else fail "synced stamp $got for $1, expected $3"; fi
    kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null
}
synced_case synced synced present
synced_case synced-crlf synced-crlf present
synced_case connecting connecting absent
synced_case lookalike lookalike absent
# A stamp from an earlier run in the same run dir is cleared at start.
synced_case stale-stamp connecting absent prestamp

# An unconfigured vault clears an earlier run's stamp before the preflight
# fails, and a fixed configuration clears an earlier run's `unconfigured`.
RUN="$TMP/unconf.run"; LOG="$TMP/unconf.log"
mkdir -p "$RUN"; touch "$RUN/synced"
FAKE_OB_UNCONFIGURED=1 FAKE_OB_MODE=synced OBSIDI_RUN="$RUN" OBSIDI_VAULT="$TMP/vault" \
    OBSIDI_CONFIG="$TMP/config" PATH="$TMP/bin:$PATH" sh "$ROOT/entrypoint.sh" > "$LOG" 2>&1 &
PID=$!
sleep 2
if [ ! -f "$RUN/synced" ] && [ -f "$RUN/unconfigured" ]; then
    pass "unconfigured vault: old stamp cleared, unconfigured marker set"
else fail "unconfigured vault: synced=$([ -f "$RUN/synced" ] && echo y || echo n) unconfigured=$([ -f "$RUN/unconfigured" ] && echo y || echo n)"; fi
kill -KILL "$PID" 2>/dev/null; wait "$PID" 2>/dev/null
start_case reconf connecting 60 unconf
sleep 3
if [ ! -f "$RUN/unconfigured" ]; then pass "configured restart clears an old unconfigured marker"
else fail "unconfigured marker survived a configured restart"; fi
kill -TERM "$PID" 2>/dev/null; wait "$PID" 2>/dev/null

# A widened --file-types / --configs filter must not start in bidirectional mode:
# ob would delete the newly allowed files from the remote vault.
# filter_case <name> <mode> <types> <configs> <expect: starts|refused> [fake-ob mode]
# FCONF is the /config of one client, kept across its restarts.
filter_case() {
    RUN="$TMP/filter.run"; LOG="$TMP/filter.log"
    FAKE_OB_MODE="${6:-connecting}" FAKE_OB_SYNC_MODE="$2" FAKE_OB_TYPES="$3" FAKE_OB_CONFIGS="$4" \
        OBSIDI_RUN="$RUN" OBSIDI_VAULT="$TMP/vault" OBSIDI_CONFIG="$FCONF" \
        PATH="$TMP/bin:$PATH" sh "$ROOT/entrypoint.sh" > "$LOG" 2>&1 &
    PID=$!
    # Poll for the outcome; a synced run also needs its `Fully synced` handled.
    want='^Connecting|"level":"fatal"'
    [ "${6:-}" = synced ] && want='^Fully synced'
    i=0
    while ! grep -qE "$want" "$LOG" && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
    [ "${6:-}" = synced ] && sleep 1
    if grep -q '^Connecting' "$LOG"; then got=starts
    elif grep -q '"level":"fatal"' "$LOG"; then got=refused
    else got=neither; fi
    if [ "$got" = "$5" ]; then pass "filter: $1 ($5)"
    else fail "filter: $1: $got, expected $5 (log: $(tail -c 400 "$LOG"))"; fi
    if [ "$got" = refused ]; then kill -KILL "$PID" 2>/dev/null; else kill -TERM "$PID" 2>/dev/null; fi
    wait "$PID" 2>/dev/null
}
FCONF="$TMP/filter1"; mkdir "$FCONF"
filter_case "first start" bidirectional "image, pdf" "" starts
filter_case "unchanged, reordered" bidirectional "pdf, image" "" starts
filter_case "added file type" bidirectional "image, pdf, unsupported" "" refused
filter_case "still refused on the next restart" bidirectional "image, pdf, unsupported" "" refused
filter_case "added config" bidirectional "image, pdf" "app" refused
filter_case "pull-only" pull-only "image, pdf, unsupported" "" starts
# The override must not record a filter whose files were never downloaded.
ALLOW_FILTER_CHANGE=1; export ALLOW_FILTER_CHANGE
filter_case "pull-only with the override" pull-only "image, pdf, unsupported" "" starts
unset ALLOW_FILTER_CHANGE
filter_case "bidirectional after pull-only" bidirectional "image, pdf, unsupported" "" refused
filter_case "mirror-remote, never synced" mirror-remote "image, pdf, unsupported" "" starts
filter_case "bidirectional after an unfinished mirror" bidirectional "image, pdf, unsupported" "" refused
filter_case "mirror-remote, synced" mirror-remote "image, pdf, unsupported" "" starts synced
filter_case "bidirectional after a finished mirror" bidirectional "image, pdf, unsupported" "" starts
filter_case "narrowed" bidirectional "image" "" starts
filter_case "widened back" bidirectional "image, pdf" "" refused
ALLOW_FILTER_CHANGE=1; export ALLOW_FILTER_CHANGE
filter_case "override" bidirectional "image, pdf" "" starts
unset ALLOW_FILTER_CHANGE
filter_case "after the override" bidirectional "image, pdf" "" starts
# `ob sync-unlink` removes the state directory, and the record with it.
rm -rf "$FCONF/.config/obsidian-headless/sync/v1"
filter_case "widened after sync-unlink" bidirectional "image, pdf, unsupported" "app" starts
FAKE_OB_NO_FILTERS=1; export FAKE_OB_NO_FILTERS
filter_case "unreadable filters" bidirectional "" "" refused
unset FAKE_OB_NO_FILTERS

[ "$FAILS" -eq 0 ] && echo "ALL PASS" || echo "$FAILS FAILED"
[ "$FAILS" -eq 0 ]
