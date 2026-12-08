#!/usr/bin/env bash
# Behavior test for file names (the special-character bug).
#
# Sends a small file under each of these names from A to B, over the public API:
#   - a macOS screenshot name (narrow no-break space, U+202F, before "AM")
#   - an emoji name, a Japanese name, and an accented Latin name
#   - "../../escape.txt" and "..\..\escape.txt" (directory parts must be stripped)
#
# For each one it checks:
#   - B's incoming offer already shows the cleaned name, before accepting
#   - both sides end COMPLETE (before the fix, anything above U+00FF failed on A)
#   - B's fileName and savedAs are the cleaned name
#   - the file exists in B's download dir under exactly that name, with the right bytes
#   - for the traversal names, nothing was written next to B's download dir
#
# Every file is 1.5 MB, so each name has to survive more than one chunk.
#
# Start the two instances first (from handoff/):
#   HANDOFF_PORT=8091 HANDOFF_CONFIG_DIR=/tmp/handoff-a HANDOFF_DOWNLOAD_DIR=/tmp/handoff-a-dl ./mvnw spring-boot:run
#   HANDOFF_PORT=8092 HANDOFF_CONFIG_DIR=/tmp/handoff-b HANDOFF_DOWNLOAD_DIR=/tmp/handoff-b-dl ./mvnw spring-boot:run
#
# Usage:
#   scripts/test-file-names.sh [options]
#     --sender PORT          default 8091
#     --receiver PORT        default 8092
#     --receiver-dl DIR      receiver's HANDOFF_DOWNLOAD_DIR (default /tmp/handoff-b-dl)
#
# The received files are deleted from B's download dir when the script ends.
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
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

A="localhost:$SENDER_PORT"
B="localhost:$RECEIVER_PORT"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/handoff-names.XXXXXX")
RUN=$(date +%s)
FAILURES=0
RECEIVED=()

cleanup() {
  for f in ${RECEIVED[@]+"${RECEIVED[@]}"}; do rm -f "$f"; done
  rm -rf "$WORK"
}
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

# incoming_name TID < /incoming body -> prints that offer's fileName ("" if not listed)
incoming_name() { python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
for t in d.get("data", []):
    if t.get("transferId")==sys.argv[1]: print(t.get("fileName") or "", end="")' "$1"; }

status() { curl -s -m 2 "$1/api/transfer/$2/status"; }

wait_state() { # host tid state -> waits up to 30s for that state, prints the last state seen
  local st=""
  for _ in $(seq 1 120); do
    st=$(status "$1" "$2" | json state)
    [[ "$st" == "$3" ]] && break
    [[ "$st" == FAILED || "$st" == DECLINED ]] && break
    sleep 0.25
  done
  printf '%s' "$st"
}

# ---- preflight ---------------------------------------------------------------
curl -s -m 2 -o /dev/null "$A/api/identity" || die "sender not reachable at $A"
curl -s -m 2 -o /dev/null "$B/api/identity" || die "receiver not reachable at $B"
BID=$(curl -s "$B/api/identity" | json id)
[[ -n "$BID" ]] || die "couldn't read B's device id"

echo "Waiting for A to discover B..."
for _ in $(seq 1 20); do
  curl -s "$A/api/devices" | grep -q "\"$BID\"" && break
  sleep 1
done
curl -s "$A/api/devices" | grep -q "\"$BID\"" || die "A never saw B in /api/devices"
mkdir -p "$RECEIVER_DL"

PAYLOAD="$WORK/payload.bin"
head -c 1572864 /dev/urandom > "$PAYLOAD"
SIZE=$(stat -f%z "$PAYLOAD")

# One case per line: label <TAB> name sent <TAB> name B should save. Built in Python so the
# non-ASCII characters are exact (macOS bash 3.2 can't write \u escapes).
python3 - "$RUN" > "$WORK/cases.tsv" <<'EOF'
import sys
r = sys.argv[1]
cases = [
    ("macOS screenshot (U+202F)", f"Screenshot 2026-12-08 at 10.02.29 AM {r}.png", None),
    ("emoji",                     f"\U0001F389 party {r}.txt",                         None),
    ("Japanese",                  f"日本語 {r}.txt",                        None),
    ("accented Latin",            f"café {r}.txt",                                 None),
    ("../ traversal",             f"../../escape-slash-{r}.txt",                        f"escape-slash-{r}.txt"),
    ("..\\ traversal",            f"..\\..\\escape-backslash-{r}.txt",                  f"escape-backslash-{r}.txt"),
]
for label, sent, expected in cases:
    print(f"{label}\t{sent}\t{expected or sent}")
EOF

# ---- one transfer per name ---------------------------------------------------
while IFS=$'\t' read -r LABEL SENT EXPECTED; do
  echo
  echo "$LABEL:"

  body=$(python3 -c 'import json,sys
print(json.dumps({"deviceId":sys.argv[1],"fileName":sys.argv[2],"fileSize":int(sys.argv[3])}))' \
    "$BID" "$SENT" "$SIZE")
  TID=$(curl -s -X POST "$A/api/transfer/start" -H 'Content-Type: application/json; charset=UTF-8' \
    --data-binary "$body" | json transferId)
  [[ -n "$TID" ]] || { fail "/start didn't return a transferId"; continue; }

  OFFERED=""
  for _ in $(seq 1 20); do
    OFFERED=$(curl -s "$B/api/transfer/incoming" | incoming_name "$TID")
    [[ -n "$OFFERED" ]] && break
    sleep 0.5
  done
  check "B's offer shows the cleaned name" "$OFFERED" "$EXPECTED"

  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/api/transfer/$TID/respond" \
    -H 'Content-Type: application/json' -d '{"accepted":true}')
  [[ "$code" == 200 ]] || { fail "B couldn't accept (HTTP $code)"; continue; }
  [[ "$(wait_state "$A" "$TID" ACCEPTED)" == ACCEPTED ]] || { fail "A never reached ACCEPTED"; continue; }

  curl -s -o /dev/null -X POST "$A/api/transfer/$TID/send" -F "file=@$PAYLOAD"

  check "A ends COMPLETE" "$(wait_state "$A" "$TID" COMPLETE)" COMPLETE
  check "B ends COMPLETE" "$(wait_state "$B" "$TID" COMPLETE)" COMPLETE
  SB=$(status "$B" "$TID")
  ERR_A=$(status "$A" "$TID" | json error)
  [[ -n "$ERR_A" ]] && echo "    A's error: $ERR_A"
  check "B's fileName" "$(echo "$SB" | json fileName)" "$EXPECTED"
  check "B's savedAs" "$(echo "$SB" | json savedAs)" "$EXPECTED"

  TARGET="$RECEIVER_DL/$EXPECTED"
  if [[ -f "$TARGET" ]]; then
    RECEIVED+=("$TARGET")
    pass "file exists under exactly that name"
    cmp -s "$PAYLOAD" "$TARGET" && pass "file contents match" || fail "file contents differ"
  else
    fail "no file named '$EXPECTED' in $RECEIVER_DL"
  fi

  if [[ "$SENT" != "$EXPECTED" ]]; then
    OUTSIDE="$(dirname "$RECEIVER_DL")/$EXPECTED"
    [[ ! -e "$OUTSIDE" ]] && pass "nothing written outside the download dir" \
      || fail "a file escaped the download dir: $OUTSIDE"
  fi
done < "$WORK/cases.tsv"

# ---- summary ----------------------------------------------------------------------
echo
if [[ $FAILURES -eq 0 ]]; then echo "All checks passed."; exit 0
else echo "$FAILURES check(s) failed."; exit 1; fi
