#!/bin/bash
# Portions adapted from Starmel/OpenSuperWhisper (Scripts/manage_keyboard_layouts.sh @ c8e6fe79d6851078940f459ab7dbc8ee39e2a97d)
# Copyright (c) 2024 OpenSuperWhisper
# Licensed under MIT — see THIRD_PARTY_NOTICES.md
# Modified for VoiceDraft QA (EXP-03 only, never bundled): hardened with umask 077, mktemp -d, trap cleanup, and --dry-run.

set -euo pipefail
umask 077

DRY_RUN=0
ACTION="list"
TARGET_LAYOUT=""
SNAPSHOT_FILE=""

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        list|snapshot|switch|restore) ACTION="$arg" ;;
        *) TARGET_LAYOUT="$arg" ;;
    esac
done

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

SWIFT_SRC="$TMP_DIR/tis_helper.swift"
HELPER_BIN="$TMP_DIR/tis_helper"

cat > "$SWIFT_SRC" <<'EOF'
import Carbon
import Foundation

func currentSourceID() -> String {
    guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else {
        return ""
    }
    return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
}

func selectLayout(_ id: String) -> Int32 {
    let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
    guard let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource],
          let first = list.first else {
        fputs("Input source not found: \(id)\n", stderr)
        return 1
    }
    let status = TISSelectInputSource(first)
    if status != noErr {
        fputs("TISSelectInputSource failed: \(status)\n", stderr)
        return 1
    }
    return 0
}

let args = CommandLine.arguments
let cmd = args.count > 1 ? args[1] : "list"
switch cmd {
case "list":
    print("current=\(currentSourceID())")
    print("recommended=com.apple.inputmethod.Korean.2SetKorean,com.apple.keylayout.US,com.apple.keylayout.DVORAK-QWERTYCMD")
case "switch":
    guard args.count > 2 else { exit(2) }
    exit(selectLayout(args[2]))
default:
    print("current=\(currentSourceID())")
}
EOF

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "DRY_RUN action=$ACTION target=${TARGET_LAYOUT:-none} tmpdir=$TMP_DIR"
    exit 0
fi

swiftc -swift-version 6 "$SWIFT_SRC" -o "$HELPER_BIN"

case "$ACTION" in
    list)
        "$HELPER_BIN" list
        ;;
    snapshot)
        "$HELPER_BIN" list | head -n 1
        ;;
    switch)
        if [[ -z "$TARGET_LAYOUT" ]]; then
            echo "usage: $0 switch <input-source-id>" >&2
            exit 2
        fi
        "$HELPER_BIN" switch "$TARGET_LAYOUT"
        ;;
    restore)
        if [[ -n "$TARGET_LAYOUT" ]]; then
            "$HELPER_BIN" switch "$TARGET_LAYOUT"
        elif [[ -n "$SNAPSHOT_FILE" && -f "$SNAPSHOT_FILE" ]]; then
            saved="$(cat "$SNAPSHOT_FILE")"
            "$HELPER_BIN" switch "$saved"
        fi
        ;;
esac
