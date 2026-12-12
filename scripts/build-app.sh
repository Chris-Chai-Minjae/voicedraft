#!/bin/bash
# Portions adapted from Muesli-HQ/muesli (scripts/build_native_app.sh, scripts/verify_signed_cloud_entitlements.sh @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c)
# Copyright (c) 2026 Pranav Hari
# Licensed under MIT — see THIRD_PARTY_NOTICES.md
# Modified for VoiceDraft: isolated locked keychain signing, --options runtime --timestamp=none, and strict 2-key entitlement verification.

set -euo pipefail

ALLOW_ADHOC=0
for arg in "$@"; do
    case "$arg" in
        --allow-adhoc)
            ALLOW_ADHOC=1
            ;;
        *)
            echo "error: unknown option '$arg' (supported: --allow-adhoc)" >&2
            exit 2
            ;;
    esac
done

voice_draft_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$voice_draft_root"

SIGN_IDENTITY="${VOICEDRAFT_CODESIGN_IDENTITY:-VoiceDraft Local Dev}"
SIGN_KEYCHAIN="${VOICEDRAFT_CODESIGN_KEYCHAIN:-$HOME/Library/Keychains/voicedraft-codesign.keychain-db}"
ENTITLEMENTS_PATH="$voice_draft_root/scripts/VoiceDraft.entitlements"

