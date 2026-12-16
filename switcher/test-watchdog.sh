#!/bin/sh
# Unit test for the namespace watchdog in switcher/switcher.sh.
# The watchdog must recreate the gluetun-namespace containers when
# - a dependent points at another container ID (gluetun was recreated), or
# - a running dependent started before gluetun's last start (gluetun was
#   restarted: same container ID, new network namespace).
# docker, compose, log and ntfy_reply are replaced by fakes; nothing is run.
# Run from repo root: sh switcher/test-watchdog.sh

set -u

PASS=0
FAIL=0
SRC="$(dirname "$0")/switcher.sh"

assert_eq() {
    desc="$1"; expected="$2"; actual="$3"
    if [ "${expected}" = "${actual}" ]; then
        PASS=$((PASS + 1))
        printf "  PASS  %s\n" "${desc}"
    else
        FAIL=$((FAIL + 1))
        printf "  FAIL  %s (expected '%s', got '%s')\n" "${desc}" "${expected}" "${actual}"
    fi
}

GLUETUN_CONTAINER="gluetun"
GLUETUN_DEPENDENTS="ntfy healthcheck route-init tailscale vpn-bot"

log() {
    case "$*" in
        *"heal complete"*) HEALED=yes ;;
    esac
}
ntfy_reply() { :; }
compose() { :; }

# Fake `docker inspect --format=<fmt> <name>`, driven by the variables that
# reset_state sets.
docker() {
    fmt="$2"; name="$3"
    case "${fmt}" in
        *NetworkMode*)
            if [ "${name}" = "${OTHER_ID_SVC}" ]; then echo "container:dead000"; else echo "container:${GLUETUN_ID}"; fi ;;
        *Running*)
            if [ "${name}" = "${STOPPED_SVC}" ]; then echo ""
            elif [ "${name}" = "${OLD_START_SVC}" ]; then echo "2026-01-01T10:00:00.5Z"
            else echo "2026-01-01T12:00:30.123456789Z"; fi ;;
        *StartedAt*) echo "${GLUETUN_STARTED}" ;;
        *.Id*) echo "${GLUETUN_ID}" ;;
    esac
}

reset_state() {
    HEALED=no
    GLUETUN_ID="abc123"
    GLUETUN_STARTED="2026-01-01T12:00:00.987654321Z"
    OTHER_ID_SVC=""
    OLD_START_SVC=""
    STOPPED_SVC=""
}

load_functions() {
    eval "$(awk '/^started_before_gluetun\(\)/,/^}/' "${SRC}")"
    eval "$(awk '/^check_namespace_desync\(\)/,/^}/' "${SRC}")"
    for fn in started_before_gluetun check_namespace_desync; do
        if command -v "${fn}" >/dev/null 2>&1; then defined=yes; else defined=no; fi
        assert_eq "${fn} is defined in switcher.sh" "yes" "${defined}"
    done
}

test_in_sync_does_not_heal() {
    reset_state
    check_namespace_desync
    assert_eq "all dependents current -> no heal" "no" "${HEALED}"
}

test_other_container_id_heals() {
    reset_state
    OTHER_ID_SVC="tailscale"
    check_namespace_desync
    assert_eq "dependent points at another container ID -> heal" "yes" "${HEALED}"
}

test_gluetun_restart_heals() {
    reset_state
    OLD_START_SVC="tailscale"
    check_namespace_desync
    assert_eq "dependent started before gluetun's last start -> heal" "yes" "${HEALED}"
}

test_stopped_dependent_does_not_heal() {
    reset_state
    STOPPED_SVC="route-init"
    check_namespace_desync
    assert_eq "stopped dependent with current ID -> no heal" "no" "${HEALED}"
}

test_gluetun_missing_does_not_heal() {
    reset_state
    GLUETUN_ID=""
    OLD_START_SVC="tailscale"
    check_namespace_desync
    assert_eq "gluetun container missing -> no heal" "no" "${HEALED}"
}

test_same_second_is_not_stale() {
    if started_before_gluetun "2026-01-01T12:00:00.9Z" "2026-01-01T12:00:00.123456789Z"; then r=stale; else r=current; fi
    assert_eq "start within the same second -> current" "current" "${r}"
}

test_empty_time_is_not_stale() {
    if started_before_gluetun "" "2026-01-01T12:00:00Z"; then r=stale; else r=current; fi
    assert_eq "unknown gluetun start time -> current" "current" "${r}"
}

load_functions
for t in test_in_sync_does_not_heal test_other_container_id_heals test_gluetun_restart_heals \
    test_stopped_dependent_does_not_heal test_gluetun_missing_does_not_heal \
    test_same_second_is_not_stale test_empty_time_is_not_stale; do
    "${t}"
done

printf "\n%d passed, %d failed\n" "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
