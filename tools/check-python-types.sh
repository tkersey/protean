#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
for platform in linux darwin; do
    uv tool run ty@1.0.0 check --no-progress --error-on-warning --python-platform "$platform" \
        --config-file ty.toml --project .
done
