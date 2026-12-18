#!/bin/bash

# $1 - the path to the correctness archive file, ex. correctness-7.3.49-2.ow.tar.gz
# $2 - number of tests
#
# Optional environment variables:
#   AGENT_COUNT         - number of joshua-agent containers that must stay alive (default: 4)
#   AGENT_NAME_PREFIX   - name prefix of the joshua-agent containers (default: joshua-agent)
#   ENSEMBLE_TIMEOUT    - hard wall clock limit for the whole ensemble, seconds (default: 7200)
#   NO_PROGRESS_TIMEOUT - abort when there was no new test result for that long, seconds (default: 2700)
#   PREFLIGHT_TIMEOUT   - how long an agent may take to answer a trivial database query, seconds (default: 60)
#   DIAG_LOG_LINES      - how many lines of every agent log to print on failure (default: 200)
#   DIR_PATH            - joshua top level directory inside the database (default: joshua)
#
# The script fails fast and prints diagnostics (agent logs, joshua in-progress
# list) when the run cannot make progress. Without that a broken run simply
# hangs: "joshua tail" only exits after the ensemble is stopped, and the ensemble
# is stopped by a test result. Such a run used to be killed by the 6 hour GitHub
# job limit with the useless "The operation was canceled." message.

set -uo pipefail
# GitHub Actions runs this script with -e, error handling is done explicitly below.
set +e

TARBALL="${1:?usage: $0 <correctness-tarball> <number-of-tests>}"
MAX_RUNS="${2:?usage: $0 <correctness-tarball> <number-of-tests>}"

AGENT_COUNT="${AGENT_COUNT:-4}"
AGENT_NAME_PREFIX="${AGENT_NAME_PREFIX:-joshua-agent}"
ENSEMBLE_TIMEOUT="${ENSEMBLE_TIMEOUT:-7200}"
NO_PROGRESS_TIMEOUT="${NO_PROGRESS_TIMEOUT:-2700}"
PREFLIGHT_TIMEOUT="${PREFLIGHT_TIMEOUT:-60}"
DIAG_LOG_LINES="${DIAG_LOG_LINES:-200}"

JOSHUA=(python3 -m joshua.joshua)
if [ -n "${DIR_PATH:-}" ]; then
    JOSHUA+=("--dir-path=${DIR_PATH}")
fi

ENSEMBLE_ID=""
TAIL_PID=""
PROGRESS_FILE="$(mktemp)"

log() {
    echo "[test-joshua $(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*"
}

count_results() {
    if [ -s "$PROGRESS_FILE" ]; then
        wc -l < "$PROGRESS_FILE" | tr -d ' '
    else
        echo 0
    fi
}

# Names of the running joshua-agent containers. Other containers may run on the
# same host (for example an interactive shell in the agent image), they must not
# be counted as agents, so the containers are matched by name prefix.
agent_containers() {
    timeout 60 podman ps --format '{{.Names}}' 2>/dev/null | grep -E "^${AGENT_NAME_PREFIX}" || true
}

running_agents() {
    agent_containers | wc -l | tr -d ' '
}

dump_diagnostics() {
    local reason="$1" container
    echo "::group::joshua diagnostics: $reason"
    echo "----- fdb.cluster -----"
    cat /etc/foundationdb/fdb.cluster 2>&1 || true
    echo "----- podman ps -a -----"
    timeout 60 podman ps -a 2>&1 || true
    for container in $(agent_containers); do
        echo "----- podman logs --tail $DIAG_LOG_LINES $container -----"
        timeout 60 podman logs --tail "$DIAG_LOG_LINES" "$container" 2>&1 || true
    done
    echo "----- joshua list --stopped --show-in-progress -----"
    timeout 120 "${JOSHUA[@]}" list --stopped --show-in-progress 2>&1 | tail -n 20 || true
    if [ -n "$ENSEMBLE_ID" ]; then
        echo "----- ensemble $ENSEMBLE_ID -----"
        timeout 120 python3 - "$ENSEMBLE_ID" "${DIR_PATH:-joshua}" <<'PY' 2>&1 || true
import sys

from joshua import joshua_model

ensemble_id = sys.argv[1]
joshua_model.open(dir_path=(sys.argv[2],))
print("properties:", joshua_model.get_ensemble_properties(ensemble_id))
try:
    in_progress = joshua_model.show_in_progress(ensemble_id)
except Exception as exc:  # diagnostics only
    print("show_in_progress failed:", exc)
else:
    for seed, info in in_progress:
        print("in progress:", seed, info)
    print("in progress count:", len(in_progress))
PY
    fi
    echo "::endgroup::"
}

stop_ensemble() {
    if [ -n "$ENSEMBLE_ID" ]; then
        log "stopping ensemble $ENSEMBLE_ID"
        timeout 120 "${JOSHUA[@]}" stop --id "$ENSEMBLE_ID" || true
    else
        log "stopping all active ensembles of the current user"
        timeout 120 "${JOSHUA[@]}" stop || true
    fi
}

cleanup() {
    if [ -n "$TAIL_PID" ] && kill -0 "$TAIL_PID" 2>/dev/null; then
        kill "$TAIL_PID" 2>/dev/null || true
    fi
    rm -f "$PROGRESS_FILE"
}

