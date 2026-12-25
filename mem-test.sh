#!/bin/bash
# Honor $ZIG (or a `zig` on PATH); fall back to the pinned local toolchain so
# the script works on machines where zig lives elsewhere.
ZIG="${ZIG:-$(command -v zig || echo /usr/local/zig-x86_64-linux-0.16.0/zig)}"

"$ZIG" build test-validation 2>&1 | tail -2

BIN=$(find .zig-cache -type f -name test -newermt "-1 minute" 2>/dev/null | head -1)
echo "BIN=$BIN"

"$BIN" 2>&1 | grep -iE "pubsub|http|cron|passed|FAIL"
