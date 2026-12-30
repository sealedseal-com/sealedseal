#!/bin/bash
# Memory and time guard for builds and tests: runs a command and kills its whole process tree
# above LIMIT_GB of resident memory or after LIMIT_MIN minutes.
# Usage: scripts/safetest.sh <command...>   Exits with 137 when the command was killed.
LIMIT_GB=${LIMIT_GB:-8}
LIMIT_MIN=${LIMIT_MIN:-30}

"$@" &
ROOT=$!
START=$(date +%s)

descendants() {
  echo "$1"
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do descendants "$child"; done
}

stop() {
  echo "safetest: killed, $1" >&2
  local pid
  for pid in $(descendants "$ROOT"); do kill -9 "$pid" 2>/dev/null; done
  wait "$ROOT" 2>/dev/null
  exit 137
}

while kill -0 "$ROOT" 2>/dev/null; do
  PIDS=$(descendants "$ROOT" | paste -sd, -)
  KB=$(ps -o rss= -p "$PIDS" 2>/dev/null | awk '{s+=$1} END {print s+0}')
  [ "$KB" -gt $((LIMIT_GB * 1024 * 1024)) ] && stop "memory $((KB / 1024)) MB is over ${LIMIT_GB} GB"
  [ $(($(date +%s) - START)) -gt $((LIMIT_MIN * 60)) ] && stop "over ${LIMIT_MIN} min"
  sleep 1
done
wait "$ROOT"
STATUS=$?
[ "$STATUS" -eq 0 ] && exit 0
echo "safetest: exit status $STATUS" >&2
# "swift test" ends with 1 and does not say that the test process was killed. The system kills a process that it takes
# for suspended during a coordinated read and leaves no crash report, only this trace.
if [ "$1 $2" = "swift test" ]; then
  KILLED=$(/usr/bin/log show --last 2m --style compact --predicate \
    "process == \"filecoordinationd\" AND eventMessage CONTAINS \"observed suspension of client\"" 2>/dev/null |
    grep -oE "client with [0-9]+" | grep -oE "[0-9]+" | sort -u | paste -sd" " -)
  [ -n "$KILLED" ] && echo "safetest: in the last 2 minutes the system took these processes for suspended during" \
    "a coordinated file access and probably killed them: $KILLED" >&2
fi
exit "$STATUS"
