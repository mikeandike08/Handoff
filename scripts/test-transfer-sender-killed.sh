#!/usr/bin/env bash
# Behavior test: what the RECEIVER does when the SENDER dies mid-transfer.
#
# Sends one large file from instance A to instance B. Once B is actually
# receiving bytes, it kills A, then watches B's /status and checks:
#   - B stops making progress after the kill
#   - B eventually ends FAILED with a readable error (within --wait seconds)
#   - no file from this run is left in B's download dir after it fails
#     (neither under the real name nor as a partial/temporary file)
#
# Start the two instances first (from handoff/):
#   HANDOFF_PORT=8091 HANDOFF_CONFIG_DIR=/tmp/handoff-a HANDOFF_DOWNLOAD_DIR=/tmp/handoff-a-dl ./mvnw spring-boot:run
#   HANDOFF_PORT=8092 HANDOFF_CONFIG_DIR=/tmp/handoff-b HANDOFF_DOWNLOAD_DIR=/tmp/handoff-b-dl ./mvnw spring-boot:run
#
# Usage:
#   scripts/test-transfer-sender-killed.sh [options]
#     --sender PORT          default 8091
#     --receiver PORT        default 8092
#     --receiver-dl DIR      receiver's HANDOFF_DOWNLOAD_DIR (default /tmp/handoff-b-dl)
#     --size SIZE            test file size for mkfile, e.g. 3g, 500m (default 3g)
#     --kill-after SECS      seconds after B starts receiving bytes to kill A (default 2)
#     --wait SECS            how long to wait for B to give up after the kill (default 120)
#     --interval SECONDS     poll interval (default 1)
#
# The sender is dead afterwards: restart it before the next run.
# Exit code: 0 if every check passed, 1 otherwise.

set -uo pipefail

SENDER_PORT=8091
RECEIVER_PORT=8092
RECEIVER_DL=/tmp/handoff-b-dl
SIZE=3g
KILL_AFTER=2
WAIT=120
INTERVAL=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sender) SENDER_PORT=$2; shift 2 ;;
    --receiver) RECEIVER_PORT=$2; shift 2 ;;
    --receiver-dl) RECEIVER_DL=$2; shift 2 ;;
    --size) SIZE=$2; shift 2 ;;
    --kill-after) KILL_AFTER=$2; shift 2 ;;
    --wait) WAIT=$2; shift 2 ;;
    --interval) INTERVAL=$2; shift 2 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

A="localhost:$SENDER_PORT"
B="localhost:$RECEIVER_PORT"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/handoff-senderkill.XXXXXX")
FILE_NAME="senderkill-test-$(date +%s).bin"
FILE="$WORK/$FILE_NAME"
STEM="${FILE_NAME%.bin}"
FAILURES=0

cleanup() { [[ -n "${SEND_PID:-}" ]] && kill "$SEND_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$1"; }
die()  { echo "ERROR: $1"; exit 1; }

