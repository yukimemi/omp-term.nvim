#!/usr/bin/env bash
# Regenerate vhs/demo.gif with the `omp-term-vhs` image (see Dockerfile).
# From PowerShell: wsl --cd /mnt/c/.../omp-term.nvim/vhs -- bash regen.sh
#
# Needs OPENROUTER_API_KEY in the environment: omp's interactive login does
# not survive a one-shot container. Use a dedicated, low-limit key.
set -euo pipefail

TAPE="${1:-demo.tape}"
: "${OPENROUTER_API_KEY:?set OPENROUTER_API_KEY (dedicated OpenRouter key)}"

cd "$(dirname "$0")"
docker image inspect omp-term-vhs >/dev/null 2>&1 || docker build -t omp-term-vhs .

exec docker run --rm \
    -v "$PWD/..:/repo" \
    -e OPENROUTER_API_KEY \
    omp-term-vhs "$TAPE"
