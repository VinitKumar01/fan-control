#!/bin/bash
# Hardware checks for macfan. Usage: sudo ./hwtest.sh [--sleep]
# --sleep also puts the Mac to sleep once and schedules a wake after 45 s.
cd "$(dirname "$0")" || exit 1
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
[ -x ./macfan ] || { echo "build first: make"; exit 1; }

log=$(mktemp) ; fails=0 ; load=()
cleanup() { [ ${#load[@]} -gt 0 ] && kill "${load[@]}" 2>/dev/null; ./macfan auto >/dev/null 2>&1; rm -f "$log"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

result() { if [ "$1" = 0 ]; then echo "PASS  $2"; else echo "FAIL  $2"; ./macfan; sed 's/^/      /' "$log"; fails=$((fails+1)); fi; }
start() { ./macfan "$@" >"$log" 2>&1 & pid=$!; }
released() { [ "$(./macfan | grep -c manual)" = 0 ] && ! kill -0 "$pid" 2>/dev/null; }
# every fan manual and within 400 rpm of $1
near() { ./macfan | awk -v w="$1" '/^fan/ { n++; d=$3-w; if (d<0) d=-d; if (d>400 || !/manual/) bad=1 } END { exit !(n && !bad) }'; }

./macfan auto >/dev/null || { echo "cannot reset to auto"; exit 1; }

start 50;   sleep 15; near 5071; result $? "50 percent holds about 5070 rpm"
./macfan max >/dev/null 2>&1; [ $? != 0 ]; result $? "second instance refused"
kill -INT $pid;  sleep 4; released; result $? "Ctrl-C (SIGINT) returns to auto"

for sig in TERM HUP; do
  start max; sleep 6; kill -$sig $pid; sleep 4; released; result $? "SIG$sig returns to auto"
done

start max; sleep 8; near 7826; result $? "max reaches full speed"
kill -9 $pid; wait $pid 2>/dev/null; sleep 5; released; result $? "kill -9: guard returns to auto"

start max; sleep 6; ./macfan auto >/dev/null; sleep 2; released; result $? "'macfan auto' stops a running instance"

echo "... curve test: 40 s of CPU load, then 30 s of cooldown"
start curve 45 75
for _ in $(seq "$(sysctl -n hw.ncpu)"); do yes >/dev/null & load+=($!); done
sleep 40; kill "${load[@]}"; wait "${load[@]}" 2>/dev/null; load=()
sleep 30
sed 's/^/      /' "$log"
awk '/ C +set / { p=$4+0; if (!n++ || p<lo) lo=p; if (p>hi) hi=p } END { exit !(n>2 && hi-lo>=10) }' "$log"
result $? "curve speed changes with temperature"
kill -INT $pid; sleep 4; released; result $? "curve returns to auto"

if [ "$1" = --sleep ]; then
  echo "... sleeping now; press a key if it has not woken after a minute"
  start max; sleep 8
  pmset relative wake 45 >/dev/null; pmset sleepnow >/dev/null
  sleep 30   # this timer pauses while the Mac is asleep
  kill -0 $pid 2>/dev/null && near 7826; result $? "full speed restored after sleep/wake"
  pmset -g log | grep -E ' (Sleep|Wake)  ' | tail -2 | cut -c1-110
  kill -INT $pid; sleep 4; released; result $? "returns to auto after wake"
fi

echo; echo "failures: $fails"
exit $((fails > 0))