# json FIELD < body  -> prints the field ("" if missing/null)
json() { python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
v=d.get(sys.argv[1]) if isinstance(d,dict) else None
print("" if v is None else v)' "$1"; }

status() { curl -s -m 2 "$1/api/transfer/$TID/status"; }
now() { python3 -c 'import time;print(time.time())'; }
since() { python3 -c "print(f'{$(now)-$1:.1f}')"; }
# files from this run currently in the receiver's download dir
leftovers() { ls -a "$RECEIVER_DL" 2>/dev/null | grep -F "$STEM"; }

# ---- preflight ---------------------------------------------------------------
curl -s -m 2 -o /dev/null "$A/api/identity" || die "sender not reachable at $A"
curl -s -m 2 -o /dev/null "$B/api/identity" || die "receiver not reachable at $B"
BID=$(curl -s "$B/api/identity" | json id)
[[ -n "$BID" ]] || die "couldn't read receiver id from $B/api/identity"
SENDER_PID=$(lsof -tiTCP:"$SENDER_PORT" -sTCP:LISTEN)
[[ -n "$SENDER_PID" ]] || die "couldn't find the process listening on $SENDER_PORT"

echo "Waiting for $A to discover receiver $BID..."
for _ in $(seq 1 20); do
  curl -s "$A/api/devices" | grep -q "\"$BID\"" && break
  sleep 1
done
curl -s "$A/api/devices" | grep -q "\"$BID\"" || die "sender never saw receiver in /api/devices"

mkfile -n "$SIZE" "$FILE" || die "mkfile failed"
FILE_SIZE=$(stat -f%z "$FILE")
echo "Test file: $FILE_NAME ($FILE_SIZE bytes)"

# ---- offer + accept ------------------------------------------------------------
TID=$(curl -s -X POST "$A/api/transfer/start" -H 'Content-Type: application/json' \
  -d "{\"deviceId\":\"$BID\",\"fileName\":\"$FILE_NAME\",\"fileSize\":$FILE_SIZE}" | json transferId)
[[ -n "$TID" ]] || die "/start didn't return a transferId"
echo "Transfer: $TID"

for _ in $(seq 1 20); do
  curl -s "$B/api/transfer/incoming" | grep -q "$TID" && break
  sleep 0.5
done
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/api/transfer/$TID/respond" \
  -H 'Content-Type: application/json' -d '{"accepted":true}')
[[ "$code" == 200 ]] || die "/respond returned $code"
for _ in $(seq 1 40); do
  [[ "$(status "$A" | json state)" == ACCEPTED ]] && break
  sleep 0.25
done
[[ "$(status "$A" | json state)" == ACCEPTED ]] || die "sender never reached ACCEPTED"

# ---- send, wait for B to start receiving, then kill A --------------------------
curl -s -o /dev/null -X POST "$A/api/transfer/$TID/send" -F "file=@$FILE" &
SEND_PID=$!

echo "Waiting for B to start receiving bytes..."
RECV_START=""
for _ in $(seq 1 240); do
  sb=$(status "$B")
  by=$(echo "$sb" | json bytesTransferred)
  if [[ -n "$by" && "$by" -gt 0 ]]; then RECV_START=$(now); break; fi
  sleep 0.25
done
[[ -n "$RECV_START" ]] || die "B never started receiving bytes (state: $(echo "$sb" | json state))"

sleep "$KILL_AFTER"
before=$(status "$B")
echo "Killing sender (pid $SENDER_PID) with B at $(echo "$before" | json bytesTransferred) of $FILE_SIZE bytes"
kill -9 "$SENDER_PID" 2>/dev/null || die "couldn't kill sender pid $SENDER_PID"
KILLED=$(now)
wait "$SEND_PID" 2>/dev/null; SEND_PID=""

# ---- watch B -------------------------------------------------------------------
printf '\n%-8s  %-12s %14s  %s\n' after-kill B-state B-bytes B-updatedAt
last_line=""; last_print=0; max_bytes=0; stall_bytes=""
FINAL_B=""
while true; do
  sb=$(status "$B")
  st=$(echo "$sb" | json state); by=$(echo "$sb" | json bytesTransferred); er=$(echo "$sb" | json error)
  up=$(echo "$sb" | json updatedAt)
  t=$(since "$KILLED")
  line="$st $by $up"
  # print on change, plus a heartbeat every 15s so you know it's still watching
  if [[ "$line" != "$last_line" ]] || python3 -c "import sys;sys.exit(0 if $t-$last_print>=15 else 1)"; then
    printf '%-8s  %-12s %14s  %s\n' "${t}s" "${st:--}" "${by:--}" "${up:--}"
    last_line=$line; last_print=$t
  fi
  [[ -n "$er" && "$er" != "${SEEN_ERR:-}" ]] && echo ">>> B (receiver) error at ${t}s: $er" && SEEN_ERR=$er
  # bytes B had 3s after the kill: anything still in flight should have landed by then
  [[ -z "$stall_bytes" ]] && python3 -c "import sys;sys.exit(0 if $t>=3 else 1)" && stall_bytes=${by:-0}
  [[ -n "$by" && "$by" -gt "$max_bytes" ]] && max_bytes=$by
  FINAL_B=$sb
  [[ "$st" =~ ^(COMPLETE|FAILED|DECLINED|EXPIRED)$ ]] && { FAIL_AT=$t; break; }
  python3 -c "import sys;sys.exit(0 if $t>=$WAIT else 1)" && break
  sleep "$INTERVAL"
done

# ---- checks --------------------------------------------------------------------
echo
echo "Checks:"
st=$(echo "$FINAL_B" | json state); err=$(echo "$FINAL_B" | json error)

if [[ -n "$stall_bytes" ]]; then
  [[ "$max_bytes" -le "$stall_bytes" ]] \
    && pass "B stopped making progress after the kill (stuck at $stall_bytes bytes)" \
    || fail "B kept counting after the kill ($stall_bytes -> $max_bytes bytes)"
fi

if [[ "$st" == FAILED ]]; then
  pass "B ends FAILED (after ${FAIL_AT}s)"
  [[ -n "$err" ]] && pass "B error: \"$err\"" || fail "B FAILED without an error message"
elif [[ "$st" == COMPLETE ]]; then
  fail "B ends COMPLETE even though the sender died partway through"
else
  fail "B still $st after ${WAIT}s (want FAILED; raise --wait if your timeout is longer)"
fi

if [[ -f "$RECEIVER_DL/$FILE_NAME" ]]; then
  got=$(stat -f%z "$RECEIVER_DL/$FILE_NAME")
  fail "partial file left as $RECEIVER_DL/$FILE_NAME ($got of $FILE_SIZE bytes) with the real name"
else
  pass "no partial file under the real name ($FILE_NAME)"
fi

left=$(leftovers)
if [[ "$st" == FAILED ]]; then
  [[ -z "$left" ]] && pass "nothing from this run left in $RECEIVER_DL after FAILED" \
                   || fail "files from this run still in $RECEIVER_DL after FAILED: $(echo $left)"
elif [[ -n "$left" ]]; then
  warn "files from this run in $RECEIVER_DL (B hasn't failed yet): $(echo $left)"
fi

echo
echo "Transfer errors (final status):"
echo "  A (sender):   (killed, not checked)"
echo "  B (receiver): ${err:-none}"
echo "  (restart the sender before the next run)"

echo
if [[ $FAILURES -eq 0 ]]; then echo "All checks passed."; exit 0
else echo "$FAILURES check(s) failed."; exit 1; fi
