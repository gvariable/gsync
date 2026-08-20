#!/bin/sh
# Populate vendor/ with official age binaries, so machines that cannot reach
# the release CDN can still bootstrap from a git clone of this repo.
#
# Run this from a machine WITH internet access, then commit the result.
# Verify what you are committing: the checksums land in vendor/SHA256SUMS.

set -eu
VERSION="${AGE_VERSION:-v1.3.1}"
cd "$(dirname "$0")"

for plat in linux-amd64 linux-arm64 darwin-amd64 darwin-arm64; do
    url="https://github.com/FiloSottile/age/releases/download/$VERSION/age-$VERSION-$plat.tar.gz"
    printf 'fetching %s\n' "$url"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    if ! curl -fsSL "$url" -o "$tmp/a.tgz"; then
        printf '  skipped (not available)\n'
        continue
    fi
    tar -C "$tmp" -xzf "$tmp/a.tgz"
    cp "$tmp/age/age" "age-$plat"
    cp "$tmp/age/age-keygen" "age-keygen-$plat"
    chmod +x "age-$plat" "age-keygen-$plat"
    rm -rf "$tmp"; trap - EXIT
done

if command -v sha256sum >/dev/null 2>&1; then
    sha256sum age-* > SHA256SUMS
else
    shasum -a 256 age-* > SHA256SUMS
fi
printf '\nage %s vendored. Checksums:\n' "$VERSION"
cat SHA256SUMS
printf '\nCross-check against the official release page:\n'
printf '  https://github.com/FiloSottile/age/releases/tag/%s\n' "$VERSION"
