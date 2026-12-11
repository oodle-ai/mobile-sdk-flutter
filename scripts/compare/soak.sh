#!/usr/bin/env bash
# Starts the Fieldwork example LAUNCHES times with the soak scenario
# (example/lib/soak.dart): each start is a new session that walks
# the app at random from a seed. The mock collector must run, and the app
# must be installed on the running emulator or the booted simulator.
#
# Each launch ends in one of three ways, in turn:
#   background  the app goes to the background and stays there
#   return      the app goes to the background and comes back
#   kill        the app is ended without a background event, so the SDKs
#               send what they saved at the next start
# After the last launch, one more start lets the SDKs send what they
# saved. The app data is cleared first, so each run is complete in itself.
#
# Every launch with the same ROUND and SEED walks the same steps, with any
# PROVIDER, so the runs compare the SDKs on the same work. Each launch
# adds one line to <collector dir>/launches.ndjson, measured from outside
# the app (scripts/ci/device.sh). parity.mjs and cost.mjs read it.
#
# Usage: soak.sh android|ios <collector dir>
# Environment:
#   PROVIDER  none|oodle|reference|both|sentry|both-sentry (default both).
#             both is Oodle with the first reference SDK, both-sentry Oodle
#             with the second (example/lib/telemetry/sentry.dart).
#   REPLAY    on|off (default on)
#   LAUNCHES  number of launches (default 10)
#   SEED      seed of the first launch; launch n uses SEED+n (default 1)
#   STEPS     steps of each walk (default 12)
#   STEP_MS   mean wait before each step, in ms (default 800). More and
#             faster steps give a heavier load, slower ones a lighter one.
#   ROWS      extra list rows on each screen (default 0)
#   VITALS    on|off: the app measures its responsiveness (default off)
#   ROUND     a label for this run, in the scenario names (default 1)
#   ORDER     oodle-first|reference-first|alternate: which SDK starts first
#             with PROVIDER=both or both-sentry (default oodle-first).
#             reference-first starts the launch's reference SDK first.
#             alternate starts Oodle first on odd launches and the
#             reference SDK first on even ones: an app can start either
#             one first, and the SDK that starts second wraps the HTTP
#             client and the error handlers of the first.
#   FETCH     http|io|alternate: the HTTP client of the app's requests
#             (default http, package:http; io is a dart:io HttpClient,
#             example/lib/network.dart). alternate takes http on launches
#             1 and 2, io on 3 and 4, and so on:
#             with ORDER=alternate, each four launches have each order
#             with each fetch.
#   TAPS      on|off: CI taps two tabs in each launch (a tab, then Home),
#             with a real touch (tap_label in scripts/ci/device.sh), and
#             records the taps that it made (default on). The walk stops
#             at its middle step until the taps are done (the tap window,
#             example/lib/soak.dart), so a tap does not come while the walk
#             changes the screen.
#   SDK_SETTINGS  ci|shipped: the upload and log settings of both SDKs
#             (example/lib/config.dart, default ci)
#   REFERENCE_DEBUG  1 starts the reference SDKs with their debug logs, in the device log
#   WALK_MINUTES  each launch is one walk that goes on for this long, in
#             place of STEPS (default: off). It reads CPU and memory each
#             SERIES_S seconds (default 10) into <collector dir>/series.ndjson.
#             It has no taps and no last start to send what was saved.
#   LIVE      1: the app sends to the real servers (scripts/ci/build-example.sh),
#             so the last start only waits for the SDKs to send
#   LAUNCHES_FILE  where each launch adds its line (default
#             <collector dir>/launches.ndjson)
#   SAMPLE_DIR  iOS: samples the app with macOS `sample` during each walk
#             into <SAMPLE_DIR>/<scenario name>.txt, for
#             ui-thread-profile.mjs. The sampler slows the app, so do not
#             write these launches to the launches file of a cost run.
set -euo pipefail
PLATFORM="${1:?android|ios}"
OUT="${2:?collector dir}"
PROVIDER="${PROVIDER:-both}"
REPLAY="${REPLAY:-on}"
LAUNCHES="${LAUNCHES:-10}"
SEED="${SEED:-1}"
STEPS="${STEPS:-12}"
STEP_MS="${STEP_MS:-800}"
ROWS="${ROWS:-0}"
VITALS_JSON=$([ "${VITALS:-off}" = on ] && echo true || echo false)
ROUND="${ROUND:-1}"
ORDER="${ORDER:-oodle-first}"
FETCH="${FETCH:-http}"
TAPS="${TAPS:-on}"
# The positions of the elements to tap, found once for the run.
export TAP_POSITIONS="${TAP_POSITIONS:-$OUT/tap-positions.tsv}"
SDK_SETTINGS="${SDK_SETTINGS:-ci}"
COLLECTOR=http://localhost:4318
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/../ci/device.sh"

