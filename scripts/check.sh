#!/bin/bash
# Builds for debugging and release, runs every test and checks the project rules. Exits non-zero on any failure.
#
#   scripts/check.sh
#
# Taken from PhotonMail's scripts/check.sh at 5809047, like check.py, check_rules.py and test_rules.py.
#
# CHECK_TIMEOUT  seconds for the whole run (default 900)
# CHECK_JOBS     build jobs (default 2, to keep the owner's Mac usable)
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
exec python3 "$(dirname "$0")/check.py"
