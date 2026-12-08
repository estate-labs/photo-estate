#!/bin/zsh
# Publish Photo Estate OTA IPA to https://home.iunknown.com/install/ via estate-kit's estate-ota-publish.
set -euo pipefail
exec estate-ota-publish --config "$(dirname "$0")/estate-ota.json" "$@"