fail() {
    echo "::error::joshua run failed: $1" >&2
    if [ -n "$TAIL_PID" ] && kill -0 "$TAIL_PID" 2>/dev/null; then
        kill "$TAIL_PID" 2>/dev/null || true
    fi
    dump_diagnostics "$1"
    stop_ensemble
    exit 1
}

# The agents run in containers, so only a check from inside a container proves
# that they can reach the joshua database. An agent that cannot connect stays
# alive forever without claiming any work (its fdb transactions just keep
# retrying), which is exactly the silent hang this script has to detect.
preflight_agents() {
    local running container ok=0
    running="$(running_agents)"
    if [ "$running" -lt "$AGENT_COUNT" ]; then
        fail "$running of $AGENT_COUNT joshua-agent containers are running (an agent exited or crashed)"
    fi
    for container in $(agent_containers); do
        if timeout "$PREFLIGHT_TIMEOUT" podman exec "$container" python3 -c \
            "from joshua import joshua_model as m; m.open(); print('joshua db ok', len(m.list_active_ensembles()))" >/dev/null 2>&1; then
            ok=$((ok + 1))
        else
            fail "joshua-agent container '$container' cannot reach the joshua database, see its log below"
        fi
    done
    log "preflight: $ok of $AGENT_COUNT agents can reach the joshua database"
}

trap cleanup EXIT

preflight_agents

START_LOG="$(mktemp)"
log "starting ensemble: tarball=$TARBALL max-runs=$MAX_RUNS"
if ! "${JOSHUA[@]}" start --tarball "$TARBALL" --max-runs "$MAX_RUNS" 2>&1 | tee "$START_LOG"; then
    rm -f "$START_LOG"
    fail "joshua start failed"
fi
ENSEMBLE_ID="$(awk '$1 ~ /^[0-9]+-[0-9]+-/ {print $1}' "$START_LOG" | tail -n 1)"
rm -f "$START_LOG"
if [ -z "$ENSEMBLE_ID" ]; then
    fail "unable to determine the ensemble id from the joshua start output"
fi
log "ensemble id: $ENSEMBLE_ID"

log "tailing ensemble $ENSEMBLE_ID"
timeout --kill-after=60 "$((ENSEMBLE_TIMEOUT + 300))" "${JOSHUA[@]}" tail "$ENSEMBLE_ID" 2>&1 \
    | JOSHUA_PROGRESS_FILE="$PROGRESS_FILE" python3 -u -c '
import os
import re
import sys
import time
from datetime import datetime

sys.stdout = open(sys.stdout.fileno(), "w", buffering=1)
progress_file = os.environ.get("JOSHUA_PROGRESS_FILE")
failed = False
count = 0
for line in sys.stdin:
    match = re.search(r"TestFile=\"([^\"]+)\".*?Ok=\"(\d+)\"", line)
    if not match:
        sys.stdout.write(line)
        continue
    count += 1
    timestamp = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    print(f"[#{count} {timestamp}] TestFile=\"{match.group(1)}\" Ok=\"{match.group(2)}\"")
    if match.group(2) == "0":
        failed = True
        print(f"----- TEST LOG (failure): {match.group(1)} -----")
        print(line, end="")
        print("----- END TEST LOG -----")
    if progress_file:
        with open(progress_file, "a") as progress:
            progress.write(f"{time.time()}\t{match.group(1)}\t{match.group(2)}\n")
sys.exit(1 if failed else 0)
' &
TAIL_PID=$!

START_TIME=$(date +%s)
LAST_PROGRESS_TIME=$START_TIME
LAST_COUNT=0

while kill -0 "$TAIL_PID" 2>/dev/null; do
    sleep 15
    if ! kill -0 "$TAIL_PID" 2>/dev/null; then
        break
    fi
    NOW=$(date +%s)
    COUNT=$(count_results)
    if [ "$COUNT" -gt "$LAST_COUNT" ]; then
        LAST_COUNT="$COUNT"
        LAST_PROGRESS_TIME="$NOW"
        log "results: $COUNT"
    fi
    RUNNING=$(running_agents)
    if [ "$RUNNING" -lt "$AGENT_COUNT" ]; then
        fail "$RUNNING of $AGENT_COUNT joshua-agent containers are running (an agent exited or crashed)"
    fi
    if [ $((NOW - LAST_PROGRESS_TIME)) -ge "$NO_PROGRESS_TIMEOUT" ]; then
        fail "no new test result for $((NOW - LAST_PROGRESS_TIME)) seconds, results so far: $COUNT"
    fi
    if [ $((NOW - START_TIME)) -ge "$ENSEMBLE_TIMEOUT" ]; then
        fail "ensemble did not complete within $ENSEMBLE_TIMEOUT seconds, results so far: $COUNT"
    fi
done

wait "$TAIL_PID"
TAIL_STATUS=$?
TOTAL=$(count_results)
log "joshua tail exited with status $TAIL_STATUS, results: $TOTAL"
if [ "$TAIL_STATUS" -ne 0 ]; then
    fail "one or more tests failed"
fi
exit 0
