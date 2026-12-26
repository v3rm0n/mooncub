#!/bin/bash
# Submit a Developer ID build, then package the stapled copy for Homebrew.
set -euo pipefail
cd "$(dirname "$0")"
app=dist/Mooncub.app
archive=Mooncub-macOS-arm64.zip
requirement='anchor apple generic and identifier "ee.enum.mooncub" and certificate leaf[subject.OU] = "RPKB885ZHH" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
codesign --verify --deep --strict -R="$requirement" "$app"
stage=$(mktemp -d "$PWD/.build/notary.XXXXXX")
trap 'rm -rf "$stage"' EXIT
if [[ -n "${NOTARY_SUBMISSION_ID:-}" ]]; then
    xcrun notarytool wait "$NOTARY_SUBMISSION_ID" "$@"
else
    ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/submit.zip"
    xcrun notarytool submit "$stage/submit.zip" --wait "$@"
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict -R="$requirement" "$app"
spctl --assess --type execute --verbose=2 "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$stage/$archive"
(cd "$stage" && shasum -a 256 "$archive" > SHA256SUMS.txt)
mv "$stage/$archive" "$stage/SHA256SUMS.txt" dist/
cat dist/SHA256SUMS.txt
