#!/usr/bin/env bash
# Behavior test for the RECEIVER's half of the sender-failure notification.
#
# The script plays the sender's backend itself: it calls B's
# /api/peer/transfer/{id}/transfer-failed directly, so no sender-side failure
# has to be forced. (The sender's half, "A calls this when it fails", is tested
# by hand for now.)
#
# Checks:
#   1. Accepted, no bytes yet: B goes FAILED with the exact reason sent
#      (including non-ASCII) and errorSource PEER, and nothing is left in B's
#      download dir
#   2. Mid-transfer (one chunk written): B goes FAILED with errorSource PEER,
#      and the partial file is deleted from B's download dir
#   3. Already COMPLETE: the notify changes nothing (state and text stay,
#      no error or errorSource)
#   4. B's own OUTGOING transfer: rejected with 409, and the transfer is untouched
#   5. Unknown transfer id: 404
#
# Start the two instances first (from handoff/):
#   HANDOFF_PORT=8091 HANDOFF_CONFIG_DIR=/tmp/handoff-a HANDOFF_DOWNLOAD_DIR=/tmp/handoff-a-dl ./mvnw spring-boot:run
#   HANDOFF_PORT=8092 HANDOFF_CONFIG_DIR=/tmp/handoff-b HANDOFF_DOWNLOAD_DIR=/tmp/handoff-b-dl ./mvnw spring-boot:run
#
# Usage:
#   scripts/test-transfer-failed-notify.sh [options]
#     --sender PORT          default 8091
#     --receiver PORT        default 8092
#     --receiver-dl DIR      receiver's HANDOFF_DOWNLOAD_DIR (default /tmp/handoff-b-dl)
#
# Side effect: the transfers from checks 1 and 2 stay ACCEPTED on A (no /send is
# ever called) until A's sweep fails them about 10 minutes later. That's expected.
#
# Exit code: 0 if every check passed, 1 otherwise.

set -uo pipefail

SENDER_PORT=8091
RECEIVER_PORT=8092
RECEIVER_DL=/tmp/handoff-b-dl

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sender) SENDER_PORT=$2; shift 2 ;;
    --receiver) RECEIVER_PORT=$2; shift 2 ;;
    --receiver-dl) RECEIVER_DL=$2; shift 2 ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

