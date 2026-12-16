#!/usr/bin/env bash
# Usage: ./Scripts/testing/run_on_mac.sh user@mac [--cognito] [run_tests.sh arguments...]
# Requires SSH key access and rsync. The dedicated remote mirror is disposable.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ $# == 0 || $1 == --help ]]; then
    echo "Usage: $0 user@mac [--cognito] [run_tests.sh arguments...]"
    exit 0
fi
host=$1
shift
[[ $host =~ ^[a-zA-Z0-9_][a-zA-Z0-9_@.-]*$ ]] || { echo "Invalid SSH target" >&2; exit 2; }
mirror=Projects/SlashVibe/slashvibe_mac-verify
ssh_options=(-o BatchMode=yes)
runner="./Scripts/testing/run_tests.sh"
if [[ ${1:-} == --cognito ]]; then
    shift
    ssh_options+=(-o ExitOnForwardFailure=yes -R 127.0.0.1:3000:127.0.0.1:3000)
    runner="TEST_RUNNER_SLASHVIBE_TEST_COGNITO=1 $runner"
fi
for arg in "$@"; do
    printf -v quoted '%q' "$arg"
    runner+=" $quoted"
done

# A stable path retains DerivedData. Never mirror over a checkout or an unmarked directory.
ssh -o BatchMode=yes "$host" "dir=$mirror;"'set -e
    if [ ! -e "$dir" ]; then
        mkdir -p Projects/SlashVibe
        mkdir "$dir"
        touch "$dir/.slashvibe-test-mirror"
    fi
    test ! -L "$dir" && test -f "$dir/.slashvibe-test-mirror" && test ! -e "$dir/.git" ||
        { echo "Refusing to overwrite an existing project" >&2; exit 1; }'

snapshot=$(mktemp -d)
trap 'rm -rf "$snapshot"' EXIT
# Include uncommitted source files. Skip common secret files, ignored products and Git metadata.
git ls-files -z --cached --others --exclude-standard |
    while IFS= read -r -d '' file; do
        case "/$file" in
            */.env|*/.env.*|*.pem|*.p12|*.key|*.mobileprovision) continue ;;
        esac
        if [[ -f $file || -L $file ]]; then printf '%s\0' "$file"; fi
    done | rsync -a --from0 --files-from=- ./ "$snapshot/"
rsync -azc --delete --exclude='/.slashvibe-test-mirror' --exclude='/.build/' \
    -e 'ssh -o BatchMode=yes' "$snapshot/" "$host:$mirror/"
ssh "${ssh_options[@]}" "$host" "cd $mirror && $runner"
