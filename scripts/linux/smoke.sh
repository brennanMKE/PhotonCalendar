#!/bin/sh
# Starts a built photoncalendar with the invented calendar, asks it something, and stops it. Then checks a configuration.
# It needs only a shell and curl or wget, so it also runs on small systems. Not as root. Nothing leaves this computer.
#
#   scripts/linux/smoke.sh path/to/photoncalendar
set -eu
program=$1
example="$(dirname "$0")/../../docs/example-config.json"
folder=$(mktemp -d)
server=
stop() { [ -z "$server" ] || kill -KILL "$server" 2>/dev/null || true; rm -rf "$folder"; }
trap stop EXIT
fail() { echo "smoke: FAILED: $*" >&2; cat "$folder"/*.txt >&2; exit 1; }

"$program" --version

# If there is no data about time zones, it has to say what is missing.
"$program" serve --port 0 >"$folder/out.txt" 2>"$folder/problems.txt" &
server=$!
tries=0
until grep -q 'listening on ' "$folder/out.txt" && grep -q 'pcal_' "$folder/out.txt"; do
  if ! kill -0 "$server" 2>/dev/null; then
    server=
    [ ! -e /usr/share/zoneinfo ] && grep -q tzdata "$folder/problems.txt" || fail "it didn't start"
    echo "smoke: passed: without data about time zones, it names tzdata"
    exit 0
  fi
  tries=$((tries + 1)); [ "$tries" -lt 100 ] || fail "it said no address and key within 10 seconds"
  sleep 0.1
done
address=http://$(sed -n 's/^listening on \([0-9.]*:[0-9]*\).*/\1/p' "$folder/out.txt" | head -n 1)
key=$(grep -o 'pcal_[A-Za-z0-9_-]*' "$folder/out.txt" | head -n 1)

ask() { # status code of the answer, with this key
  if command -v curl >/dev/null; then curl -s -m 10 -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "$address/calendar/status"
  else wget -S -T 10 -O /dev/null --header "Authorization: Bearer $1" "$address/calendar/status" 2>&1 | sed -n 's/.*HTTP\/1.1 \([0-9]*\).*/\1/p' | head -n 1; fi
}
status=$(ask "$key"); [ "$status" = 200 ] || fail "status $status with the key"
status=$(ask "wrong"); [ "$status" = 401 ] || fail "status $status with a wrong key"

kill -TERM "$server"
status=0; wait "$server" || status=$?
server=
[ "$status" = 0 ] || fail "it ended with $status"

mkdir -m 700 "$folder/own"
cp "$example" "$folder/own/photoncalendar.json"
chmod 600 "$folder/own/photoncalendar.json"
"$program" check "$folder/own" >"$folder/check.txt" 2>&1 || fail "check refused the example"
chmod 640 "$folder/own/photoncalendar.json"
if "$program" check "$folder/own" >"$folder/check.txt" 2>&1; then fail "check accepted a file that others can read"; fi
echo "smoke: passed"
