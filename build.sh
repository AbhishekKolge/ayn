#!/bin/bash
#
# Builds Ayn.app into dist/.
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
APP="${ROOT}/dist/Ayn.app"
IDENTITY="${AYN_SIGNING_IDENTITY:-Ayn Signing}"

cd "${ROOT}"

# -skipPackagePluginValidation: mlx-swift ships a CudaBuild plugin.
# -skipMacroValidation: MLXHuggingFace ships the macros the translator needs.
# Both otherwise require interactive trust that a script cannot give.
#
# ENABLE_CODE_COVERAGE=NO because the scheme xcodebuild generates for a package
# turns it on, which put -profile-generate on the Release compile of Ayn: every
# basic block counted at runtime, and a default.profraw dropped next to the
# working directory on exit. Neither belongs in the binary being timed.
xcodebuild build \
    -scheme Ayn \
    -destination 'platform=macOS' \
    -configuration Release \
    -derivedDataPath "${DERIVED}" \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    ENABLE_CODE_COVERAGE=NO \
    CODE_SIGNING_ALLOWED=NO

rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"

cp "${PRODUCTS}/Ayn" "${APP}/Contents/MacOS/Ayn"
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
