#!/usr/bin/env bash
# Behavior test for live transfer progress (issue #7).
#
# Sends one large file from instance A to instance B over the public API,
# polls /status on both sides while it runs, and checks:
#   - both sides switch to TRANSFERRING right after /send
#   - bytesTransferred climbs (never goes backwards, has real in-between values)
#   - the sender never reports done while the receiver is still behind
#   - both end COMPLETE with bytesTransferred == fileSize
#   - the receiver reports savedAs, and that file exists with the full size
#
# With --kill-receiver-after N it instead kills B N seconds into the transfer and
# checks that A ends FAILED with a readable error, and that no partial file is
# left in B's download dir looking like a real one.
#
# Start the two instances first (from handoff/):
#   HANDOFF_PORT=8091 HANDOFF_CONFIG_DIR=/tmp/handoff-a HANDOFF_DOWNLOAD_DIR=/tmp/handoff-a-dl ./mvnw spring-boot:run
#   HANDOFF_PORT=8092 HANDOFF_CONFIG_DIR=/tmp/handoff-b HANDOFF_DOWNLOAD_DIR=/tmp/handoff-b-dl ./mvnw spring-boot:run
#
# Usage:
#   scripts/test-transfer-progress.sh [options]
#     --sender PORT               default 8091
#     --receiver PORT             default 8092
#     --receiver-dl DIR           receiver's HANDOFF_DOWNLOAD_DIR (default /tmp/handoff-b-dl)
#     --size SIZE                 test file size for mkfile, e.g. 3g, 500m (default 3g)
#     --interval SECONDS          poll interval (default 0.5)
#     --kill-receiver-after SECS  failure mode: kill the receiver mid-transfer
#
# Exit code: 0 if every check passed, 1 otherwise.

set -uo pipefail

SENDER_PORT=8091
RECEIVER_PORT=8092
RECEIVER_DL=/tmp/handoff-b-dl
SIZE=3g
INTERVAL=0.5
KILL_AFTER=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sender) SENDER_PORT=$2; shift 2 ;;
    --receiver) RECEIVER_PORT=$2; shift 2 ;;
    --receiver-dl) RECEIVER_DL=$2; shift 2 ;;
    --size) SIZE=$2; shift 2 ;;
    --interval) INTERVAL=$2; shift 2 ;;
    --kill-receiver-after) KILL_AFTER=$2; shift 2 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

A="localhost:$SENDER_PORT"
B="localhost:$RECEIVER_PORT"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/handoff-progress.XXXXXX")
FILE_NAME="progress-test-$(date +%s).bin"
FILE="$WORK/$FILE_NAME"
SAMPLES="$WORK/samples.tsv"
SEND_OUT="$WORK/send.out"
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

# ---- preflight ---------------------------------------------------------------
curl -s -m 2 -o /dev/null "$A/api/identity" || die "sender not reachable at $A"
curl -s -m 2 -o /dev/null "$B/api/identity" || die "receiver not reachable at $B"
BID=$(curl -s "$B/api/identity" | json id)
[[ -n "$BID" ]] || die "couldn't read receiver id from $B/api/identity"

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

# ---- send + poll ---------------------------------------------------------------
curl -s -o "$SEND_OUT" -w '%{http_code}' -X POST "$A/api/transfer/$TID/send" -F "file=@$FILE" \
  > "$WORK/send.code" &
SEND_PID=$!
START=$(python3 -c 'import time;print(time.time())')
KILLED=""
SEEN_ERR_A=""; SEEN_ERR_B=""