LOCK_KEYCHAIN_ON_EXIT=""
cleanup() {
    if [[ -n "$LOCK_KEYCHAIN_ON_EXIT" ]]; then
        security lock-keychain "$LOCK_KEYCHAIN_ON_EXIT" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT INT TERM

if ! xcrun metal --version >/dev/null; then
    echo "error: install the Metal compiler with xcodebuild -downloadComponent MetalToolchain" >&2
    exit 1
fi
derived_data="$voice_draft_root/.build/xcodebuild"
xcodebuild -scheme VoiceDraft -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived_data" -onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation \
    ENABLE_CODE_COVERAGE=NO "LD_RUNPATH_SEARCH_PATHS=\$(inherited) @executable_path/../Frameworks" build
voice_draft_bin="$derived_data/Build/Products/Release"
voice_draft_app="$voice_draft_root/dist/VoiceDraft.app"
rm -rf "$voice_draft_app"
frameworks="$voice_draft_app/Contents/Frameworks"
mkdir -p "$voice_draft_app/Contents/MacOS" "$voice_draft_app/Contents/Resources" "$frameworks"
install -m 755 "$voice_draft_bin/VoiceDraft" "$voice_draft_app/Contents/MacOS/VoiceDraft"

while IFS= read -r -d '' voice_draft_bundle; do
    ditto "$voice_draft_bundle" "$voice_draft_app/Contents/Resources/$(basename "$voice_draft_bundle")"
done < <(find "$voice_draft_bin" -maxdepth 1 -type d -name '*.bundle' -print0)

# Cmlx searches beside the executable and in ../Resources/mlx-swift_Cmlx.bundle.
for library in "$voice_draft_bin"/*.metallib; do
    [[ -f "$library" ]] || continue
    install -m 644 "$library" "$voice_draft_app/Contents/MacOS/"
done
if ! find "$voice_draft_app" -type f -name '*.metallib' | grep -q .; then
    echo "error: missing Metal library in $voice_draft_app" >&2
    exit 1
fi

for library in "$voice_draft_bin"/{,PackageFrameworks/}*.{framework,dylib}; do
    [[ -e "$library" ]] || continue
    ditto "$library" "$frameworks/$(basename "$library")"
done
xcrun swift-stdlib-tool --copy --platform macosx --scan-executable "$voice_draft_app/Contents/MacOS/VoiceDraft" \
    --destination "$frameworks"

./scripts/build-icon.sh --output-dir "$voice_draft_app/Contents/Resources"
notices="$voice_draft_app/Contents/Resources/THIRD_PARTY_NOTICES.md"
install -m 644 "$voice_draft_root/THIRD_PARTY_NOTICES.md" "$notices"
if [[ ! -s "$notices" ]] || ! cmp -s "$voice_draft_root/THIRD_PARTY_NOTICES.md" "$notices"; then
    echo "error: missing or incomplete third-party notices in $voice_draft_app" >&2
    exit 1
fi
cp scripts/Info.plist "$voice_draft_app/Contents/Info.plist"


# The fixture self-check does not transcribe. Exercise the same Release Cmlx object
# and resource lookup from Contents/MacOS before signing, without fetching a model.
mlx_probe="$voice_draft_app/Contents/MacOS/MLXProbe"
printf '%s\n' '#include <mlx.h>' \
    'int main(void) {' \
    '    mlx_array x = mlx_array_new_float32(2), result = mlx_array_new();' \
    '    float value = 0;' \
    '    return mlx_add(&result, x, x, mlx_default_gpu_stream_new()) ||' \
    '           mlx_array_item_float32(&value, result) || value != 4;' \
    '}' | xcrun clang -arch arm64 -I"$derived_data/SourcePackages/checkouts/mlx-swift/Source/Cmlx/include" \
        -x c - -x none "$voice_draft_bin/Cmlx.o" -lc++ -framework Accelerate -framework Foundation -framework Metal \
        -o "$mlx_probe"
"$mlx_probe"
rm -f "$mlx_probe"
echo "MLX Metal probe passed"

sign_args=(--force --options runtime --timestamp=none)
USE_ISOLATED_KEYCHAIN=0

if [[ -f "$SIGN_KEYCHAIN" && ( "$ALLOW_ADHOC" -eq 0 || -t 0 || -n "${VOICEDRAFT_KEYCHAIN_PASSWORD:-}" ) ]] &&
    security find-identity -p codesigning "$SIGN_KEYCHAIN" 2>/dev/null | grep -Fq "\"$SIGN_IDENTITY\""; then
    USE_ISOLATED_KEYCHAIN=1
    if [[ -n "${VOICEDRAFT_KEYCHAIN_PASSWORD:-}" ]]; then
        security unlock-keychain -p "$VOICEDRAFT_KEYCHAIN_PASSWORD" "$SIGN_KEYCHAIN"
    else
        security unlock-keychain "$SIGN_KEYCHAIN"
    fi
    LOCK_KEYCHAIN_ON_EXIT="$SIGN_KEYCHAIN"
    sign_args+=(--keychain "$SIGN_KEYCHAIN" --sign "$SIGN_IDENTITY")
elif security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$SIGN_IDENTITY\""; then
    sign_args+=(--sign "$SIGN_IDENTITY")
elif [[ "$ALLOW_ADHOC" -eq 1 ]]; then
    echo "warning: using ad-hoc signing (--allow-adhoc); TCC grants will not persist across rebuilds" >&2
    sign_args+=(--sign -)
else
    echo "error: code signing identity '$SIGN_IDENTITY' not found." >&2
    echo "Run ./scripts/setup-local-cert.sh first, or pass --allow-adhoc for headless CI/QA builds." >&2
    exit 1
fi

while IFS= read -r -d '' nested_macho; do
    if file "$nested_macho" | grep -q "Mach-O"; then
        codesign "${sign_args[@]}" "$nested_macho"
    fi
done < <(find "$voice_draft_app/Contents" -mindepth 2 -type f \( -perm -111 -o -name '*.dylib' \) ! -path "$voice_draft_app/Contents/MacOS/VoiceDraft" -print0)

while IFS= read -r -d '' framework; do
    codesign "${sign_args[@]}" "$framework"
done < <(find "$frameworks" -depth -type d -name '*.framework' -print0)

codesign "${sign_args[@]}" --identifier local.voicedraft.macos --entitlements "$ENTITLEMENTS_PATH" "$voice_draft_app"

if [[ "$USE_ISOLATED_KEYCHAIN" -eq 1 ]]; then
    security lock-keychain "$SIGN_KEYCHAIN" >/dev/null 2>&1 || true
    LOCK_KEYCHAIN_ON_EXIT=""
fi

codesign --verify --strict --deep --verbose=2 "$voice_draft_app"
codesign_info="$(codesign -dvv "$voice_draft_app" 2>&1)"
echo "$codesign_info" | grep -Eq 'flags=.*\(.*runtime.*\)'

entitlement_dump="$(codesign -d --entitlements - --xml "$voice_draft_app" 2>/dev/null | plutil -convert xml1 -o - -)"
[[ "$(echo "$entitlement_dump" | grep -c '<key>')" -eq 2 ]]
[[ "$(echo "$entitlement_dump" | grep -c '<true/>')" -eq 2 ]]
echo "$entitlement_dump" | grep -Fq "<key>com.apple.security.device.audio-input</key>"
echo "$entitlement_dump" | grep -Fq "<key>com.apple.security.personal-information.calendars</key>"
if echo "$entitlement_dump" | grep -qE "disable-library-validation|automation\.apple-events|security\.network\."; then
    echo "error: forbidden entitlement present on $voice_draft_app" >&2
    exit 1
fi

"$voice_draft_app/Contents/MacOS/VoiceDraft" --qa-state ready --qa-self-check
printf 'Built and verified %s\n' "$voice_draft_app"
