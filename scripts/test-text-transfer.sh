#!/usr/bin/env bash
# Behavior test for text snippet transfers (issue #9).
#
# Happy path: A offers a snippet to B with one call, B accepts, and checks:
#   - A only calls one endpoint (/start-text); nothing else is called on A
#   - before accepting, B's /incoming shows type TEXT and textLength, but text is null
#   - both sides end COMPLETE
#   - B's /status has the exact text (newlines, quotes, unicode, backslashes intact)
#   - A's /status never shows the text
#   - fileSize / savedAs are null on both sides; fileName is null on A and "untitled" on B
#   - nothing new shows up in B's download dir
#
# Decline path: B declines a second snippet, and checks:
#   - A ends DECLINED
#   - B never has the text
#
# Validation on A's /start-text:
#   - empty text, blank text and missing text return 400
#   - text over 1 MB returns 413
#
# Start the two instances first (from handoff/):
#   HANDOFF_PORT=8091 HANDOFF_CONFIG_DIR=/tmp/handoff-a HANDOFF_DOWNLOAD_DIR=/tmp/handoff-a-dl ./mvnw spring-boot:run
#   HANDOFF_PORT=8092 HANDOFF_CONFIG_DIR=/tmp/handoff-b HANDOFF_DOWNLOAD_DIR=/tmp/handoff-b-dl ./mvnw spring-boot:run
#
# Usage:
#   scripts/test-text-transfer.sh [options]
#     --sender PORT          default 8091
#     --receiver PORT        default 8092
#     --receiver-dl DIR      receiver's HANDOFF_DOWNLOAD_DIR (default /tmp/handoff-b-dl)
#     --limit BYTES          the text size limit to test against (default 1048576 = 1 MB)
#
# Exit code: 0 if every check passed, 1 otherwise.

set -uo pipefail

SENDER_PORT=8091
RECEIVER_PORT=8092
RECEIVER_DL=/tmp/handoff-b-dl
LIMIT=1048576

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sender) SENDER_PORT=$2; shift 2 ;;
    --receiver) RECEIVER_PORT=$2; shift 2 ;;
    --receiver-dl) RECEIVER_DL=$2; shift 2 ;;
    --limit) LIMIT=$2; shift 2 ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

A="localhost:$SENDER_PORT"
B="localhost:$RECEIVER_PORT"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/handoff-text.XXXXXX")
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