A="localhost:$SENDER_PORT"
B="localhost:$RECEIVER_PORT"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/handoff-notify.XXXXXX")
RUN=$(date +%s)
FAILURES=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; FAILURES=$((FAILURES + 1)); }
die()  { echo "ERROR: $1"; exit 1; }
check() { if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (expected '$3', got '$2')"; fi; }

# json FIELD < body  -> prints the field ("" if missing/null)
json() { python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
v=d.get(sys.argv[1]) if isinstance(d,dict) else None
print("" if v is None else v, end="")' "$1"; }

status() { curl -s -m 2 "$1/api/transfer/$2/status"; }

wait_state() { # host tid state -> waits up to 10s for that state, prints the last state seen
  local st=""
  for _ in $(seq 1 40); do
    st=$(status "$1" "$2" | json state)
    [[ "$st" == "$3" ]] && break
    sleep 0.25
  done
  printf '%s' "$st"
}

wait_incoming() { # host tid -> waits until the offer shows in that host's /incoming
  for _ in $(seq 1 20); do
    curl -s "$1/api/transfer/incoming" | grep -q "$2" && return 0
    sleep 0.5
  done
  return 1
}

respond() { # host tid true|false -> prints HTTP code
  curl -s -o /dev/null -w '%{http_code}' -X POST "$1/api/transfer/$2/respond" \
    -H 'Content-Type: application/json' -d "{\"accepted\":$3}"
}

# notify TID REASON -> calls B's /transfer-failed as A's backend would; prints HTTP code
notify() {
  printf '%s' "$2" > "$WORK/reason.txt"
  curl -s -o "$WORK/notify.out" -w '%{http_code}' -X POST "$B/api/peer/transfer/$1/transfer-failed" \
    -H 'Content-Type: text/plain; charset=UTF-8' --data-binary @"$WORK/reason.txt"
}

# offer_file NAME SIZE -> A offers a file to B; prints transferId
offer_file() {
  curl -s -X POST "$A/api/transfer/start" -H 'Content-Type: application/json' \
    -d "{\"deviceId\":\"$BID\",\"fileName\":\"$1\",\"fileSize\":$2}" | json transferId
}

# accepted_file_offer NAME SIZE -> offers, B accepts, waits for A to see ACCEPTED; prints transferId
accepted_file_offer() {
  local tid
  tid=$(offer_file "$1" "$2")
  [[ -n "$tid" ]] || die "/start didn't return a transferId"
  wait_incoming "$B" "$tid" || die "offer $tid never showed up in B's /incoming"
  [[ "$(respond "$B" "$tid" true)" == 200 ]] || die "B couldn't accept $tid"
  [[ "$(wait_state "$A" "$tid" ACCEPTED)" == ACCEPTED ]] || die "A never reached ACCEPTED for $tid"
  printf '%s' "$tid"
}

files_named() { # stem -> any file in B's download dir starting with that stem
  find "$RECEIVER_DL" -maxdepth 1 -type f -name "$1*" 2>/dev/null
}

# ---- preflight ---------------------------------------------------------------
curl -s -m 2 -o /dev/null "$A/api/identity" || die "sender not reachable at $A"
curl -s -m 2 -o /dev/null "$B/api/identity" || die "receiver not reachable at $B"
AID=$(curl -s "$A/api/identity" | json id)
BID=$(curl -s "$B/api/identity" | json id)
[[ -n "$AID" && -n "$BID" ]] || die "couldn't read device ids"

echo "Waiting for A and B to discover each other..."
for _ in $(seq 1 20); do
  curl -s "$A/api/devices" | grep -q "\"$BID\"" && curl -s "$B/api/devices" | grep -q "\"$AID\"" && break
  sleep 1
done
curl -s "$A/api/devices" | grep -q "\"$BID\"" || die "A never saw B in /api/devices"
curl -s "$B/api/devices" | grep -q "\"$AID\"" || die "B never saw A in /api/devices"
mkdir -p "$RECEIVER_DL"

REASON='Test: the sender failed (café ✓)'

# ---- 1. accepted, no bytes yet --------------------------------------------------
echo
echo "1. Accepted, before any bytes:"
NAME1="notify-before-$RUN.bin"
TID1=$(accepted_file_offer "$NAME1" 3145728)
check "B is ACCEPTED before the notify" "$(status "$B" "$TID1" | json state)" ACCEPTED
check "notify returns 200" "$(notify "$TID1" "$REASON")" 200
SB=$(status "$B" "$TID1")
check "B ends FAILED" "$(echo "$SB" | json state)" FAILED
check "B's error is the exact reason sent" "$(echo "$SB" | json error)" "$REASON"
check "B's errorSource is PEER" "$(echo "$SB" | json errorSource)" PEER
[[ -z "$(files_named "${NAME1%.bin}")" ]] && pass "nothing in B's download dir" \
  || fail "file left in B's download dir: $(files_named "${NAME1%.bin}")"

# ---- 2. mid-transfer, partial file on disk ---------------------------------------
echo
echo "2. Mid-transfer (one 1 MB chunk of 3 MB written):"
NAME2="notify-mid-$RUN.bin"
TID2=$(accepted_file_offer "$NAME2" 3145728)
head -c 1048576 /dev/urandom > "$WORK/chunk.bin"
code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/api/peer/transfer/$TID2/upload" \
  -H 'Content-Type: application/octet-stream' \
  -H 'Content-Range: bytes 0-1048575/3145728' \
  -H "X-File-Name: $NAME2" --data-binary @"$WORK/chunk.bin")
check "first chunk accepted by B" "$code" 200
check "B is TRANSFERRING" "$(status "$B" "$TID2" | json state)" TRANSFERRING
[[ -n "$(files_named "${NAME2%.bin}")" ]] && pass "partial file exists in B's download dir" \
  || fail "no partial file found, so the cleanup check below proves nothing"
check "notify returns 200" "$(notify "$TID2" "$REASON")" 200
SB=$(status "$B" "$TID2")
check "B ends FAILED" "$(echo "$SB" | json state)" FAILED
check "B's error is the exact reason sent" "$(echo "$SB" | json error)" "$REASON"
check "B's errorSource is PEER" "$(echo "$SB" | json errorSource)" PEER
[[ -z "$(files_named "${NAME2%.bin}")" ]] && pass "partial file was deleted" \
  || fail "partial file still there: $(files_named "${NAME2%.bin}")"

# ---- 3. already COMPLETE ----------------------------------------------------------
echo
echo "3. Already COMPLETE:"
TID3=$(curl -s -X POST "$A/api/transfer/start-text" -H 'Content-Type: application/json' \
  -d "{\"deviceId\":\"$BID\",\"text\":\"notify test $RUN\"}" | json transferId)
[[ -n "$TID3" ]] || die "/start-text didn't return a transferId"
wait_incoming "$B" "$TID3" || die "text offer never showed up in B's /incoming"
respond "$B" "$TID3" true > /dev/null
[[ "$(wait_state "$B" "$TID3" COMPLETE)" == COMPLETE ]] || die "text transfer never completed on B"
code=$(notify "$TID3" "$REASON")
SB=$(status "$B" "$TID3")
echo "    (notify returned $code)"
check "B stays COMPLETE" "$(echo "$SB" | json state)" COMPLETE
check "B still has the text" "$(echo "$SB" | json text)" "notify test $RUN"
check "B has no error" "$(echo "$SB" | json error)" ""
check "B has no errorSource" "$(echo "$SB" | json errorSource)" ""

# ---- 4. B's own outgoing transfer -------------------------------------------------
echo
echo "4. B's own outgoing transfer:"
TID4=$(curl -s -X POST "$B/api/transfer/start" -H 'Content-Type: application/json' \
  -d "{\"deviceId\":\"$AID\",\"fileName\":\"notify-outgoing-$RUN.bin\",\"fileSize\":1024}" | json transferId)
[[ -n "$TID4" ]] || die "B's /start didn't return a transferId"
wait_incoming "$A" "$TID4" || die "B's offer never showed up in A's /incoming"
check "notify returns 409" "$(notify "$TID4" "$REASON")" 409
check "B's outgoing transfer is still PENDING" "$(status "$B" "$TID4" | json state)" PENDING
respond "$A" "$TID4" false > /dev/null   # tidy up: A declines it

# ---- 5. unknown id ----------------------------------------------------------------
echo
echo "5. Unknown transfer id:"
check "notify returns 404" "$(notify "no-such-transfer-$RUN" "$REASON")" 404

# ---- summary ----------------------------------------------------------------------
echo
if [[ $FAILURES -eq 0 ]]; then echo "All checks passed."; exit 0
else echo "$FAILURES check(s) failed."; exit 1; fi
