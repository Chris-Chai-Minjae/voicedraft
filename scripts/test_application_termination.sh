#!/bin/bash
# Portions adapted from Muesli-HQ/muesli (scripts/test_application_termination.sh @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c)
# Copyright (c) 2026 Pranav Hari
# Licensed under MIT — see THIRD_PARTY_NOTICES.md
# Modified for VoiceDraft: out-of-process probe executing the shipped VoiceDraftCore.ShutdownDeadline symbol.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

swift build --product VoiceDraftProbe >/dev/null
BIN_DIR="$(swift build --show-bin-path)"
"$BIN_DIR/VoiceDraftProbe" termination-probe
