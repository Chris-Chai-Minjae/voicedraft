#!/bin/bash
set -euo pipefail
voice_draft_root="$(cd "$(dirname "$0")/.." && pwd)"
output_dir="$voice_draft_root/design/app-icon"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --output-dir)
            if [[ $# -lt 2 || -z "$2" ]]; then
                echo "error: --output-dir requires a non-empty path" >&2
                exit 2
            fi
            output_dir="$2"
            shift 2
            ;;
        *)
            echo "error: unknown option '$1' (supported: --output-dir <dir>)" >&2
            exit 2
            ;;
    esac
done

mkdir -p "$output_dir"
voice_draft_icon_temp="$(mktemp -d)"
trap 'rm -rf "$voice_draft_icon_temp"' EXIT
xcrun actool --compile "$voice_draft_icon_temp" \
    --platform macosx --minimum-deployment-target 14.0 \
    --app-icon VoiceDraft --standalone-icon-behavior all \
    --output-partial-info-plist "$voice_draft_icon_temp/partial.plist" \
    --output-format human-readable-text --warnings --errors \
    "$voice_draft_root/design/app-icon/VoiceDraft.icon"

for artifact in VoiceDraft.icns Assets.car; do
    src="$voice_draft_icon_temp/$artifact"
    dst="$output_dir/$artifact"
    if [[ ! -f "$dst" ]] || ! cmp -s "$src" "$dst"; then
        install -m 644 "$src" "$dst"
    fi
done
