# shellcheck shell=bash
# Starts and stops the mock collector (tool/mock-collector.mjs), with the
# app API on port 4319. Source this file after REPO is set to the root of
# the repository.
COLLECTOR_PID=
# start_collector <output dir>
start_collector() {
  mkdir -p "$1"
  node "$REPO/tool/mock-collector.mjs" --api-port 4319 --out "$1" > "$1/collector.log" 2>&1 &
  COLLECTOR_PID=$!
  for _ in $(seq 1 30); do
    curl -fsS http://localhost:4318/fixture/scenario > /dev/null 2>&1 && return 0
    sleep 1
  done
  echo "The mock collector did not start:"
  cat "$1/collector.log"
  return 1
}
stop_collector() {
  if [ -n "$COLLECTOR_PID" ]; then
    kill "$COLLECTOR_PID" 2> /dev/null || true
    wait "$COLLECTOR_PID" 2> /dev/null || true
    COLLECTOR_PID=
  fi
}
