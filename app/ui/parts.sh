#!/bin/bash
# Runs parts of the UI tests at the same time, each on a new simulator of its own.
#   app/ui/parts.sh <products> <results> <part> [<part>]
# <products> is the folder of `app/build.sh ui-build`. <results> gets one result bundle for each part.
# A part has the start of the IDs of its screens, as in "card.,demo.". In front of them, it can have one of these words:
#   rooms,   also the tests of the room of a notification
#   rest,    also all other tests, so a new test runs there
# A part often waits, so two simulators share a Mac of CI well. Nobody measured three.
set -euo pipefail
app=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 3 ] && [ $# -le 4 ] || { echo "usage: $0 <products> <results> <part> [<part>]" >&2; exit 2; }
products=$1 results=$2
shift 2
class=AgentSignUITests/GalleryUITests
# When one of these gets another name, it runs in "rest".
rooms=(testTheButtonsStayInTheRoom testTheButtonsStayInTheRoomInTheLargestSmallText testTheButtonsStayInTheRoomInLargeText
       testTheButtonsStayInTheRoomInTheLargestText)
for part in "$@"; do
  # Without a screen, the walk takes all of them.
  [[ "$part" =~ ^((rest|rooms),)?[a-z]+\.(,[a-z]+\.)*$ ]] || { echo "parts.sh: '$part' is not a part" >&2; exit 2; }
done
mkdir -p "$results"
# Else the log shows the faults of an earlier run.
rm -f "$results"/agent-sign-ui-*.{log,errors}

# shellcheck disable=SC2329 # "all" calls it by its name
boot() { "$app/ui/simulator.sh" "$1" >"$results/$1.boot.log" 2>&1; }
# shellcheck disable=SC2329
run() { # <simulator> <part>
  local t tests=() screens=$2
  case "$2" in
    rest,* | rooms,*) screens=${2#*,} ;;
  esac
  case "$2" in
    rest,*) for t in "${rooms[@]}"; do tests+=("-skip-testing:$class/$t"); done ;;
    rooms,*) for t in testEverySample "${rooms[@]}"; do tests+=("-only-testing:$class/$t"); done ;;
    *) tests=("-only-testing:$class/testEverySample") ;;
  esac
  AGENT_SIGN_SIMULATOR=$1 AGENT_SIGN_UI_RESULT=$results/$1.xcresult GALLERY_ONLY=$screens \
    "$app/build.sh" ui-test "$products" "${tests[@]}" >"$results/$1.log" 2>"$results/$1.errors"
}
# all <function>: runs it for each part at the same time. The result is 1 when one of them fails.
all() {
  local i=0 part pid pids=() failed=0
  for part in "${parts[@]}"; do
    i=$((i + 1))
    "$1" "agent-sign-ui-$i" "$part" &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  return "$failed"
}

parts=("$@")
status=0
all boot || status=1
cat "$results"/*.boot.log
[ "$status" = 0 ] || { echo "parts.sh: a simulator did not start" >&2; exit 1; }
echo "parts.sh: the simulators are ready after $SECONDS s"
all run || status=1
i=0
for part in "${parts[@]}"; do
  i=$((i + 1))
  echo "=== $part"
  tail -n 200 "$results/agent-sign-ui-$i.log"
done
# Last, so that it is at the end of the log: build.sh names each failed check there.
cat "$results"/*.errors >&2
echo "parts.sh: ended after $SECONDS s"
exit "$status"
