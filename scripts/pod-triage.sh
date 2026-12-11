#!/usr/bin/env bash
# First look at a namespace: pods that are not Running or not Ready, restarts,
# the last state reason of each container, and the most recent Warning events.
# Read only. Exit code is 0 when the look worked (even if pods have problems), 2 on bad usage, 1 if kubectl fails.
# Needs: kubectl and awk. Same output as pod-triage.ps1.
set -euo pipefail

usage() {
  cat <<USAGE
Usage: $(basename "$0") [-e COUNT] NAMESPACE

Options:
  -e COUNT   number of recent Warning events to show (default: 10)
  -h         show this help

Example:
  $(basename "$0") lab
USAGE
}

events=10
while getopts ":e:h" opt; do
  case "$opt" in
    e) events="$OPTARG" ;;
    h) usage; exit 0 ;;
    :) echo "Option -$OPTARG needs a value" >&2; usage >&2; exit 2 ;;
    *) echo "Unknown option -$OPTARG" >&2; usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

case "$events" in
  '' | *[!0-9]*) echo "COUNT must be a whole number, got: $events" >&2; exit 2 ;;
esac
if [ "$#" -ne 1 ]; then
  usage >&2
  exit 2
fi
ns="$1"

command -v kubectl >/dev/null 2>&1 || { echo "kubectl not found in PATH" >&2; exit 1; }

# One line per pod, tab separated:
# name, phase, Ready condition, restart counts, waiting reasons, last terminated reasons
pods=$(kubectl get pods -n "$ns" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\t"}{.status.conditions[?(@.type=="Ready")].status}{"\t"}{.status.containerStatuses[*].restartCount}{"\t"}{.status.containerStatuses[*].state.waiting.reason}{"\t"}{.status.containerStatuses[*].lastState.terminated.reason}{"\n"}{end}')

total=$(printf '%s\n' "$pods" | awk -F'\t' 'NF > 0 { n++ } END { print n + 0 }')

echo "== Pods that are not Running, not Ready or have restarts (namespace: $ns)"
printf '%s\n' "$pods" | awk -F'\t' '
  function dash(v) { return (v == "" ? "-" : v) }
  NF == 0 { next }
  {
    restarts = 0
    n = split($4, r, " ")
    for (i = 1; i <= n; i++) restarts += r[i]
    ready = ($3 == "True" ? "yes" : "no")
    if ($2 == "Succeeded") next
    if ($2 == "Running" && ready == "yes" && restarts == 0) next
    gsub(/ /, ",", $5); gsub(/ /, ",", $6)
    rows++
    name[rows] = $1; phase[rows] = $2; rdy[rows] = ready
    rs[rows] = restarts; wait[rows] = dash($5); last[rows] = dash($6)
    if (length($1) > w) w = length($1)
  }
  END {
    if (rows == 0) { print "none"; exit }
    if (w < 4) w = 4
    fmt = "%-" w "s  %-10s  %-5s  %-8s  %-18s  %s\n"
    printf fmt, "NAME", "PHASE", "READY", "RESTARTS", "WAITING", "LAST-STATE"
    for (i = 1; i <= rows; i++) printf fmt, name[i], phase[i], rdy[i], rs[i], wait[i], last[i]
  }'
echo "pods in namespace: $total"
if [ "$total" -eq 0 ]; then
  echo "note: no pods found. Check the namespace name with: kubectl get namespaces" >&2
fi
echo
echo "== Recent Warning events (last $events)"
ev=$(kubectl get events -n "$ns" --field-selector type=Warning --sort-by=.lastTimestamp \
  -o jsonpath='{range .items[*]}{.lastTimestamp}{"\t"}{.involvedObject.kind}/{.involvedObject.name}{"\t"}{.reason}{"\t"}{.message}{"\n"}{end}')
if [ -z "$ev" ] || [ "$events" -eq 0 ]; then
  echo "none"
else
  printf '%s\n' "$ev" | tail -n "$events" | awk -F'\t' '{
    msg = $4
    if (length(msg) > 110) msg = substr(msg, 1, 107) "..."
    printf "%s  %s  %s  %s\n", $1, $2, $3, msg
  }'
fi
