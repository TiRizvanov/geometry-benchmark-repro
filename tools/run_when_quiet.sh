#!/bin/zsh
# Launch the publication matrix once the machine is quiet enough to measure on.
#
# Load average is part of the evidence: every observation records the one-minute
# average at its start, and a run made while unrelated work saturates the CPU is
# retained but never promoted, because contention slows the workflows unevenly
# and so distorts the ratios, not only the absolute times. This waits for a
# sustained quiet period instead of starting into whatever the machine happens
# to be doing.
#
# Usage: tools/run_when_quiet.sh <tag> [max-load] [quiet-minutes] [give-up-hours]
set -euo pipefail
cd "$(dirname "$0")/.."
tag=${1:?tag, e.g. outputs_package_release_9008_20260917}
max_load=${2:-3.0}
quiet_minutes=${3:-5}
give_up_hours=${4:-12}

log="outputs/${tag}_launcher.log"
mkdir -p outputs
say() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" | tee -a "$log"; }

load_now() { /usr/sbin/sysctl -n vm.loadavg | tr -d '{}' | awk '{print $1}'; }

say "waiting for a one-minute load average below $max_load, sustained $quiet_minutes min (giving up after $give_up_hours h)"
deadline=$(( $(date +%s) + give_up_hours * 3600 ))
quiet=0
while (( $(date +%s) < deadline )); do
  current=$(load_now)
  if (( $(echo "$current < $max_load" | bc -l) )); then
    quiet=$(( quiet + 1 ))
  else
    (( quiet > 0 )) && say "load $current interrupted the quiet period; restarting the count"
    quiet=0
  fi
  if (( quiet >= quiet_minutes )); then
    say "machine quiet (load $current); starting the matrix"
    exec caffeinate -dimsu ./benchmarks/run_release_matrix.sh "$tag"
  fi
  sleep 60
done
say "gave up after $give_up_hours h: the machine never went quiet, nothing was measured"
exit 1
