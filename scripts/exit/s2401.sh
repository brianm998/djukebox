#!/bin/bash
# s2401: the real-data suite exists, is wired as a suite, and is on no step or landing tier.
set -euo pipefail
cd "$(dirname "$0")/../.."

fail() { echo "s2401: $*" >&2; exit 1; }
has() { grep -qF -- "$2" "$1" || fail "$1 lacks: $2"; }

bash -n scripts/test-real-data.sh || fail "script has a syntax error"
has scripts/test-real-data.sh 'trap cleanup EXIT'
has scripts/test-real-data.sh 'SPDX-License-Identifier'
has .mason/mason.toml '[suite.swift-real-data]'
has RealData/Package.swift 'RealDataTests'
# in no step's suites and not in the landing tier
if grep -n '^suites' .mason/mason.toml .mason/landing.toml | grep -q 'swift-real-data'; then
    fail "swift-real-data is listed in a suites line"
fi

echo "s2401: ok"
