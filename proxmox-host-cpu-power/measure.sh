#!/bin/bash
# Measures the current CPU policy on a Proxmox host: package power, busy time, clock and sleep states
# from turbostat, timer interrupts per second, then request latency to a URL by gap between requests.
# Run on the host as root. Change the policy between runs and compare.
#
#   ./measure.sh https://192.168.1.136/ 300
set -euo pipefail
URL=${1:?usage: measure.sh URL [seconds]}
SECS=${2:-300}

loc() { awk '/^ *LOC:/{s=0; for(i=2;i<=NF;i++) if ($i ~ /^[0-9]+$/) s+=$i; print s}' /proc/interrupts; }
stats() { sort -n | awk -v n="$1" '{a[NR]=$1} END{printf "  %-22s median %5.1f  p95 %5.1f ms\n", n, a[int(NR*.5)]*1000, a[int(NR*.95)]*1000}'; }

echo "governor $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor)," \
     "EPP $(cat /sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference)," \
     "halt_poll_ns $(cat /sys/module/kvm/parameters/halt_poll_ns)"

a=$(loc)
# turbostat reads stdin: keep it away from whatever feeds this script
turbostat --quiet --show PkgWatt,CorWatt,Busy%,Bzy_MHz,CPU%c1,CPU%c6,CPU%c7,Pkg%pc2,Pkg%pc6 \
  --interval "$SECS" --num_iterations 1 </dev/null 2>&1 | head -2
b=$(loc)
echo "timer interrupts per second: $(( (b - a) / SECS ))"

echo "latency to $URL, 100 requests each:"
for gap in 0 0.01 0.05 0.2 1; do
  for i in $(seq 100); do
    curl -sk -o /dev/null -m 2 -w '%{time_total}\n' "$URL" </dev/null; sleep "$gap"
  done | stats "new connection, gap ${gap}s"
done
curl -sk -m 30 -w '%{time_total}\n' $(for i in $(seq 100); do echo "-o /dev/null $URL"; done) </dev/null \
  | awk 'NR > 1' | stats "one open connection"
