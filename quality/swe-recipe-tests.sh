#!/bin/bash
set -euo pipefail
exec python3 /opt/quality/swe_recipe_runner.py "$1" "$2"
