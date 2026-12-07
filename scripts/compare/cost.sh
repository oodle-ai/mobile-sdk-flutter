#!/usr/bin/env bash
# Measures what each SDK costs the Fieldwork example: soak.sh runs with
# each provider of PROVIDERS (no SDK, Oodle and one reference SDK, by
# default), in turn, ROUNDS times, on the same device and with the same
# walks. Taking turns spreads the noise of the CI machine over all of
# them. The order turns each round (none, oodle, reference; then oodle,
# reference, none; ...), so no SDK always runs first in a round, on a
# device that changes speed as it warms up or after the work of the SDK
# before. Then cost.mjs writes the report, with one row per provider.
#
# The mock collector must run, and the app must be installed. Every
# provider runs the same build, so both SDKs are linked in each launch;
# only the chosen ones start. The report therefore leaves out app size.
#
# Both SDKs run with the settings that they ship with (SDK_SETTINGS
# shipped), not the fast uploads and debug log of the CI checks: the
# report is what an app pays.
#
# Usage: cost.sh android|ios <collector dir>
# Environment: REPLAY (on|off, default on), ROUNDS (default 6: a multiple
#   of the number of providers, so each runs in each place of a round as
#   often), MINUTES (default 0: run ROUNDS rounds. More than 0: ignore
#   ROUNDS, and run until each provider has had at least this many minutes
#   of launches, then complete the turn of the order), MAX_MINUTES (default
#   170: with MINUTES, start no round that would end after this time, so
#   the report is written before the job time limit), LAUNCHES per provider and round (default 10, as soak.sh), STEPS
#   (default 12), PROVIDERS (default "none oodle reference"; "none oodle
#   sentry" measures the second reference SDK; scripts/compare/run.sh sets
#   it from REFERENCE; "none sentry both-sentry" measures what Oodle adds
#   to an app that has it), STEPS, STEP_MS, ROWS and VITALS (soak.sh), SDK_SETTINGS (default shipped),
#   PROFILE (iOS, on|off, default on): after the rounds, PROFILE_LAUNCHES
#   (default 2) more launches of each provider with macOS `sample` on the
#   app, in <collector dir>/profile. ui-thread-profile.mjs adds what runs
#   on the thread that runs Dart to the report. These launches are not in the cost.
set -euo pipefail
PLATFORM="${1:?android|ios}"
OUT="${2:?collector dir}"
ROUNDS="${ROUNDS:-6}"
MINUTES="${MINUTES:-0}"
MAX_MINUTES="${MAX_MINUTES:-170}"
PROVIDERS="${PROVIDERS:-none oodle reference}"
HERE="$(cd "$(dirname "$0")" && pwd)"
export SDK_SETTINGS="${SDK_SETTINGS:-shipped}"

read -r -a providers <<< "$PROVIDERS"
. "$HERE/check-settings.sh"
check_providers "${providers[@]}"
check_load "${STEPS:-12}" "${STEP_MS:-800}" "${ROWS:-0}"
if [ "$MINUTES" -eq 0 ] && [ $((ROUNDS % ${#providers[@]})) -ne 0 ]; then
  echo "ROUNDS ($ROUNDS) is not a multiple of the ${#providers[@]} providers: some run first more often" >&2
fi
# True when the rounds that ran are sufficient.
done_after() {
  if [ "$MINUTES" -eq 0 ]; then
    [ "$1" -ge "$ROUNDS" ]
  else
    [ $(($1 % ${#providers[@]})) -eq 0 ] && [ "$SECONDS" -ge $((MINUTES * 60 * ${#providers[@]})) ]
  fi
}
SECONDS=0
round=0
round_seconds=0
cut=
until done_after "$round"; do
  if [ "$MINUTES" -gt 0 ] && [ "$round" -gt 0 ] && [ $((SECONDS + round_seconds)) -gt $((MAX_MINUTES * 60)) ]; then
    cut="**The run stopped after $round rounds** to end in $MAX_MINUTES minutes (MAX_MINUTES): a setup can have less than $MINUTES minutes of launches, and some ran first more often."
    echo "$cut" >&2
    break
  fi
  from=$SECONDS
  round=$((round + 1))
  for k in $(seq 0 $((${#providers[@]} - 1))); do
    provider=${providers[$(((round - 1 + k) % ${#providers[@]}))]}
    # The same seed for each provider in a round, a new one each round.
    PROVIDER="$provider" ROUND="$round" SEED=$((round * 1000)) \
      bash "$HERE/soak.sh" "$PLATFORM" "$OUT"
  done
  round_seconds=$((SECONDS - from))
done
node "$HERE/cost.mjs" --out "$OUT" --platform "$PLATFORM"
if [ -n "$cut" ]; then
  { echo; echo "$cut"; } >> "$OUT/cost.md"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then { echo; echo "$cut"; } >> "$GITHUB_STEP_SUMMARY"; fi
fi
if [ "$PLATFORM" = ios ] && [ "${PROFILE:-on}" = on ]; then
  mkdir -p "$OUT/profile"
  for provider in "${providers[@]}"; do
    PROVIDER="$provider" ROUND=profile SEED=9000 LAUNCHES="${PROFILE_LAUNCHES:-2}" \
      LAUNCHES_FILE="$OUT/profile/launches.ndjson" SAMPLE_DIR="$OUT/profile" \
      bash "$HERE/soak.sh" "$PLATFORM" "$OUT" || echo "profile of $provider failed" >&2
  done
  node "$HERE/ui-thread-profile.mjs" --dir "$OUT/profile" > "$OUT/profile/ui-thread.md"
  { echo; cat "$OUT/profile/ui-thread.md"; } >> "$OUT/cost.md"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$OUT/profile/ui-thread.md" >> "$GITHUB_STEP_SUMMARY"; fi
fi
