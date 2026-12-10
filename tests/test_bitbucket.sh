#!/bin/bash
# Compiles the Bitbucket logic with its Swift tests and runs them.
set -eo pipefail
REPO="${1:-$(cd "$(dirname "$0")/.." && pwd)}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
swiftc -parse-as-library "$REPO/Bitbucket.swift" "$REPO/tests/bitbucket/BitbucketTests.swift" -o "$TMP/bbtests"
"$TMP/bbtests" | tee "$TMP/out"
grep -q "^ALL PASSED" "$TMP/out"
