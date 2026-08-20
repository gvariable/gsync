# vendor/

Official `age` binaries, kept here only so an air-gapped machine can bootstrap
from a `git clone` of this repo when it can reach github.com but not the release
CDN (`objects.githubusercontent.com`).

Empty by default. To populate, run `vendor/fetch.sh` from a machine with
internet access and commit the result. Checksums go to `SHA256SUMS`; cross-check
them against the official release page before trusting them.

Prefer your distro's package manager or the official release when either works.
