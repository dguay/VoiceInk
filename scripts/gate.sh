#!/usr/bin/env bash
# The full gate: every check a change must pass. Fails if any group fails.
#
#   updater  the updater shell suites (scripts/test-updater.sh)
#   mac      the VoiceInkTests unit tests, built with the settings the fork updater tests with
#   android  the Android debug build, unit tests and lint
#
# The groups share no files or processes, so they run at the same time. Each one writes to its own
# log in build/gate and only its result is printed here, so their output never interleaves.
#
# Usage: scripts/gate.sh [--sequential]
#   --sequential  run the groups one after another, on a busy Mac or to compare timings

set -uo pipefail

# In the order they usually finish, because results are printed in this order.
readonly groups=(updater android mac)

sequential=false
case "${1:-}" in
    "") ;;
    --sequential) sequential=true ;;
    *) printf 'Usage: %s [--sequential]\n' "$0" >&2; exit 2 ;;
esac

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" && cd "$project_root" || exit 1
readonly gate_directory="$project_root/build/gate"
mkdir -p "$gate_directory" || exit 1

check_updater() {
    ./scripts/test-updater.sh
}

# Mirrors the test stage of VoiceInk/Resources/prepare-local-update.sh.
check_mac() {
    local identity signing_required=YES
    identity="$(git config --global --get voiceink.localCodesignIdentity 2>/dev/null)"
    identity="${identity:--}"
    [[ "$identity" == "-" ]] && signing_required=NO
    rm -rf "$gate_directory/mac.xcresult"
    # shellcheck disable=SC2016 # $(inherited) is expanded by Xcode.
    xcodebuild -project VoiceInk.xcodeproj -scheme VoiceInk -configuration Release \
        -derivedDataPath "$gate_directory/DerivedData" \
        -resultBundlePath "$gate_directory/mac.xcresult" \
        -xcconfig LocalBuild.xcconfig \
        -skipPackagePluginValidation -skipMacroValidation \
        "VOICEINK_LOCAL_CODESIGN_IDENTITY=$identity" \
        "CODE_SIGNING_REQUIRED=$signing_required" CODE_SIGNING_ALLOWED=YES DEVELOPMENT_TEAM= \
        "CODE_SIGN_ENTITLEMENTS=$project_root/VoiceInk/VoiceInk.local.entitlements" \
        'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LOCAL_BUILD' \
        VOICEINK_FORK_COMMIT=gate VOICEINK_UPSTREAM_COMMIT=gate VOICEINK_UPDATER_KIND=fork \
        ENABLE_TESTABILITY=YES -only-testing:VoiceInkTests test
}

check_android() {
    cd android || return 1
    # Gradle refuses to run when ANDROID_SDK_ROOT, the older name, points at another SDK.
    env -u ANDROID_SDK_ROOT \
        ANDROID_HOME="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}" \
        ./gradlew --no-daemon --console=plain assembleDebug testDebugUnitTest lintDebug
}

# The part of a failed group's log that explains the failure.
explain_failure() {
    local group="$1" log="$2" excerpt=""
    case "$group" in
        updater)
            # The whole output of each failed suite, then the runner's summary.
            excerpt="$(awk '
                /^==> / { suite = "" }
                { suite = suite $0 "\n" }
                /^FAIL / { printf "%s", suite; suite = "" }
                /^Updater tests:/' "$log")"
            ;;
        mac)
            # xcodebuild prints which tests failed, the result bundle also says why.
            excerpt="$(
                grep -E "(^|: )(fatal )?error: |' failed on '|Restarting after|^\*\* " "$log"
                xcrun xcresulttool get test-results summary --path "$gate_directory/mac.xcresult" 2>/dev/null \
                    | grep -E '"(failureText|testIdentifierString)" :'
            )"
            ;;
        android)
            # Compiler errors, each failed task or test with its details, then Gradle's own summary.
            excerpt="$(awk '
                /^FAILURE: / { summary = 1 }
                / FAILED$/ { details = 1; print; next }
                details && /^ / { print; next }
                { details = 0 }
                summary || /^e: |error: /' "$log")"
            ;;
    esac
    printf '%s\n' "${excerpt:-$(cat "$log")}" | tail -100
}

pids=()

start_group() {
    local group="$1"
    (
        "check_$group"
        status=$?
        printf '%s\n' "$SECONDS" > "$gate_directory/$group.finished"
        exit "$status"
    ) > "$gate_directory/$group.log" 2>&1 < /dev/null &
    pids+=("$!")
}

failed=()

finish_group() {
    local group="$1" started="$2" pid="$3"
    local log="$gate_directory/$group.log" status=0 finished
    wait "$pid" || status=$?
    finished="$(cat "$gate_directory/$group.finished" 2>/dev/null)" || finished=$SECONDS
    if (( status == 0 )); then
        printf 'PASS %-7s %4s s\n' "$group" "$((finished - started))"
        return
    fi
    failed+=("$group")
    printf 'FAIL %-7s %4s s (exit %s)\n' "$group" "$((finished - started))" "$status"
    explain_failure "$group" "$log" | sed 's/^/    /'
    printf '    Full log: %s\n' "$log"
}

stop_tree() {
    local child children
    children="$(pgrep -P "$1")"
    kill -TERM "$1" 2>/dev/null
    for child in $children; do stop_tree "$child"; done
}

# Background jobs ignore Ctrl-C, so stop them here.
interrupted() {
    trap - INT TERM HUP
    local pid
    for pid in ${pids[@]+"${pids[@]}"}; do stop_tree "$pid"; done
    wait
    printf 'Gate: interrupted.\n' >&2
    exit 130
}
trap interrupted INT TERM HUP

rm -f "$gate_directory"/*.finished
SECONDS=0
if [[ "$sequential" == true ]]; then
    printf 'Gate: running %s one after another...\n' "${groups[*]}"
    for index in "${!groups[@]}"; do
        started=$SECONDS
        start_group "${groups[$index]}"
        finish_group "${groups[$index]}" "$started" "${pids[$index]}"
    done
else
    printf 'Gate: running %s at the same time...\n' "${groups[*]}"
    for group in "${groups[@]}"; do start_group "$group"; done
    for index in "${!groups[@]}"; do finish_group "${groups[$index]}" 0 "${pids[$index]}"; done
fi

if (( ${#failed[@]} > 0 )); then
    printf 'Gate: FAILED in %s s: %s\n' "$SECONDS" "${failed[*]}" >&2
    exit 1
fi
printf 'Gate: passed in %s s.\n' "$SECONDS"
