#!/bin/bash
# Run a program with an Open3D window on a display that nobody uses.
#
# When the mapping is done the program closes its window, but Open3D's window loop then waits for one more X event
# before it returns. On a desktop any mouse movement is enough; under Xvfb none ever comes and the program hangs.
# This script moves the pointer every few seconds until the program ends.
"$@" &
pid=$!
x=100
while kill -0 "$pid" 2>/dev/null; do
    xdotool mousemove "$x" 100 2>/dev/null
    x=$((300 - x))
    sleep 3
done
wait "$pid"
