#!/usr/bin/env python3
"""Queue path census: which branches ran, how often, and whether what they carried was right.

Reads a YTLite.log from a debug-floor build (MODE=flag or -DYTL_POST_DEBUG) and reports three
things, in increasing order of how much they are worth:

  EXPECTED    paths a full exercise should reach. A missing one is untested code.
  DEFENSIVE   paths that only run when something is wrong. Hitting one is a FINDING.
  SIGNATURES  known-bug shapes, matched against the values the markers carry.

The third section exists because the first two measure the wrong axis on their own. Six of the
seven bugs this feature has produced were a CORRECT path carrying a WRONG value -- play-next
computing index 0, the verb being dropped, the highlight reading a racing cache. Pure path
coverage is structurally blind to every one of them, so a green run proved very little. The
markers now carry their state and this tool asserts on it.

Counts come from the periodic "QPATH TALLY" lines, which are authoritative. The per-hit
"QPATH name #n payload" lines stop after the first few so a hot path cannot flood a capture, so
they are used for payloads and as a floor on the count, never as the count itself.

Exits non-zero if a defensive path tripped or a signature matched. On a release log it says the
build has no markers rather than reporting a misleading 0%.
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
    "panel.verify":                    "panel asserted against the player after a rebuild",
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

HIT   = re.compile(r"QPATH ([a-z][a-z.\-]*) #(\d+)\s*(.*)$")
TALLY = re.compile(r"QPATH TALLY \(([^)]*)\)\s*(.*)$")
PAIR  = re.compile(r"([a-z][a-z.\-]*)=(\d+)")


def signatures(count, payload):
    """Known-bug shapes. Each returns (label, explanation) when it matches."""
    out = []

    rebuilds, accepts = count.get("panel.renderer-rebuilt", 0), count.get("append.accepted", 0)
    if accepts >= 2 and rebuilds <= 1:
        out.append(("FROZEN PANEL",
                    f"{accepts} items accepted but the renderer rebuilt {rebuilds}x -- the panel "
                    f"is showing a stale list. This is the `if (!existing)` bug's exact shape, "
                    f"and a latching marker could not have seen it."))

    for pl in payload.get("panel.verify", []):
        live = re.search(r"live=(\S+)", pl)
        row  = re.search(r"rowAtReadback=(\S+)", pl)
        if (live and row and live.group(1) != "none"
                and row.group(1) not in ("none", "out-of-range")
                and live.group(1) != row.group(1)):
            out.append(("HIGHLIGHT ON THE WRONG ROW",
                        f"panel highlights {row.group(1)}, player is playing {live.group(1)}"
                        f"  [{pl.strip()}]"))
            break

    for pl in payload.get("panel.verify", []):
        if "at=none" in pl and "live=none" not in pl:
            out.append(("PLAYING VIDEO ABSENT FROM THE PANEL",
                        f"what is playing is not one of the rows we built  [{pl.strip()}]"))
            break

    for pl in payload.get("append.play-next-placed", []):
        m = re.search(r"-> at=(\d+)", pl)
        if m and m.group(1) == "0":
            out.append(("PLAY-NEXT AT THE HEAD",
                        f"'play next' computed index 0, which inserts IN FRONT of the playhead"
                        f"  [{pl.strip()}]"))
            break
    return out


def main(paths):
    count   = collections.Counter()     # authoritative, from TALLY lines
    floor   = collections.Counter()     # highest #n seen, a lower bound
    payload = collections.defaultdict(list)
    lines = 0

    for p in paths:
        try:
            for ln in open(p, encoding="utf-8", errors="replace"):
                lines += 1
                m = TALLY.search(ln)
                if m:
                    for name, n in PAIR.findall(m.group(2)):
                        count[name] = max(count[name], int(n))
                    continue
                m = HIT.search(ln)
                if m:
                    name, n, rest = m.group(1), int(m.group(2)), m.group(3)
                    floor[name] = max(floor[name], n)
                    if rest.strip():
                        payload[name].append(rest)
        except OSError as e:
            print(f"!! {p}: {e}")
            return 2

    for k, v in floor.items():          # a marker seen but never tallied still counts
        count[k] = max(count[k], v)

    if not count:
        print(f"  no QPATH markers in {lines} line(s) across {len(paths)} log(s).")
        print("  That means this build has no markers (QPATH is Debug; release compiles it out),")
        print("  NOT that no paths were taken. Re-run with a MODE=flag build.")
        return 1

    known   = set(EXPECTED) | set(DEFENSIVE)
    unknown = sorted(set(count) - known)
    hit     = [k for k in EXPECTED if count[k]]
    miss    = [k for k in EXPECTED if not count[k]]
    trip    = [k for k in DEFENSIVE if count[k]]
    sigs    = signatures(count, payload)

    print(f"=== queue path census ({lines} log lines) ===\n")
    print(f"EXPECTED  {len(hit)}/{len(EXPECTED)} reached")
    for k in sorted(hit):
        print(f"    x{count[k]:<5} {k:<34} {EXPECTED[k]}")
    for k in sorted(miss):
        print(f"    NEVER  {k:<34} {EXPECTED[k]}")

    print(f"\nDEFENSIVE {len(trip)}/{len(DEFENSIVE)} tripped"
          f"{'  <-- each one is a finding' if trip else ''}")
    for k in sorted(trip):
        print(f"    x{count[k]:<5} {k:<34} {DEFENSIVE[k]}")
    if not trip:
        print("    (none -- no error path was taken)")

    print(f"\nSIGNATURES {len(sigs)} matched")
    for label, why in sigs:
        print(f"    !! {label}\n       {why}")
    if not sigs:
        print("    (none -- no known-bug shape found in the values the markers carried)")

    if unknown:
        print("\nUNKNOWN markers (in the build, absent from this tool -- add them here or")
        print("coverage silently under-reports):")
        for k in unknown:
            print(f"    {k} x{count[k]}")

    return 1 if (trip or sigs) else 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    sys.exit(main(sys.argv[1:]))