# A walk waits from 0.5 to 1.5 times STEP_MS before each step, after 3 s for the first
# view, and sends its last action 1 s after the last step. The rest is
# time to start.
LAUNCH_SECONDS=$((8 + (STEPS * STEP_MS * 3 / 2 + 999) / 1000))
WALK_MINUTES="${WALK_MINUTES:-}"
SERIES_S="${SERIES_S:-10}"
if [ -n "$WALK_MINUTES" ]; then
  LAUNCH_SECONDS=$((WALK_MINUTES * 60))
  # Two times the steps that fit in the time, so the walk does not end.
  STEPS=$((WALK_MINUTES * 60000 * 2 / STEP_MS))
  TAPS=off
fi
# With taps, the walk stops at its middle step (TAP_STEP, as in
# example/lib/soak.dart) until CI made them. After the taps, the launch
# runs for the steps from TAP_STEP to the end, the last action, the forced
# block and a margin.
TAP_STEP=$(((STEPS + 1) / 2))
AFTER_TAPS_SECONDS=$((4 + ((STEPS - TAP_STEP + 1) * STEP_MS * 3 / 2 + 999) / 1000))
# How long CI waits for the walk to stop for the taps.
TAP_WINDOW_WAIT=$((LAUNCH_SECONDS + 20))
PREFIX="$PROVIDER-$REPLAY-r$ROUND"
REPLAY_JSON=$([ "$REPLAY" = off ] && echo false || echo true)
DEBUG_JSON=$([ "${REFERENCE_DEBUG:-0}" = 1 ] && echo true || echo false)
LAUNCHES_FILE="${LAUNCHES_FILE:-$OUT/launches.ndjson}"
ENDS=(background return kill)

TAPS_JSON=$([ "$TAPS" = on ] && echo true || echo false)

# set_scenario <name> <seed> [order] [fetch]
set_scenario() {
  curl -fsS -X POST "$COLLECTOR/fixture/scenario" -d "$(printf \
    '{"name":"%s","provider":"%s","replay":%s,"seed":%d,"steps":%d,"debug":%s,"settings":"%s","order":"%s","fetch":"%s","taps":%s,"stepMs":%d,"rows":%d,"vitals":%s}' \
    "$1" "$PROVIDER" "$REPLAY_JSON" "$2" "$STEPS" "$DEBUG_JSON" "$SDK_SETTINGS" "${3:-oodle-first}" "${4:-http}" "$TAPS_JSON" "$STEP_MS" "$ROWS" "$VITALS_JSON")" > /dev/null
}

# The walk of launch <name> stopped for the taps (tool/mock-collector.mjs
# writes the request to fixture.ndjson). The grep reads all its input.
tap_window_open() { grep -F "\"kind\":\"tap-window\",\"scenario\":\"$1\"" "$OUT/fixture.ndjson" > /dev/null 2>&1; }
# Lets the walk of launch <name> go on.
close_tap_window() { curl -sS -X POST "$COLLECTOR/fixture/tap-window?name=$1" > /dev/null 2>&1 || true; }

# The process <pid> of the app still runs.
pid_alive() { [ -n "$1" ] && app_pid | tr ' ' '\n' | grep -x "$1" > /dev/null; }

# Sets cpu, threads and mem of the app process. A process that is gone
# gives empty values: without `|| true`, its measure stops the script.
measure() {
  cpu=$(cpu_ms "$pid" || true)
  threads=$(thread_cpu_json "$pid" || true)
  mem=$(mem_kb "$pid" || true)
}

# One reading of the running app, <t> seconds after its start. The CPU
# counters are totals since the process started: series.mjs takes the
# differences.
series_sample() {
  local cpu threads mem
  measure
  # The first sample with no CPU reading is named, so a process that ended
  # in the middle of a long walk is in the log.
  if [ -z "$cpu" ] && [ -z "${series_gone:-}" ]; then
    series_gone=1
    echo "$name: no reading of the app (pid ${pid:-none}) at $1 s: its process ended or is not found"
  fi
  printf '{"platform":"%s","provider":"%s","replay":"%s","name":"%s","t_s":%d,"cpu_ms":%s,"threads":%s,"mem_kb":%s}\n' \
    "$PLATFORM" "$PROVIDER" "$REPLAY" "$name" "$1" "${cpu:-null}" "${threads:-null}" "${mem:-null}" >> "$OUT/series.ndjson"
}

