#!/bin/zsh
# Checks how Paired reads the phone's output. No phone needed. Usage: ./test.sh
set -e
cd "${0:h}"
mkdir -p build
swiftc -swift-version 5 phone.swift tests/main.swift -o build/tests
build/tests
