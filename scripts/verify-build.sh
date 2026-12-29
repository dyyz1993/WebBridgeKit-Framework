#!/bin/bash
set -euo pipefail

# Preserve the standalone build entry point used by existing callers.
exec bash "$(dirname "$0")/../run_tests.sh" build
