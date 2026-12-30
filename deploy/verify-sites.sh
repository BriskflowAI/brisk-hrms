#!/usr/bin/env bash
# Check the production sites over HTTPS with full certificate checks.
# Company sign-in (IAP) stands in front of HRMS, so an outside check only meets Google's page.
# When VM_NAME is set, as in the deploy workflow, the checks run on the VM over SSH instead.
# There, /etc/hosts sends the HRMS name to the local nginx. A person can also run this on the VM.
#
# Usage: verify-sites.sh [--flow-site <host>] <host> [<host>...]
#
# For each host: the home page answers, and /api/method/ping returns "pong".
# For the flow site: /flow answers, and the first script it links to also loads.
# A stale script link is the cause of "Invalid Request" on /flow after a deploy.
# A user can still need a hard reload to drop a cached copy; this script cannot check that.
#
# Environment: VERIFY_DEADLINE (UTC epoch); otherwise VERIFY_ATTEMPTS (20).
# VERIFY_DELAY defaults to 10 seconds. Deadline mode retries until its deadline.
# VM_NAME, GCP_ZONE and GCP_PROJECT_ID name the VM to run on.

set -euo pipefail

attempts="${VERIFY_ATTEMPTS:-20}"
delay="${VERIFY_DELAY:-10}"
deadline="${VERIFY_DEADLINE:-0}"
[[ "$deadline" =~ ^[0-9]+$ && "$delay" =~ ^[0-9]+$ && "$attempts" =~ ^[1-9][0-9]*$ ]] || exit 2

remaining() { printf '%s\n' "$((deadline - $(date +%s)))"; }

if [[ -n "${VM_NAME:-}" ]]; then
  printf -v cmd '%q ' env VERIFY_ATTEMPTS="$attempts" VERIFY_DELAY="$delay" VERIFY_DEADLINE="$deadline" bash -s -- "$@"
  (( deadline > 0 )) || deadline=$(($(date +%s) + 900))
  while true; do
    limit=$(($(remaining) + 15))
    (( limit > 0 )) || { echo "FAIL at readiness deadline: SSH to the VM"; exit 1; }
    rc=0
    timeout "$limit" gcloud compute ssh "$VM_NAME" --zone "$GCP_ZONE" --project "$GCP_PROJECT_ID" \
      --tunnel-through-iap --quiet --ssh-flag=-oConnectTimeout=20 --command "$cmd" < "$0" || rc=$?
    # 255 is a lost SSH connection, not a failed check. Try again while there is time.
    (( rc == 255 )) || exit "$rc"
    sleep "$delay"
  done
fi

flow_site=""
hosts=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --flow-site) flow_site="${2:?--flow-site needs a host}"; shift 2 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) hosts+=("$1"); shift ;;
  esac
done
[[ ${#hosts[@]} -gt 0 ]] || { echo "usage: $0 [--flow-site <host>] <host>..." >&2; exit 2; }

# shellcheck disable=SC2329 # called through the readiness callbacks
bounded_curl() {
  local max=20 left
  if (( deadline > 0 )); then
    left=$(remaining)
    (( left > 0 )) || return 1
    (( left >= max )) || max=$left
  fi
  curl --connect-timeout "$max" --max-time "$max" "$@"
}
retry() {
  local what="$1" n=1 wait_time left
  shift
  until "$@"; do
    wait_time=$delay
    if (( deadline > 0 )); then
      left=$(remaining)
      if (( left <= 0 )); then echo "FAIL at readiness deadline: $what"; return 1; fi
      (( left >= wait_time )) || wait_time=$left
    elif (( n >= attempts )); then echo "FAIL: $what"; return 1; fi
    n=$((n + 1)); sleep "$wait_time"
  done
  echo "ok: $what"
}

# shellcheck disable=SC2329  # called through retry
http_ok() { bounded_curl -fsS -o /dev/null "$1"; }
# shellcheck disable=SC2329
ping_ok() { bounded_curl -fsS "https://$1/api/method/ping" | grep pong >/dev/null; }

# shellcheck disable=SC2329
flow_ok() {
  local host="$1" redirect status loc assets asset
  redirect="$(bounded_curl -sS -o /dev/null -w '%{http_code} %{redirect_url}' "https://${host}/flow")" || return 1
  status="${redirect%% *}"
  loc="${redirect#* }"
  case "$status" in
    301|302|303|307|308) ;;
    *) echo "expected redirect on /flow, got HTTP ${status}"; return 1 ;;
  esac
  [[ "$loc" == *"/desk/briskrew-home"* ]] || { echo "unexpected /flow redirect target: ${loc}"; return 1; }
  bounded_curl -fsS -o /dev/null "https://${host}/assets/briskrew/css/briskrew-desk.css" || return 1
  assets="$(bounded_curl -fsS "https://${host}/assets/assets.json")" || return 1
  asset="$(jq -er '.["briskrew.home.island.js"] // empty' <<< "$assets")" || return 1
  [[ -n "$asset" ]] || { echo "briskrew.home.island.js missing from assets.json"; return 1; }
  case "$asset" in
    http*) ;;
    *) asset="https://${host}${asset}" ;;
  esac
  bounded_curl -fsS -o /dev/null "$asset"
}

status=0
for host in "${hosts[@]}"; do
  retry "${host} home page over HTTPS" http_ok "https://${host}/" || status=1
  retry "${host} /api/method/ping" ping_ok "$host" || status=1
done
if [[ -n "$flow_site" ]]; then
  retry "${flow_site} /flow and its script" flow_ok "$flow_site" || status=1
fi
exit "$status"
