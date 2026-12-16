#!/bin/sh
# Unit test for how healthcheck/check.sh decides that Mullvad is down.
# - One failed exit-IP lookup must not raise the alert: the lookup service
#   times out now and then while the tunnel carries traffic.
# - MULLVAD_FAIL_THRESHOLD failed lookups in a row raise it.
# - Seeing the VPS's own IP (traffic leaving outside the tunnel) raises it
#   at once.
# Run from repo root: sh healthcheck/test-mullvad-threshold.sh

set -u

PASS=0
FAIL=0
SRC="$(dirname "$0")/check.sh"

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

MULLVAD_FAIL_THRESHOLD=3
VPS_PUBLIC_IP="203.0.113.7"

load_function() {
    eval "$(awk '/^mullvad_state\(\)/,/^}/' "${SRC}")"
    if command -v mullvad_state >/dev/null 2>&1; then defined=yes; else defined=no; fi
    assert_eq "mullvad_state is defined in check.sh" "yes" "${defined}"
}

test_loop_uses_function() {
    if grep -q 'mullvad_status=\$(mullvad_state ' "${SRC}"; then used=yes; else used=no; fi
    assert_eq "check loop takes the status from mullvad_state" "yes" "${used}"
}

test_ip_present_is_up() {
    assert_eq "exit IP returned -> up" "up" "$(mullvad_state 198.51.100.4 0 up)"
}

test_one_failure_keeps_up() {
    assert_eq "1 failed lookup, was up -> still up" "up" "$(mullvad_state "" 1 up)"
}

test_two_failures_keep_up() {
    assert_eq "2 failed lookups, was up -> still up" "up" "$(mullvad_state "" 2 up)"
}

test_threshold_is_down() {
    assert_eq "3 failed lookups -> down" "down" "$(mullvad_state "" 3 up)"
}

test_failure_keeps_down() {
    assert_eq "1 failed lookup, was down -> still down" "down" "$(mullvad_state "" 1 down)"
}

test_failure_keeps_unknown() {
    assert_eq "1 failed lookup, state unknown -> still unknown" "unknown" "$(mullvad_state "" 1 unknown)"
}

test_vps_ip_is_down_at_once() {
    assert_eq "VPS's own IP seen -> down at once" "down" "$(mullvad_state 203.0.113.7 0 up)"
}

test_vps_ip_unset_is_up() {
    VPS_PUBLIC_IP=""
    assert_eq "VPS IP not configured, exit IP returned -> up" "up" "$(mullvad_state 203.0.113.7 0 up)"
    VPS_PUBLIC_IP="203.0.113.7"
}

load_function
for t in test_loop_uses_function test_ip_present_is_up test_one_failure_keeps_up test_two_failures_keep_up \
    test_threshold_is_down test_failure_keeps_down test_failure_keeps_unknown \
    test_vps_ip_is_down_at_once test_vps_ip_unset_is_up; do
    "${t}"
done

printf "\n%d passed, %d failed\n" "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