# has_null FIELD < body -> prints "null" if the field is present and null, "missing" if absent, else "set"
field_kind() { python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: print("bad-json", end=""); sys.exit(0)
k=sys.argv[1]
print("missing" if k not in d else ("null" if d[k] is None else "set"), end="")' "$1"; }

# incoming_entry TID < /incoming body -> prints that transfer's JSON object ("" if not listed)
incoming_entry() { python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
for t in d.get("data", []):
    if t.get("transferId")==sys.argv[1]: print(json.dumps(t), end="")' "$1"; }

# start_text_body FILE -> builds {"deviceId":..,"text":<contents of FILE>} safely
start_text_body() { python3 -c 'import json,sys
print(json.dumps({"deviceId": sys.argv[1], "text": open(sys.argv[2], encoding="utf-8").read()}), end="")' "$BID" "$1"; }

status() { curl -s -m 2 "$1/api/transfer/$2/status"; }

wait_finished() { # host tid -> waits up to 10s for a finished state, prints it
  local st=""
  for _ in $(seq 1 40); do
    st=$(status "$1" "$2" | json state)
    [[ "$st" =~ ^(COMPLETE|FAILED|DECLINED|EXPIRED)$ ]] && break
    sleep 0.25
  done
  printf '%s' "$st"
}

offer() { # text-file -> prints transferId (and leaves response in $WORK/start.out)
  start_text_body "$1" > "$WORK/start.json"
  curl -s -o "$WORK/start.out" -w '%{http_code}' -X POST "$A/api/transfer/start-text" \
    -H 'Content-Type: application/json' --data-binary @"$WORK/start.json" > "$WORK/start.code"
  json transferId < "$WORK/start.out"
}

wait_incoming() { # tid -> prints B's /incoming entry for it
  local e=""
  for _ in $(seq 1 20); do
    e=$(curl -s "$B/api/transfer/incoming" | incoming_entry "$1")
    [[ -n "$e" ]] && break
    sleep 0.5
  done
  printf '%s' "$e"
}

respond() { # tid true|false -> prints HTTP code
  curl -s -o /dev/null -w '%{http_code}' -X POST "$B/api/transfer/$1/respond" \
    -H 'Content-Type: application/json' -d "{\"accepted\":$2}"
}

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

mkdir -p "$RECEIVER_DL"
touch "$WORK/marker"   # anything in B's download dir newer than this was created by this run

# The snippet: newlines, a tab, quotes, a backslash, JSON-looking text and non-ASCII.
SNIPPET="$WORK/snippet.txt"
printf 'ssh mike@10.0.0.12 -p 2222\nline two\twith a tab\n"quoted" \\ backslash {"not":"json"}\ncafé ✓ 🎉' > "$SNIPPET"
# Java's String.length() counts UTF-16 units, so the emoji counts as 2
EXPECTED_LEN=$(python3 -c 'import sys;print(len(open(sys.argv[1],encoding="utf-8").read().encode("utf-16-le"))//2, end="")' "$SNIPPET")
EXPECTED_TEXT=$(cat "$SNIPPET")

# ---- happy path ----------------------------------------------------------------
echo
echo "Happy path (offer, accept):"
TID=$(offer "$SNIPPET")
check "/start-text returns 200" "$(cat "$WORK/start.code")" 200
[[ -n "$TID" ]] || { echo "  /start-text body: $(head -c 500 "$WORK/start.out")"; die "/start-text didn't return a transferId"; }
check "A's /start-text response is PENDING" "$(json state < "$WORK/start.out")" PENDING
check "A's /start-text response has type TEXT" "$(json type < "$WORK/start.out")" TEXT
check "A's /start-text response has no text" "$(field_kind text < "$WORK/start.out")" null

ENTRY=$(wait_incoming "$TID")
[[ -n "$ENTRY" ]] || die "transfer never showed up in B's /incoming"
check "B's offer has type TEXT" "$(echo "$ENTRY" | json type)" TEXT
check "B's offer has textLength $EXPECTED_LEN" "$(echo "$ENTRY" | json textLength)" "$EXPECTED_LEN"
check "B's offer has no text before accepting" "$(echo "$ENTRY" | field_kind text)" null

check "B accepts (/respond returns 200)" "$(respond "$TID" true)" 200
# From here on, nothing is called on A except /status: the one-call requirement.

ST_A=$(wait_finished "$A" "$TID")
ST_B=$(wait_finished "$B" "$TID")
SA=$(status "$A" "$TID"); SB=$(status "$B" "$TID")
[[ "$ST_A" != COMPLETE ]] && echo "  >>> A error: $(echo "$SA" | json error)"
[[ "$ST_B" != COMPLETE ]] && echo "  >>> B error: $(echo "$SB" | json error)"
check "A ends COMPLETE without any call besides /start-text" "$ST_A" COMPLETE
check "B ends COMPLETE" "$ST_B" COMPLETE

GOT_TEXT=$(echo "$SB" | json text)
if [[ "$GOT_TEXT" == "$EXPECTED_TEXT" ]]; then
  pass "B's text matches exactly"
else
  fail "B's text doesn't match"
  echo "    expected: $(printf '%q' "$EXPECTED_TEXT")"
  echo "    got:      $(printf '%q' "$GOT_TEXT")"
fi
check "A never shows the text" "$(echo "$SA" | field_kind text)" null
check "B's type is TEXT" "$(echo "$SB" | json type)" TEXT
for side in A B; do
  body=$SA; [[ $side == B ]] && body=$SB
  for f in fileSize savedAs; do
    check "$side's $f is null" "$(echo "$body" | field_kind "$f")" null
  done
done
check "A's fileName is null" "$(echo "$SA" | field_kind fileName)" null
check "B's fileName is \"untitled\"" "$(echo "$SB" | json fileName)" untitled

NEW_FILES=$(find "$RECEIVER_DL" -type f -newer "$WORK/marker" 2>/dev/null)
if [[ -z "$NEW_FILES" ]]; then pass "nothing was written to B's download dir"
else fail "files appeared in B's download dir: $NEW_FILES"; fi

# ---- decline path ----------------------------------------------------------------
echo
echo "Decline path:"
TID2=$(offer "$SNIPPET")
[[ -n "$TID2" ]] || die "/start-text didn't return a transferId for the decline test"
[[ -n "$(wait_incoming "$TID2")" ]] || die "second offer never showed up in B's /incoming"
check "B declines (/respond returns 200)" "$(respond "$TID2" false)" 200
check "A ends DECLINED" "$(wait_finished "$A" "$TID2")" DECLINED
check "B never has the text" "$(status "$B" "$TID2" | field_kind text)" null

# ---- validation ----------------------------------------------------------------
echo
echo "Validation on /start-text:"
code_for() { curl -s -o /dev/null -w '%{http_code}' -X POST "$A/api/transfer/start-text" \
  -H 'Content-Type: application/json' --data-binary @"$1"; }

printf '{"deviceId":"%s","text":""}' "$BID" > "$WORK/empty.json"
printf '{"deviceId":"%s","text":"   \\n  "}' "$BID" > "$WORK/blank.json"
printf '{"deviceId":"%s"}' "$BID" > "$WORK/missing.json"
check "empty text returns 400" "$(code_for "$WORK/empty.json")" 400
check "blank text returns 400" "$(code_for "$WORK/blank.json")" 400
check "missing text returns 400" "$(code_for "$WORK/missing.json")" 400

python3 -c 'import json,sys
print(json.dumps({"deviceId": sys.argv[1], "text": "a" * (int(sys.argv[2]) + 1)}), end="")' "$BID" "$LIMIT" > "$WORK/big.json"
check "text over $LIMIT bytes returns 413" "$(code_for "$WORK/big.json")" 413

# ---- summary ----------------------------------------------------------------
echo
if [[ $FAILURES -eq 0 ]]; then echo "All checks passed."; exit 0
else echo "$FAILURES check(s) failed."; exit 1; fi
