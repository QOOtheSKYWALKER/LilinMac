#!/bin/bash
# Compile and run the reconcile property tests (stage 6).
# CLT swiftc only; no XCTest / SwiftPM needed.
set -e
cd "$(dirname "$0")/.."
OUT="$(mktemp -d)/state-tests"
swiftc -O -o "$OUT" \
    Sources/LilinMac/StateMachine.swift \
    tests/StateMachinePropertyTests.swift
"$OUT"