# The order of the SDKs in launch <n>.
order_of() {
  case "$ORDER" in
    alternate) [ $(($1 % 2)) -eq 1 ] && echo oodle-first || echo reference-first ;;
    *) echo "$ORDER" ;;
  esac
}

# The global fetch of the app in launch <n>.
fetch_of() {
  case "$FETCH" in
    alternate) [ $((($1 - 1) / 2 % 2)) -eq 0 ] && echo http || echo io ;;
    *) echo "$FETCH" ;;
  esac
}

# The host clock in ms: the clock of the mock collector, which runs on
# the same machine. GNU date has ms; macOS date does not.
if [ "$(date +%3N)" != "3N" ]; then
  now_ms() { date +%s%3N; }
else
  now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }
fi

# Sleeps until second <s> of the shell's clock ($SECONDS), so a slow tap
# does not make the launch longer.
sleep_until() {
  local d=$(($1 - SECONDS))
  if [ "$d" -gt 0 ]; then sleep "$d"; fi
}

# The tabs that CI taps: one of these, then Home.
TAP_TABS=(Orders Comms More)

# The number of walks of this run that ended and reached the collector,
# for each SDK that the provider runs. The lowest of them. The second
# reference SDK sends the last action of a walk only with a later event
# or in the replay, so its data cannot tell; FLUSH_WAIT gives it time.
walks_done() {
  local files=() n min=
  case "$PROVIDER" in
    oodle | both-sentry) files=("$OUT/events.ndjson") ;;
    reference) files=("$OUT/reference-events.ndjson") ;;
    both) files=("$OUT/events.ndjson" "$OUT/reference-events.ndjson") ;;
    none | sentry) echo "$LAUNCHES"; return ;;
  esac
  for f in "${files[@]}"; do
    n=$(grep -oF "soak:done:soak-$PREFIX-" "$f" 2> /dev/null | wc -l | tr -d ' ')
    if [ -z "$min" ] || [ "$n" -lt "$min" ]; then min=$n; fi
  done
  echo "$min"
}

echo "--- soak $PREFIX: $LAUNCHES launches of ${LAUNCH_SECONDS}s on $PLATFORM"
# Android finds the tabs with uiautomator, which fails while the screen
# moves, and the app's screens move all the time. So the positions are read
# once, in a start of the app with nothing that moves. The tabs stay there.
if [ "$TAPS" = on ] && [ "$PLATFORM" = android ] && [ ! -s "$TAP_POSITIONS" ]; then
  kill_app
  curl -fsS -X POST "$COLLECTOR/fixture/scenario" -d '{"name":"still","provider":"none","still":true}' > /dev/null
  start_app
  sleep 8
  tap_label Home || echo "The tabs were not found: the taps of this run will be missed."
  kill_app
