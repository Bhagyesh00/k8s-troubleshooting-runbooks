#!/usr/bin/env bash
# Show the days left on TLS certificates.
#  - Hosts: read with openssl s_client (host or host:port, port 443 by default).
#  - Secrets: with -n NAMESPACE, every kubernetes.io/tls Secret in that namespace.
# Exit code: 0 all fine, 1 at least one certificate is expired, under the threshold or cannot be read, 2 bad usage.
# Needs: openssl, GNU date (Linux, WSL, Git Bash), and kubectl for -n.
set -euo pipefail

usage() {
  cat <<USAGE
Usage: $(basename "$0") [-d DAYS] [-n NAMESPACE] [host[:port] ...]

Options:
  -d DAYS       warn when fewer than DAYS days are left (default: 30, or env WARN_DAYS)
  -n NAMESPACE  also check all kubernetes.io/tls Secrets in this namespace
  -h            show this help

Examples:
  $(basename "$0") example.com
  $(basename "$0") -d 14 example.com api.example.com:8443
  $(basename "$0") -n lab
USAGE
}

warn_days="${WARN_DAYS:-30}"
namespace=""

while getopts ":d:n:h" opt; do
  case "$opt" in
    d) warn_days="$OPTARG" ;;
    n) namespace="$OPTARG" ;;
    h) usage; exit 0 ;;
    :) echo "Option -$OPTARG needs a value" >&2; usage >&2; exit 2 ;;
    *) echo "Unknown option -$OPTARG" >&2; usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

case "$warn_days" in
  '' | *[!0-9]*) echo "DAYS must be a whole number, got: $warn_days" >&2; exit 2 ;;
esac

if [ "$#" -eq 0 ] && [ -z "$namespace" ]; then
  usage >&2
  exit 2
fi

status=0

# report NAME ENDDATE : print one line and set status when the certificate is close to expiry
report() {
  local name="$1" end_date="$2" end_epoch now_epoch days_left note=""
  if ! end_epoch=$(date -d "$end_date" +%s 2>/dev/null); then
    echo "ERROR  $name: cannot read the date '$end_date'"
    status=1
    return
  fi
  now_epoch=$(date +%s)
  if [ "$end_epoch" -le "$now_epoch" ]; then
    echo "EXPIRED $name: expired on $end_date"
    status=1
    return
  fi
  days_left=$(( (end_epoch - now_epoch) / 86400 ))
  if [ "$days_left" -lt 2 ]; then
    note=" [about $(( (end_epoch - now_epoch) / 3600 )) hours]"
  fi
  if [ "$days_left" -lt "$warn_days" ]; then
    echo "WARN   $name: $days_left days left$note (expires $end_date)"
    status=1
  else
    echo "OK     $name: $days_left days left$note (expires $end_date)"
  fi
}

for target in "$@"; do
  host="${target%%:*}"
  port=443
  if [ "$host" != "$target" ]; then
    port="${target#*:}"
  fi
  end_date=$(echo | openssl s_client -servername "$host" -connect "$host:$port" 2>/dev/null \
    | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2) || true
  if [ -z "$end_date" ]; then
    echo "ERROR  $target: could not read the certificate"
    status=1
    continue
  fi
  report "$target" "$end_date"
done

if [ -n "$namespace" ]; then
  if ! secrets=$(kubectl get secrets -n "$namespace" --field-selector type=kubernetes.io/tls \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); then
    echo "ERROR  secrets in namespace $namespace: kubectl failed"
    exit 1
  fi
  if [ -z "$secrets" ]; then
    echo "INFO   no kubernetes.io/tls secrets in namespace $namespace"
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    end_date=$(kubectl get secret "$name" -n "$namespace" -o jsonpath='{.data.tls\.crt}' \
      | base64 -d | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2) || true
    if [ -z "$end_date" ]; then
      echo "ERROR  secret/$namespace/$name: could not read tls.crt"
      status=1
      continue
    fi
    report "secret/$namespace/$name" "$end_date"
  done <<< "$secrets"
fi

exit "$status"
