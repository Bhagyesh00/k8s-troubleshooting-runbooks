#!/usr/bin/env bash
# Disk report for a Kubernetes node. Run it ON the node (as root for full numbers).
# Shows: file system usage (df, inodes), the biggest folders under /var/lib,
# container images (crictl, if present), the size of the systemd journal and the biggest log files.
# Read only. It does not delete anything.
#
# Run on the node:        sudo ./disk-report.sh
# Run over ssh:           ssh node1 'sudo bash -s' < scripts/disk-report.sh
# Run in a kind node:     docker exec -i lab-control-plane bash -s < scripts/disk-report.sh
# Pass options with:      ... bash -s -- -n 5
set -euo pipefail

usage() {
  cat <<USAGE
Usage: $(basename "$0") [-n TOP] [-h]

Options:
  -n TOP   how many entries to show in each "biggest" list (default: 10)
  -h       show this help
USAGE
}

top=10
while getopts ":n:h" opt; do
  case "$opt" in
    n) top="$OPTARG" ;;
    h) usage; exit 0 ;;
    :) echo "Option -$OPTARG needs a value" >&2; usage >&2; exit 2 ;;
    *) echo "Unknown option -$OPTARG" >&2; usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

case "$top" in
  '' | *[!0-9]*) echo "TOP must be a whole number, got: $top" >&2; exit 2 ;;
esac
if [ "$top" -lt 1 ]; then
  echo "TOP must be at least 1" >&2
  exit 2
fi
if [ "$#" -ne 0 ]; then
  usage >&2
  exit 2
fi

section() {
  printf '\n== %s\n' "$1"
}

if [ "$(id -u)" -ne 0 ]; then
  echo "Note: not running as root, some folders cannot be read and sizes may be too low."
fi

section "Node: $(hostname)  ($(date -u +%Y-%m-%dT%H:%M:%SZ))"

section "File system usage (df -h)"
df -h -x tmpfs -x devtmpfs -x overlay 2>/dev/null || df -h
echo "-- paths the kubelet uses"
df -h / /var/lib/kubelet /var/lib/containerd 2>/dev/null || true

section "Inode usage (df -i), file systems above 0 percent"
df -i -x tmpfs -x devtmpfs -x overlay 2>/dev/null | awk 'NR == 1 || $5 != "0%"' || true

section "Biggest folders under /var/lib (top $top)"
if [ -d /var/lib ]; then
  du -xk --max-depth=2 /var/lib 2>/dev/null | sort -rn | head -n "$top" \
    | awk '{ printf "%8.1f MiB  %s\n", $1 / 1024, $2 }' || true
else
  echo "/var/lib not found"
fi

section "Container images (crictl)"
if command -v crictl >/dev/null 2>&1; then
  crictl images 2>&1 | head -n "$((top + 1))" || true
  echo "image count: $(( $(crictl images -q 2>/dev/null | wc -l) ))"
else
  echo "crictl not found, skipped"
fi

section "Systemd journal"
if command -v journalctl >/dev/null 2>&1; then
  journalctl --disk-usage 2>&1 || true
else
  echo "journalctl not found, skipped"
fi

section "Biggest files under /var/log, without /var/log/pods (top $top)"
if [ -d /var/log ]; then
  find /var/log -xdev -path /var/log/pods -prune -o -type f -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -n "$top" \
    | awk -F'\t' '{ printf "%8.1f MiB  %s\n", $1 / 1048576, $2 }' || true
else
  echo "/var/log not found"
fi

section "Biggest container log files (/var/log/pods, top $top)"
if [ -d /var/log/pods ]; then
  find /var/log/pods -xdev -type f -printf '%s\t%p\n' 2>/dev/null | sort -rn | head -n "$top" \
    | awk -F'\t' '{ printf "%8.1f MiB  %s\n", $1 / 1048576, $2 }' || true
else
  echo "/var/log/pods not found"
fi
