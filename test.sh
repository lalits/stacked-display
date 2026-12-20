#!/bin/bash
# Compiles and runs the layout tests. No Xcode project or XCTest needed.
set -euo pipefail
cd "$(dirname "$0")"
OUT="$(mktemp -d)/layout-tests"
swiftc -swift-version 5 -parse-as-library Layout.swift Tests/LayoutTests.swift -o "$OUT"
"$OUT"
