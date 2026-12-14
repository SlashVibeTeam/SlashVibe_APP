#!/bin/zsh

# Single-file length guard: every .swift file under Sources/ has a 400 effective-line trigger (same counting as the ZCode
# repo max-lines), with the Localization vocabulary tables exempt. A file above the trigger needs a recorded ceiling in
# FILE_BUDGETS; ceilings may move up or down in a reviewed change, and a file-length-exempt marker records the reason for
# readers (see check_file_length.py). Splitting or keeping the file is the change's decision, not the script's.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"

python3 "$ROOT_DIR/Scripts/checks/check_file_length.py" "$@"
