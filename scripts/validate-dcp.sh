#!/usr/bin/env bash
#
# validate-dcp.sh — check an AlphaSub-authored DCP with ClairMeta (the
# open-source DCP validator that mirrors what cinema servers enforce).
#
# Usage: bash scripts/validate-dcp.sh /path/to/DCP-folder
#
# ClairMeta (BSD-3-Clause Python) is invoked as a subprocess (never linked).
# Install: pip3 install clairmeta
# Exits 0 when valid (or when ClairMeta is not installed — the check is
# advisory), 1 on validation errors.
set -euo pipefail

DCP="${1:?usage: validate-dcp.sh <dcp-folder>}"

if ! python3 -c "import clairmeta" 2>/dev/null; then
    echo "ClairMeta not installed (pip3 install clairmeta) — skipping validation."
    exit 0
fi

python3 -m clairmeta.cli check -type dcp "$DCP"