fi
clear_app_data
for i in $(seq 1 "$LAUNCHES"); do
  name="soak-$PREFIX-$i"
  end=${ENDS[$(((i - 1) % ${#ENDS[@]}))]}
  order=$(order_of "$i")
  fetch=$(fetch_of "$i")
  # The app ends before the scenario is set, so the collector's time of the
  # set is the start of the launch (the start time in cost.mjs).
  kill_app
  set_scenario "$name" $((SEED + i)) "$order" "$fetch"
  start_app
  started=$SECONDS
  # When CI's frames reset ran (Android: dumpsys gfxinfo, which makes the
  # app's process do work while it starts), against the app's calls to
  # the collector. cost.mjs reports if it overlaps the start of the app.
  reset_from=$(now_ms)
  frames_reset
  reset_to=$(now_ms)
  pid=$(app_pid)
  sampler=
  if [ -n "${SAMPLE_DIR:-}" ] && [ "$PLATFORM" = ios ] && [ -n "$pid" ]; then
    mkdir -p "$SAMPLE_DIR"
    (sleep 2 && sample "$pid" $((LAUNCH_SECONDS - 4)) -file "$SAMPLE_DIR/$name.txt" > /dev/null 2>&1) &
    sampler=$!
  fi
  # The taps that reached an element, as a JSON list: what the app was
  # given, to check what each SDK reported.
  # A tap that the tool could not make is recorded too: parity.mjs fails
  # on it, so a broken tap tool does not pass as a run without taps.
  taps=
  missed=
  if [ "$TAPS" = on ]; then
    # The taps come while the walk waits, on a tab with its tab bar.
    window=no
    while [ $((SECONDS - started)) -lt "$TAP_WINDOW_WAIT" ]; do
      if tap_window_open "$name"; then window=yes; break; fi
      sleep 0.5
    done
    for label in "${TAP_TABS[$((i % ${#TAP_TABS[@]}))]}" Home; do
      if [ "$window" = yes ] && tap_label "$label"; then taps="$taps\"$label\","; else missed="$missed\"$label\","; fi
      # Time for the app to show the tab of the tap.
      sleep 1
    done
    close_tap_window "$name"
    end_at=$((SECONDS + AFTER_TAPS_SECONDS))
    if [ "$end_at" -lt $((started + LAUNCH_SECONDS)) ]; then end_at=$((started + LAUNCH_SECONDS)); fi
    sleep_until "$end_at"
  else
    series_gone=
    if [ -n "$WALK_MINUTES" ]; then
      at=$((SECONDS - started + SERIES_S))
      while [ "$at" -le "$LAUNCH_SECONDS" ]; do
        sleep_until $((started + at))
        series_sample $((SECONDS - started))
        at=$((at + SERIES_S))
      done
    fi
    sleep_until $((started + LAUNCH_SECONDS))
  fi
  if [ -n "$sampler" ]; then wait "$sampler" || true; fi
  # A killed app is measured before the kill. The other ends are measured
  # after the background, so the work that the SDKs do on the way to the
  # background counts. A process that ended (a crash) has no measures:
  # each one is empty, and the launch records that the app ended.
  case "$end" in
    kill)
      ;;
    background | return)
      background_app
      sleep 10
      if [ "$end" = return ]; then
        foreground_app
        sleep 5
      fi
      ;;
  esac
  ended=false
  pid_alive "$pid" || ended=true
  measure
  frames=$(frames_json || true)
  if [ "$ended" = true ]; then cpu= threads= mem=; fi
  if [ "$end" = kill ]; then kill_app; fi
  printf '{"platform":"%s","provider":"%s","replay":"%s","settings":"%s","order":"%s","fetch":"%s","taps":[%s],"taps_missed":[%s],"frames_reset_ms":[%s,%s],"round":"%s","launch":%d,"name":"%s","seed":%d,"end":"%s","start_ms":%s,"cpu_ms":%s,"threads":%s,"mem_kb":%s,"frames":%s,"app_ended":%s,"vitals_on":%s}\n' \
    "$PLATFORM" "$PROVIDER" "$REPLAY" "$SDK_SETTINGS" "$order" "$fetch" "${taps%,}" "${missed%,}" "$reset_from" "$reset_to" "$ROUND" "$i" "$name" $((SEED + i)) "$end" \
    "${START_MS:-null}" "${cpu:-null}" "${threads:-null}" "${mem:-null}" "${frames:-null}" "$ended" "$VITALS_JSON" >> "$LAUNCHES_FILE"
  echo "$name: $order, fetch $fetch, taps [${taps%,}]${missed:+, not made [${missed%,}]}, end $end, start ${START_MS:--} ms, cpu ${cpu:--} ms ${threads:-}, mem ${mem:--} KB$([ "$ended" = true ] && echo ', the app ended before the measures')"
done

# One more start sends what the SDKs saved: the last launch, or one whose
# send did not finish. Its scenario is not a soak walk.
if [ -z "$WALK_MINUTES" ]; then
  set_scenario "flush-$PREFIX" "$SEED"
  start_app
  # The second reference SDK sends what it saved on disk at start, and
  # walks_done() cannot see when it is done: the flush start runs at least
  # this long with it.
  case "$PROVIDER" in
    sentry | both-sentry) sleep "${FLUSH_WAIT:-20}" ;;
  esac
  if [ "${LIVE:-0}" = 1 ]; then
    # The mock collector gets no upload, so it cannot tell when they are done.
    [ "$PROVIDER" = none ] || sleep 45
  else
    for _ in $(seq 1 90); do
      [ "$(walks_done)" -ge "$LAUNCHES" ] && break
      sleep 1
    done
    echo "walks that reached the collector: $(walks_done) of $LAUNCHES"
  fi
fi
kill_app
curl -fsS -X POST "$COLLECTOR/fixture/scenario" -d '{"name":"none"}' > /dev/null
