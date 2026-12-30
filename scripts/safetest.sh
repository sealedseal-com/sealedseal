#!/bin/bash
# Memory and time guard for builds and tests: runs a command and kills its whole process tree
# above LIMIT_GB of resident memory or after LIMIT_MIN minutes.
# Each run has its own TMPDIR, which is removed here at the end, because a test that crashes or is killed cannot do it.
# Usage: scripts/safetest.sh <command...>   Exits with 137 when the command was killed.
LIMIT_GB=${LIMIT_GB:-8}
LIMIT_MIN=${LIMIT_MIN:-30}

# The process ID of the owner is in the name. The path is short and outside of folders synced with iCloud.
PREFIX=/private/tmp/sealedseal-run

remove() {
  # A test may have taken away the permission to write, or a process that is just ending still writes.
  rm -rf "$1" 2>/dev/null && return
  sleep 1
  chmod -R u+rwX "$1" 2>/dev/null
  rm -rf "$1" || echo "safetest: could not remove $1" >&2
}

# Directories of runs that were killed together with this script. One of a running safetest.sh is never touched; when
# it is not clear who has the process ID now, the directory waits for the next run.
for OLD in "$PREFIX".*; do
  [ -d "$OLD" ] && [ ! -L "$OLD" ] && [ -O "$OLD" ] || continue
  OWNER=${OLD#"$PREFIX".}
  OWNER=${OWNER%%.*}
  [[ "$OWNER" =~ ^[0-9]+$ ]] || continue
  if [ "$OWNER" -ne $$ ] && kill -0 "$OWNER" 2>/dev/null; then
    COMMAND=$(ps -o command= -p "$OWNER" 2>/dev/null)
    case "$COMMAND" in "" | *safetest.sh*) continue ;; esac
  fi
  remove "$OLD"
done

RUN=$(mktemp -d "$PREFIX.$$.XXXXXX") || exit 1
trap 'remove "$RUN"' EXIT
# Foundation ignores TMPDIR, so the tests take the directory from it themselves (FileManager.testDirectory).
export TMPDIR="$RUN/"

"$@" &
ROOT=$!
START=$(date +%s)

descendants() {
  echo "$1"
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do descendants "$child"; done
}

stop() {
  trap "" INT TERM HUP
  echo "safetest: killed, $1" >&2
  # Stopped first: a process that starts while the others are being killed would survive.
  local pids="" now
  while now=$(descendants "$ROOT") && [ "$now" != "$pids" ]; do
    pids=$now
    kill -STOP $pids 2>/dev/null
  done
  kill -9 $pids 2>/dev/null
  wait "$ROOT" 2>/dev/null
  exit "${2:-137}"
}
# A command in the background ignores Ctrl-C, so it is ended here.
trap 'stop "interrupted" 130' INT
trap 'stop "terminated" 143' TERM
trap 'stop "the terminal was closed" 129' HUP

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
# When only the command was killed, its test process goes on and would write to the removed directory.
if [ "$STATUS" -gt 128 ]; then
  for PID in ${PIDS//,/ }; do kill -9 "$PID" 2>/dev/null; done
fi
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