printf '%-8s  %-12s %14s %6s   %-12s %14s %6s\n' time A-state A-bytes A-% B-state B-bytes B-%
: > "$SAMPLES"
while true; do
  sa=$(status "$A"); sb=$(status "$B")
  st_a=$(echo "$sa" | json state); by_a=$(echo "$sa" | json bytesTransferred)
  st_b=$(echo "$sb" | json state); by_b=$(echo "$sb" | json bytesTransferred)
  t=$(python3 -c "import time;print(f'{time.time()-$START:.1f}')")
  pct() { [[ -n "$1" ]] && python3 -c "print(f'{100*$1/$FILE_SIZE:.1f}')" || echo "-"; }
  printf '%-8s  %-12s %14s %6s   %-12s %14s %6s\n' "${t}s" "${st_a:--}" "${by_a:--}" "$(pct "$by_a")" \
    "${st_b:--}" "${by_b:--}" "$(pct "$by_b")"
  printf '%s\t%s\t%s\t%s\t%s\n' "$t" "$st_a" "$by_a" "$st_b" "$by_b" >> "$SAMPLES"

  # Print each side's error the moment it first shows up (or changes)
  er_a=$(echo "$sa" | json error); er_b=$(echo "$sb" | json error)
  [[ -n "$er_a" && "$er_a" != "$SEEN_ERR_A" ]] && echo ">>> A (sender) error at ${t}s: $er_a" && SEEN_ERR_A=$er_a
  [[ -n "$er_b" && "$er_b" != "$SEEN_ERR_B" ]] && echo ">>> B (receiver) error at ${t}s: $er_b" && SEEN_ERR_B=$er_b

  if [[ -n "$KILL_AFTER" && -z "$KILLED" ]] && python3 -c "import sys;sys.exit(0 if $t>=$KILL_AFTER else 1)"; then
    pid=$(lsof -tiTCP:"$RECEIVER_PORT" -sTCP:LISTEN)
    [[ -n "$pid" ]] && kill "$pid" && KILLED=$t && echo ">>> killed receiver (pid $pid) at ${t}s"
  fi

  [[ "$st_a" =~ ^(COMPLETE|FAILED)$ ]] && { [[ -n "$KILLED" || "$st_b" =~ ^(COMPLETE|FAILED)$ ]]; } && break
  if [[ -n "$KILLED" ]] && python3 -c "import sys;sys.exit(0 if $t-$KILLED>15 else 1)"; then break; fi
  python3 -c "import sys;sys.exit(0 if $t>900 else 1)" && { echo "Timed out after 15 minutes"; break; }
  sleep "$INTERVAL"
done
wait "$SEND_PID" 2>/dev/null; SEND_PID=""
SEND_CODE=$(cat "$WORK/send.code" 2>/dev/null)

# ---- checks --------------------------------------------------------------------
echo
echo "Checks (/send returned ${SEND_CODE:-?}):"
if [[ -n "$SEND_CODE" && "$SEND_CODE" != 2* ]]; then
  send_msg=$(json message < "$SEND_OUT" 2>/dev/null)
  echo "  /send error body: ${send_msg:-$(head -c 500 "$SEND_OUT" 2>/dev/null)}"
fi

python3 - "$SAMPLES" "$FILE_SIZE" "${KILLED:-}" > "$WORK/checks.out" <<'PY'
import sys
rows=[l.rstrip("\n").split("\t") for l in open(sys.argv[1]) if l.strip()]
size=int(sys.argv[2]); killed=sys.argv[3]
def num(x):
    try: return int(x)
    except: return None
out=[]
def res(ok,msg,kind=None): out.append(f"{kind or ('PASS' if ok else 'FAIL')}\t{msg}")

first=rows[0] if rows else None
if first:
    res(first[1]=="TRANSFERRING" and first[3]=="TRANSFERRING",
        f"first sample after /send: A={first[1]}, B={first[3]} (want TRANSFERRING on both)")

for side,si,bi in (("A (sender)",1,2),("B (receiver)",3,4)):
    vals=[num(r[bi]) for r in rows if num(r[bi]) is not None and (not killed or side.startswith("A") or float(r[0])<float(killed))]
    back=[(a,b) for a,b in zip(vals,vals[1:]) if b<a]
    res(not back, f"{side}: bytesTransferred never goes backwards" + (f" (dropped {back[0][0]} -> {back[0][1]})" if back else ""))
    mids=sorted({v for v in vals if 0<v<size})
    res(len(mids)>=3, f"{side}: {len(mids)} distinct in-between values seen (want >= 3 for a live bar)")

ahead=[r for r in rows if num(r[2]) is not None and num(r[4]) is not None and num(r[2])>=size and num(r[4])<size and r[3]=="TRANSFERRING"]
res(not ahead, "sender never reports 100% while receiver is still transferring"
    + (f" (at {ahead[0][0]}s: A={ahead[0][2]}, B={ahead[0][4]})" if ahead else ""))
