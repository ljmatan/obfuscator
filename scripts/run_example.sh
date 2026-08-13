#!/bin/bash

# Runs the obfuscator against the bundled example project.
#
# The `--clear` argument keeps `lib/src` readable, which demonstrates how a single
# package can be delivered with part of its sources obfuscated and part of them
# left as written.

set -euo pipefail

# Define script and project directory locations.
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" &> /dev/null && pwd -P)
PROJECT_DIR=$(cd "$SCRIPT_DIR/.." && pwd -P)

dart run "$PROJECT_DIR/bin/obfuscator.dart" \
  --src="$PROJECT_DIR/example" \
  --out="$PROJECT_DIR/out/example" \
  --pub="publicApi" \
  --clear="example/lib/src" \
  --seed=1
