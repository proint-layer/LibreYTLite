#!/usr/bin/env python3
"""Report which queue code paths a run exercised -- and which error paths it tripped.

Why this exists. The queue subsystem has ~24 branch outcomes and a hand-walk reaches maybe six.
Every bug in this feature so far lived on a path nobody had taken: the flush-on-latch ordering,
the frozen panel renderer, the stale-cache race, the feed auto-preview seed. "It worked when I
tried it" kept meaning "the three paths I happened to take worked".

Two questions, not one:

  EXPECTED   paths a full exercise SHOULD reach. Missing ones are untested code.
  DEFENSIVE  paths that only run when something is wrong. Hitting one is a FINDING, not coverage
             -- and it is the more interesting result of the two.

Usage:
    python3 tools/qpathcov.py <log> [<log> ...]       # union across logs

Needs a debug-floor build (MODE=flag or -DYTL_POST_DEBUG); QPATH is Debug level and compiles out
of release, same as FLAGREAD. A release log reports zero paths, which means "no markers in this
build", not "no paths taken" -- the tool says so rather than printing a misleading 0%.
"""
import re, sys, collections

EXPECTED = {
    "append.accepted":                 "an item reached the native queue",
    "append.hold-pending":             "queued with no panel yet (cold feed)",
    "append.seed-attempt":             "seeded the now-playing video into an empty queue",
    "append.seed-skipped-preview":     "refused to seed a feed auto-preview",
    "append.play-next-placed":         "'play next' landed at nowPlayingIndex+offset+1",
    "append.play-next-fallback-append": "'play next' with no usable index -> appended",
    "append.via-queue-controller":     "insert went through YouTube's public API",
    "flush.replayed":                  "held videos replayed once a panel existed",
    "panel.renderer-rebuilt":          "panel contents rebuilt from the live queue",
    "panel.pushed":                    "contents pushed to the update delegate",
    "panel.nowplaying-index-set":      "highlight pointed at the playing row",
    "panel.nowplaying-unmatched":      "playing video not in the queue (legitimate)",
    "install.ok":                      "engagement panel installed and re-registered",
    "meta.row-updated-in-place":       "a late oEmbed title reached a live row",
    "paddle.played-queued":            "next paddle played a queued video",
    "paddle.queue-empty":              "next paddle with an empty queue",
}

DEFENSIVE = {
    "append.chain-broken":          "the panel/items chain could not be reached",
    "append.refused":               "insert returned YES but the count did not move",
    "install.path-broke":           "the watch-next nested path renamed",
    "install.write-did-not-take":   "set the renderer but has... still said NO",
    "install.builder-nil":          "a config gate refused us after the write landed",
    "install.no-watchvc":           "installed but could not re-register -- FAB opens nothing",
    "panel.no-renderers":           "no video renderers readable off the queue",
    "paddle.stood-down":            "queue non-empty but our paddles were stood down",
}

def main(paths):
    seen = collections.Counter()
    lines = 0
    for p in paths:
        try:
            for ln in open(p, encoding="utf-8", errors="replace"):
                lines += 1
                m = re.search(r"QPATH ([a-z][a-z.\-]*)", ln)
                if m: seen[m.group(1)] += 1
        except OSError as e:
            print(f"!! {p}: {e}"); return 2

    known = set(EXPECTED) | set(DEFENSIVE)
    unknown = sorted(set(seen) - known)

    if not seen:
        print(f"  no QPATH markers in {lines} line(s) across {len(paths)} log(s).")
        print("  That means this build has no markers (QPATH is Debug; release compiles it out),")
        print("  NOT that no paths were taken. Re-run with a MODE=flag build.")
        return 1

    hit  = [k for k in EXPECTED if seen[k]]
    miss = [k for k in EXPECTED if not seen[k]]
    trip = [k for k in DEFENSIVE if seen[k]]

    print(f"=== queue path coverage ({lines} log lines) ===\n")
    print(f"EXPECTED  {len(hit)}/{len(EXPECTED)} reached")
    for k in sorted(miss):
        print(f"    NOT REACHED  {k:<34} {EXPECTED[k]}")
    if not miss:
        print("    (all expected paths exercised)")

    print(f"\nDEFENSIVE {len(trip)}/{len(DEFENSIVE)} tripped"
          f"{'  <-- each one is a finding' if trip else ''}")
    for k in sorted(trip):
        print(f"    TRIPPED x{seen[k]:<4} {k:<34} {DEFENSIVE[k]}")
    if not trip:
        print("    (none -- no error path was taken)")

    if unknown:
        print("\nUNKNOWN markers (present in the build, absent from this tool --")
        print("add them here or coverage silently under-reports):")
        for k in unknown: print(f"    {k} x{seen[k]}")

    # Exit non-zero when a defensive path tripped: that is a real signal for CI or a sweep.
    return 1 if trip else 0

if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__); sys.exit(2)
    sys.exit(main(sys.argv[1:]))
