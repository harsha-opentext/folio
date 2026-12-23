#!/bin/sh
# Convenience launcher: build (release) and run the Folio Mac renderer
# against the iOS app's Kokoro model directory.
# Extra arguments are forwarded and win over the default --model-dir,
# e.g. ./run.sh --port 8765 --name "Studio Mac"
set -eu
cd "$(dirname "$0")"
exec swift run -c release folio-renderer --model-dir ../Folio/Kokoro "$@"
