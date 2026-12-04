#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -parse-as-library Mailflare/Support/MailOrigin.swift Mailflare/Support/MailRealtime.swift \
    script/tests/mail_realtime.swift -o "$scratch/mail-realtime"
"$scratch/mail-realtime"
xcrun swiftc -parse-as-library Mailflare/Support/MailOrigin.swift Mailflare/Store/MessageBrandCache.swift \
    script/tests/message_brands.swift -o "$scratch/message-brands"
"$scratch/message-brands"
xcrun swiftc -parse-as-library Mailflare/Views/MessageSwipeReader.swift \
    script/tests/mail_swipe.swift -o "$scratch/mail-swipe"
"$scratch/mail-swipe"
for probe in MailState MailArrival MailUndo NativeTransfers NotificationActions ReaderAppearance MailConversations PaneResizing MailSearch MailSearchRequests; do
    binary="$(python3 tests/build_probe.py "tests/$probe.swift" "$scratch")"
    SENTLU_DATA_DIR="$scratch/$probe-data" "$binary"
done
