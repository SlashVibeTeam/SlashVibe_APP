#!/bin/zsh
# Real-device loop: the product CDCTransport is stopped while snapshots are still going out and started
# again at once; counts the cycles whose handshake never completes after the reopen.
# Usage: cdc_reopen_hil.sh </dev/cu.usbmodem...> [cycles]
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
PORT="${1:?usage: cdc_reopen_hil.sh </dev/cu.usbmodem...> [cycles]}"
CYCLES="${2:-40}"
DERIVED_DATA_PATH="$ROOT_DIR/.build/xcode-derived-data"
TEST_TARGET='SlashVibeLogicTests'
TEST_ID="$TEST_TARGET/CDCReopenHandshakeHILTests/restartingWhileSnapshotsAreInFlightKeepsTheHandshakeAnswered()"

if [[ ! -c "$PORT" ]]; then
    echo "CDC port is not available: $PORT" >&2
    exit 1
fi
if [[ ! "$CYCLES" =~ '^[1-9][0-9]*$' ]]; then
    echo "cycles must be a positive integer: $CYCLES" >&2
    exit 1
fi
if lsof "$PORT" >/dev/null 2>&1; then
    echo "the CDC port already has an owner; quit SlashVibe or the serial terminal first: $PORT" >&2
    lsof "$PORT" >&2
    exit 1
fi

xcodebuild \
    -project "$ROOT_DIR/SlashVibe.xcodeproj" \
    -scheme "$TEST_TARGET" \
    -configuration Debug \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -destination 'platform=macOS' \
    -skipMacroValidation \
    -parallel-testing-enabled NO \
    -quiet \
    build-for-testing

XCTESTRUN_FILES=("$DERIVED_DATA_PATH"/Build/Products/${TEST_TARGET}_*.xctestrun(N))
if (( ${#XCTESTRUN_FILES[@]} != 1 )); then
    echo "expected exactly one .xctestrun, found ${#XCTESTRUN_FILES[@]}." >&2
    exit 1
fi

HIL_XCTESTRUN="$DERIVED_DATA_PATH/Build/Products/${TEST_TARGET}CDCReopen-$$.xctestrun"
trap 'rm -f "$HIL_XCTESTRUN"' EXIT
cp "${XCTESTRUN_FILES[1]}" "$HIL_XCTESTRUN"
plutil -replace "$TEST_TARGET.EnvironmentVariables.SLASHVIBE_CDC_REOPEN_HIL_PORT" -string "$PORT" "$HIL_XCTESTRUN"
plutil -replace "$TEST_TARGET.EnvironmentVariables.SLASHVIBE_CDC_REOPEN_HIL_CYCLES" -string "$CYCLES" "$HIL_XCTESTRUN"

INJECTED_PORT="$(plutil -extract "$TEST_TARGET.EnvironmentVariables.SLASHVIBE_CDC_REOPEN_HIL_PORT" raw -o - "$HIL_XCTESTRUN")"
if [[ "$INJECTED_PORT" != "$PORT" ]]; then
    echo "the HIL parameters were not written into the .xctestrun; refusing to run the test." >&2
    exit 1
fi

xcodebuild \
    -xctestrun "$HIL_XCTESTRUN" \
    -destination 'platform=macOS' \
    -parallel-testing-enabled NO \
    -only-testing:"$TEST_ID" \
    test-without-building 2>&1 | grep -E "HIL cycle|NOT READY|Expectation failed|Condition did not hold|passed after|failed after|TEST (SUCCEEDED|FAILED)"
