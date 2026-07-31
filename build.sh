#!/bin/bash
#
# Builds Transcript.app into dist/.
#
# `xcodebuild`, not `swift build`. mlx-swift's own README states that SwiftPM on
# the command line cannot compile the Metal shaders; the result links and runs
# but dies on first inference with "Failed to load the default metallib". Only
# xcodebuild produces mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib.
#
# Signing with a stable self-signed identity is the other half of the point.
# Screen Recording permission is keyed to the code signature, so an ad-hoc or
# unsigned build changes identity on every rebuild and macOS re-prompts each
# time.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
DERIVED="${ROOT}/.build/xcode"
PRODUCTS="${DERIVED}/Build/Products/Release"
APP="${ROOT}/dist/Transcript.app"
IDENTITY="${TRANSCRIPT_SIGNING_IDENTITY:-Transcript Signing}"

cd "${ROOT}"

# -skipPackagePluginValidation: mlx-swift ships a CudaBuild plugin.
# -skipMacroValidation: MLXHuggingFace ships the macros the translator needs.
# Both otherwise require interactive trust that a script cannot give.
xcodebuild build \
    -scheme Transcript \
    -destination 'platform=macOS' \
    -configuration Release \
    -derivedDataPath "${DERIVED}" \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    CODE_SIGNING_ALLOWED=NO

rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"

cp "${PRODUCTS}/Transcript" "${APP}/Contents/MacOS/Transcript"
cp "${ROOT}/Resources/Info.plist" "${APP}/Contents/Info.plist"

# Resource bundles the dependencies emit. mlx-swift_Cmlx carries the Metal
# shaders; without it the app launches and then fails on first inference rather
# than at startup, which is a much worse way to find out.
for bundle in "${PRODUCTS}"/*.bundle; do
    [ -e "${bundle}" ] && cp -R "${bundle}" "${APP}/Contents/Resources/"
done

if [ ! -e "${APP}/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" ]; then
    echo "ERROR: default.metallib is missing from the bundle."
    echo "Every GPU operation would fail at runtime. Check that the Metal"
    echo "Toolchain is installed: xcodebuild -downloadComponent MetalToolchain"
    exit 1
fi

if security find-identity -v -p codesigning | grep -q "${IDENTITY}"; then
    codesign --force --deep --sign "${IDENTITY}" "${APP}"
    echo "Signed with: ${IDENTITY}"
else
    echo "WARNING: signing identity '${IDENTITY}' not found."
    echo "Falling back to ad-hoc. macOS will re-ask for Screen Recording after"
    echo "every rebuild. Create the certificate once in Keychain Access:"
    echo "  Certificate Assistant > Create a Certificate"
    echo "  Name: ${IDENTITY}, Type: Code Signing, Self Signed Root"
    codesign --force --deep --sign - "${APP}"
fi

codesign --verify --verbose "${APP}"
echo "Built ${APP}"
