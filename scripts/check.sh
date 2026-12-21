#!/bin/sh
# Build and verify Kestrel locally. With an API key, also run live RPC checks.
# --ios builds both libraries for iOS.
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"

echo "== build"
swift build

echo "== unit tests"
swift test

echo "== RPC robustness and restart (no key needed)"
python3 scripts/rpc-robustness.py
python3 scripts/rpc-handoff.py

if [ "$(uname -s)" = Darwin ]; then
    echo "== provider routes (no key needed)"
    python3 scripts/test-provider-routes.py .build/debug/harness-rpc
fi

if [ -n "${DEEPSEEK_API_KEY:-}" ]; then
    echo "== conformance (live)"
    python3 scripts/rpc-conformance.py
    python3 scripts/rpc-host-tools.py
    python3 scripts/rpc-lifecycle.py
else
    echo "== conformance skipped: no DEEPSEEK_API_KEY"
fi

if [ "${1:-}" = "--ios" ]; then
    for scheme in AgentCore AgentTools; do
        echo "== iOS build: $scheme"
        xcodebuild -scheme "$scheme" -destination 'generic/platform=iOS' \
            -derivedDataPath /tmp/harness-dd build
    done
fi