print("\n".join(out))
PY
while IFS=$'\t' read -r kind msg; do
  case "$kind" in PASS) pass "$msg" ;; FAIL) fail "$msg" ;; *) warn "$msg" ;; esac
done < "$WORK/checks.out"

FINAL_A=$(status "$A")
if [[ -z "$KILLED" ]]; then
  FINAL_B=$(status "$B")
  for side in A B; do
    body=$([[ $side == A ]] && echo "$FINAL_A" || echo "$FINAL_B")
    st=$(echo "$body" | json state); by=$(echo "$body" | json bytesTransferred)
    [[ "$st" == COMPLETE ]] && pass "$side ends COMPLETE" || fail "$side ends $st (want COMPLETE)"
    [[ "$by" == "$FILE_SIZE" ]] && pass "$side bytesTransferred == fileSize" || fail "$side bytesTransferred is $by (want $FILE_SIZE)"
    [[ -n "$(echo "$body" | json completedAt)" ]] && pass "$side has completedAt" || warn "$side has no completedAt (nice-to-have)"
  done
  SAVED=$(echo "$FINAL_B" | json savedAs)
  if [[ -z "$SAVED" ]]; then
    fail "receiver has no savedAs"
  else
    [[ "$SAVED" != */* ]] && pass "savedAs is a bare file name: $SAVED" || fail "savedAs contains a path: $SAVED"
    if [[ -f "$RECEIVER_DL/$SAVED" ]]; then
      got=$(stat -f%z "$RECEIVER_DL/$SAVED")
      [[ "$got" == "$FILE_SIZE" ]] && pass "$RECEIVER_DL/$SAVED exists with the full size" \
                                   || fail "$RECEIVER_DL/$SAVED is $got bytes (want $FILE_SIZE)"
    else
      fail "savedAs file not found in $RECEIVER_DL (check --receiver-dl)"
    fi
  fi
  [[ -n "$(echo "$FINAL_A" | json savedAs)" ]] && warn "sender also has savedAs set (expected null on the sender)"
else
  st=$(echo "$FINAL_A" | json state); err=$(echo "$FINAL_A" | json error)
  [[ "$st" == FAILED ]] && pass "sender ends FAILED after receiver was killed" || fail "sender ends $st (want FAILED)"
  [[ -n "$err" ]] && pass "sender error: \"$err\"" || fail "sender FAILED without an error message"
  last_fail=$(awk -F'\t' '$2=="FAILED"{print $1; exit}' "$SAMPLES")
  if [[ -n "$last_fail" ]]; then
    secs=$(python3 -c "print(f'{$last_fail-$KILLED:.1f}')")
    python3 -c "import sys;sys.exit(0 if $last_fail-$KILLED<=5 else 1)" \
      && pass "sender noticed within ${secs}s" || warn "sender took ${secs}s to notice (want a few seconds)"
  fi
  if [[ -f "$RECEIVER_DL/$FILE_NAME" ]]; then
    got=$(stat -f%z "$RECEIVER_DL/$FILE_NAME")
    fail "partial file left as $RECEIVER_DL/$FILE_NAME ($got of $FILE_SIZE bytes) with the real name"
  else
    pass "no partial file left under the real name ($FILE_NAME)"
  fi
  leftovers=$(ls -a "$RECEIVER_DL" 2>/dev/null | grep -F "${FILE_NAME%.bin}" | grep -vx "$FILE_NAME")
  [[ -n "$leftovers" ]] && warn "files from this run left in $RECEIVER_DL (check they're clearly partial): $leftovers"
  echo "  (restart the receiver before the next run)"
fi

echo
echo "Transfer errors (final status):"
err_a=$(echo "$FINAL_A" | json error)
echo "  A (sender):   ${err_a:-none}"
if [[ -z "$KILLED" ]]; then
  err_b=$(echo "$FINAL_B" | json error)
  echo "  B (receiver): ${err_b:-none}"
else
  echo "  B (receiver): (killed, not checked)"
fi

echo
if [[ $FAILURES -eq 0 ]]; then echo "All checks passed."; exit 0
else echo "$FAILURES check(s) failed."; exit 1; fi
