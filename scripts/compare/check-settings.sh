# Sourced by run.sh and cost.sh. It stops a run that would measure
# something other than what its settings say: the app replaces a provider
# or a number that it does not accept with its default.

# check_providers <name>...
check_providers() {
  local p
  for p in "$@"; do
    case "$p" in
      none | oodle | reference | both | sentry | both-sentry) ;;
      *)
        echo "Unknown provider '$p': use none, oodle, reference, both, sentry or both-sentry" >&2
        return 1
        ;;
    esac
  done
}

# check_load <steps> <step ms> <rows>
check_load() {
  if ! [[ "$1" =~ ^[1-9][0-9]*$ && "$2" =~ ^[1-9][0-9]*$ && "$3" =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo "Bad load (steps '$1', step ms '$2', rows '$3'): steps and step ms are 1 or more, rows is 0 or more" >&2
    return 1
  fi
}
