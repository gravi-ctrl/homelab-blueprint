#!/bin/bash
# @DESCRIPTION: Pauses or resumes automated GitOps deployments by managing the hold file with optional duration support.
# @FREQUENCY: On Demand
# @CAPABILITIES:
#   • Defaults to a 60‑minute hold when no argument is supplied
#   • Creates /tmp/gitops_hold containing the epoch timestamp when the hold expires
#   • Removes the hold file to immediately resume GitOps when argument is off
#   • Rejects non‑numeric arguments and displays a usage message

# gitops-hold-ctl.sh  [minutes | off]
HOLD=/tmp/gitops_hold
arg="${1:-60}"
case "$arg" in
  off) rm -f "$HOLD"; echo "▶️ GitOps resumed" ;;
  *[!0-9]*) echo "usage: /hold [minutes]  |  /resume"; exit 2 ;;
  *)
    m=$((10#$arg))
    echo $(( $(date +%s) + m * 60 )) > "$HOLD"
    echo "⏸️ GitOps held for ${m} min"
    ;;
esac
