"""The sweep runner: walk the plan, pull the logs, say what it found."""
import os, sys, time

from .config   import OUT, LOGLEVEL
from .wda      import S
from .tree     import dump_tree
from .device   import (kill_app, set_profile, clear_profile, set_log_level, clear_log,
                       pull_log, pull_piplog, pull_ytllog)
from .journeys import JOURNEYS
from .profiles import PROFILES, PLAN
from .report   import flags_in_log

def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else "run"
    s = S()

    if cmd == "explore":
        if not s.start(): print("no session"); return 1
        time.sleep(4)
        flat = dump_tree(s, "explore")
        for d, t, n, l, r in flat:
            if (n or l):
                print("%s%-11s name=%-36s label=%-32s %s" % ("  " * min(d, 8), t, n[:36], l[:32], r))
        print("nodes:", len(flat))
        s.stop(); return 0

    allflags = set()
    af = os.environ.get("ALLFLAGS")
    if af and os.path.exists(af):
        allflags = set(x.strip() for x in open(af) if x.strip())

    only = os.environ.get("ONLY")
    plan = PLAN
    if only:
        prof, _, js = only.partition(":")
        plan = [(prof, js.split(",") if js else [j for _, jl in PLAN for j in jl])]

    union, per_profile, all_risks, all_pips, all_warns = set(), {}, [], [], []
    for prof, journeys in plan:
        print("\n=== PROFILE %s === (%s)" % (prof, ", ".join(journeys)), flush=True)
        kill_app(); time.sleep(2)
        if not set_profile(PROFILES[prof]): print("  !! control file write FAILED")
        if not set_log_level(LOGLEVEL):     print("  !! log level write FAILED")
        if not clear_log():                 print("  !! log clear FAILED")
        time.sleep(1)
        if not s.start():
            print("  !! session failed"); continue
        for jn in journeys:
            print("  -> journey %s" % jn, flush=True)
            try:
                JOURNEYS[jn](s)
            except Exception as e:
                print("     !! journey %s raised %s" % (jn, e))
        s.stop(); time.sleep(2)
        kill_app(); time.sleep(4)      # SUMMARY is written on background/terminate
        txt = pull_log(prof)
        open(os.path.join(OUT, "report_%s.log" % prof), "w").write(txt)
        got = flags_in_log(txt)
        per_profile[prof] = got
        union |= got
        risks = [l for l in txt.splitlines() if "FLAGRISK" in l]
        ptxt  = pull_piplog(prof)
        pips  = [l for l in ptxt.splitlines() if l.strip()]
        ytl   = pull_ytllog(prof)
        open(os.path.join(OUT, "ytllog_%s.log" % prof), "w").write(ytl)
        warns = [l for l in ytl.splitlines() if " WRN " in l or " ERR " in l]
        all_risks += risks; all_pips += pips; all_warns += warns
        print("  == %-6s flags=%-4d FLAGRISK=%-3d PIP=%-3d YTLLog lines=%-5d WRN/ERR=%d"
              % (prof, len(got), len(risks), len(pips), len(ytl.splitlines()), len(warns)))

    # Always hand the device back in a usable state, whatever the sweep did or how it ended.
    if not clear_profile():
        print("  !! COULD NOT CLEAR THE FLAG PROFILE -- the device may still have every flag")
        print("     forced on, and the settings screen cannot override it. Re-run, or delete")
        print("     Documents/YTLSweep.txt from the app container by hand.")
    else:
        print("\n  (flag profile cleared -- settings are the user's again)")

    print("\n================ COVERAGE ================")
    for p, g in per_profile.items():
        print("  %-8s %d" % (p, len(g)))
    if not union:
        # Zero FLAGREAD keys does NOT mean the sweep reached nothing -- it means this build has no
        # FLAGREAD at all. Only a FLAG_DEBUG build emits it, and reporting "0 / 97 (0%)" for a
        # release build looks exactly like a catastrophic regression. Say which it is.
        print("  (no FLAGREAD lines: this is not a FLAG_DEBUG build, so there is no coverage")
        print("   metric. The journeys still ran -- judge them by WRN/ERR and crashes below.")
        print("   Install a `MODE=flag tools/flagdbg-ipa.sh` build to measure coverage.)")
    if allflags and union:
        print("  UNION    %d / %d  (%.0f%%)" % (len(union & allflags), len(allflags),
                                                100.0 * len(union & allflags) / len(allflags)))
        print("\n  STILL UNCOVERED (%d):\n    %s" % (len(allflags - union),
              " ".join(sorted(allflags - union))))
    else:
        print("  UNION    %d" % len(union))
    print("\n  YTLLog WRN/ERR lines: %d   <-- drift + failed-feature signals" % len(all_warns))
    for l in all_warns[:40]: print("    " + l.strip())
    print("\n  FLAGRISK lines: %d" % len(all_risks))
    for l in all_risks[:25]: print("    " + l.strip())
    print("\n  PIP events: %d" % len(all_pips))
    for l in all_pips[:60]: print("    " + l.strip())
    open(os.path.join(OUT, "union.flags"), "w").write("\n".join(sorted(union)))
    return 0
