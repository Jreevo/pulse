#!/bin/bash
# Measures Pulse's average CPU (% of one core), macOS energy impact (Activity Monitor's number) and
# memory footprint over N seconds.
# Usage: scripts/measure.sh [seconds]
set -euo pipefail
secs=${1:-60}
pid=$(pgrep -x Pulse) || { echo "Pulse not running"; exit 1; }
cpu_secs() { ps -o time= -p "$pid" | awk -F'[:.]' '{ if (NF==3) print $1*60+$2+$3/100; else print $1*3600+$2*60+$3+$4/100 }'; }
a=$(cpu_secs)
# top's second sample averages over the interval.
power=$(top -l 2 -s "$secs" -pid "$pid" -stats power | tail -1 | tr -d ' ')
b=$(cpu_secs)
fp=$(footprint -p "$pid" 2>/dev/null | awk '/Footprint:/ { for (i = 1; i < NF; i++) if ($i == "Footprint:") { print $(i+1), $(i+2); exit } }')
awk -v a="$a" -v b="$b" -v s="$secs" -v p="$power" -v fp="$fp" \
  'BEGIN { printf "CPU %.2f%% of one core | energy impact %s | memory %s\n", (b-a)/s*100, p, fp }'
