#!/bin/bash
# Double-click to run the HiResPlayerTests unit-test suite on the iPhone Simulator.
SCRIPT="$(cd "$(dirname "$0")" && pwd)/run-tests.sh"
if [ ! -x "$SCRIPT" ]; then
    echo "Can't find run-tests.sh. Keep this file in the Tools folder."
    EXIT_CODE=1
else
    "$SCRIPT"
    EXIT_CODE=$?
fi
echo
echo "Log: ~/Library/Logs/HiResPlayer-tests.log"
read -n 1 -s -r -p "Press any key to close."
echo
exit "$EXIT_CODE"
