# Optional synchronous cleanup. Bare new-sim already watches its runner on macOS.
# Each runner owns a different session, even when sharing the same test root.
# Set P0_LITE_KEEP_SIMULATORS=1 only for debugging or a separate resume script.
_p0_fixture="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/p0_lite_fixtures.py"
_p0_python=${PY:?missing PY}
_p0_root=${R:?missing R}
P0_LITE_SESSION="$(uuidgen)" || exit 1
export P0_LITE_SESSION
_p0_finish() {
    local status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [[ ${P0_LITE_KEEP_SIMULATORS:-0} == 1 ]]; then
        echo "Keeping P0 Lite session $P0_LITE_SESSION for debugging" >&2
    elif ! "$_p0_python" -B "$_p0_fixture" cleanup-sims --root "$_p0_root"; then
        echo "P0 Lite cleanup incomplete: $P0_LITE_SESSION" >&2
        if [[ $status == 0 ]]; then status=1; fi
    fi
    exit "$status"
}
trap _p0_finish EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
