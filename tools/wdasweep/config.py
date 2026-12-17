"""Everything the harness reads from the environment, in one place."""
import os

WDA     = os.environ.get("WDA", "http://127.0.0.1:8100")

DEVICE  = os.environ.get("DEVICE", "00008160-0012081E1EA0000A")

BUNDLE  = os.environ.get("BUNDLE", "com.google.ios.youtube.9MLP9HR9UP.5JGF8REP89")

OUT     = os.environ.get("OUT", "/tmp/wdasweep")

# Release builds compile in Error+Warn only, so 2 is the useful ceiling there; a
# FLAG_DEBUG build accepts up to 5 (trace).
LOGLEVEL= int(os.environ.get("LOGLEVEL", "2"))

LOGNAME = "YTLFlagDiag.log"      # FLAG_DEBUG only: FLAGREAD / FLAGRISK

YTLLOG  = "YTLite.log"           # YTLLog sink: present in EVERY build, gated by logLevel

PREFS   = "Library/Preferences/com.dvntm.ytlite.plist"

SWEEPF  = "YTLSweep.txt"

PIPLOG = "YTLitePiPLog.txt"

TEST_VIDEO = os.environ.get("VIDEO", "dQw4w9WgXcQ")

# Create the output directory at import time, exactly as the pre-split module did. This single
# statement was the one thing the split lost: the AST pass that moved the code carried functions,
# classes and assignments, and silently skipped a bare expression statement. The check afterwards
# compared DEFINITIONS and found all 51 byte-identical -- which is why it passed while the harness
# was broken. Verify the thing you changed, not the thing that is easy to compare.
os.makedirs(OUT, exist_ok=True)
