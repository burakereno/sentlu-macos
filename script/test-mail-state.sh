#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
binary="$(python3 tests/build_probe.py tests/MailState.swift "$scratch")"
SENTLU_DATA_DIR="$scratch/mail" "$binary"
