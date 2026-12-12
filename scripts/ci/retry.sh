#!/usr/bin/env bash
# Runs a command again when it fails. Use it only for the steps that
# download dependencies (npm, pub, Homebrew): a package
# server that is slow or down for some minutes must not fail a run that
# takes an hour. Do not use it for a build or a check: a failure there
# is real, and a retry only makes the run longer.
#
# A build downloads its own dependencies (Gradle, CocoaPods), so it cannot
# be split from them. `retry_transient` (or `retry.sh --transient`) runs a
# build again only when its log shows a failed download (a 429 or 5xx
# answer, a timeout, a reset connection). Any other failure ends at once.
# RETRY_QUIET=1 keeps the log off the console: the live builds hold
# credentials in their log.
#
# Usage: retry.sh [--transient] <command> [args...]
# Or source this file and call retry, to retry a shell function.
# RETRY_ATTEMPTS (default 3) sets the number of attempts. RETRY_DELAY
# (default 30) sets the seconds before the second attempt; the wait
# doubles after each failure.
retry() {
  local attempts="${RETRY_ATTEMPTS:-3}" delay="${RETRY_DELAY:-30}" n=1 status
  until "$@"; do
    status=$?
    if [ "$n" -ge "$attempts" ]; then
      echo "::error::Failed $attempts times (exit $status): $*" >&2
      return "$status"
    fi
    # A warning, so a retry that then passes stays visible on the run.
    echo "::warning::Attempt $n of $attempts failed (exit $status): $*. Next attempt in ${delay}s." >&2
    sleep "$delay"
    n=$((n + 1))
    delay=$((delay * 2))
  done
}

# The log lines of a download that failed for a reason outside the build.
# They name the package tools (Gradle, CocoaPods) and not a general network
# error: a test or an app can print "timed out" or "Connection refused" for
# a real reason, and a retry would hide it.
TRANSIENT_PATTERN='Could not (GET|HEAD|download) |Received status code (429|5[0-9][0-9])|CDN: trunk URL|UnknownHostException'

# retry_transient <command> [args...]: like retry, but only for a command
# whose log has a line of TRANSIENT_PATTERN.
retry_transient() {
  local attempts="${RETRY_ATTEMPTS:-3}" delay="${RETRY_DELAY:-30}" n=1 status log
  log="$(mktemp)"
  while true; do
    if [ "${RETRY_QUIET:-0}" = 1 ]; then
      "$@" > "$log" 2>&1 && echo 0 > "$log.status" || echo $? > "$log.status"
    else
      { "$@" 2>&1 && echo 0 > "$log.status" || echo $? > "$log.status"; } | tee "$log"
    fi
    status="$(cat "$log.status")"
    if [ "$status" -eq 0 ]; then
      rm -f "$log" "$log.status"
      return 0
    fi
    if ! grep -E "$TRANSIENT_PATTERN" "$log" > /dev/null || [ "$n" -ge "$attempts" ]; then
      echo "::error::Failed after $n attempt(s) (exit $status): $*" >&2
      rm -f "$log" "$log.status"
      return "$status"
    fi
    echo "::warning::Attempt $n of $attempts failed on a download (exit $status): $*. Next attempt in ${delay}s." >&2
    rm -f "$log" "$log.status"
    log="$(mktemp)"
    sleep "$delay"
    n=$((n + 1))
    delay=$((delay * 2))
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  if [ "${1:-}" = "--transient" ]; then
    shift
    retry_transient "$@"
  else
    retry "$@"
  fi
fi
