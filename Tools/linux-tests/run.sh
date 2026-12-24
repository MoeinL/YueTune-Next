#!/bin/bash
# Runs the parser / plugin-core unit tests with a Linux Swift toolchain
# (no Xcode needed). Compiles the same files as the Xcode test target
# (project.yml → YueTuneTests) plus a generated XCTMain entry point.
#
# Usage: SWIFT=/path/to/toolchain/usr/bin Tools/linux-tests/run.sh [extra swiftc flags]
#   e.g. … run.sh -sdk /tmp/sysroot -use-ld=lld
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SWIFT_BIN="${SWIFT:-$(dirname "$(command -v swiftc)")}"
TOOLCHAIN="$(cd "$SWIFT_BIN/.." && pwd)"
WORK="${WORK:-/tmp/yuetune-linux-tests}"
rm -rf "$WORK" && mkdir -p "$WORK"
cd "$ROOT"
FILES=(Sources/Models/Lyrics.swift Sources/Services/Lyrics/LRCParser.swift Sources/Services/Lyrics/WordLyricsParser.swift
       Sources/Services/Lyrics/TTMLParser.swift Sources/Services/Lyrics/XMLLite.swift Sources/Services/Lyrics/LyricsDecoder.swift
       Sources/Services/Lyrics/LyricsScoring.swift Sources/Services/Lyrics/LyricsAnnotator.swift
       Sources/Services/Lyrics/LRCLIB.swift Sources/Services/Offline/CacheIndex.swift
       Sources/Services/Sync/SyncCore.swift Sources/Services/Sync/EntitlementsReader.swift
       Sources/Services/AutoMix/AutoMixCore.swift Sources/Services/Stats/ListeningStatsCore.swift Sources/App/NavigationCore.swift
       Sources/Online/HomeFeedCore.swift Sources/Services/Playback/PlaybackSessionCore.swift
       Sources/Plugins/Core/*.swift $(ls Tests/YueTuneTests/*.swift | grep -v LXRuntimeTests))

# XCTMain with every `func test…` of every XCTestCase subclass.
python3 - "$WORK/main.swift" $(ls Tests/YueTuneTests/*.swift | grep -v LXRuntimeTests) <<'PY'
import re, sys
out = ["import XCTest", ""]
cases = []
for path in sys.argv[2:]:
    cls = None
    for line in open(path, encoding="utf-8"):
        m = re.match(r"\s*(?:final\s+)?class\s+(\w+)\s*:\s*XCTestCase", line)
        if m:
            cls = m.group(1); cases.append((cls, [])); continue
        m = re.match(r"\s*func\s+(test\w+)\s*\(\s*\)", line)
        if m and cls:
            cases[-1][1].append(m.group(1))
for cls, tests in cases:
    out.append(f"extension {cls} {{ static let allTests: [(String, ({cls}) -> () throws -> Void)] = [")
    out += [f'    ("{t}", {t}),' for t in tests]
    out.append("] }")
out.append("XCTMain([" + ", ".join(f"testCase({c}.allTests)" for c, _ in cases) + "])")
open(sys.argv[1], "w").write("\n".join(out) + "\n")
PY

LIB="$TOOLCHAIN/lib/swift/linux"
"$SWIFT_BIN/swiftc" -swift-version 5 -Onone -module-name YueTuneTests \
  -I "$LIB" -L "$LIB" -lXCTest -Xlinker -rpath -Xlinker "$LIB" \
  "$@" "${FILES[@]}" "$WORK/main.swift" -o "$WORK/tests" 2>&1 | grep -v "SDKSettings\|libc not found" || true
test -x "$WORK/tests"
"$WORK/tests" 2>&1 | grep -E "error|failed|Executed|XCTAssert" | tail -60
