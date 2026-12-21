"""Selectors and the primitive gestures the journeys are built from."""
import os, subprocess, time
from .config import BUNDLE, DEVICE, TEST_VIDEO

# ============================================================================
# TEST CASES
#
# Each journey exists to reach ONE flag cluster that launch-only never evaluates.
# Selectors are the app's real accessibility ids, read off a live tree (see
# `wdadrive.py explore`) -- not guessed. The ones that matter:
#
#   id.ui.pivotbar.FEwhat_to_watch.button   Home tab
#   id.ui.pivotbar.FEshorts.button          Shorts tab
#   id.ui.pivotbar.FElibrary.button         You tab
#   eml.overflow_button                     kebab / "Action menu"
#   id.ui.navigation.search.button          search
#
# The watch page is entered by URL, not by tapping the feed: the feed's top slot
# is often a Shorts shelf (`short-item-index-N`) with no duration label, so a
# heuristic "find a video cell" tap opens a Short instead of the watch page and
# the whole 36-flag player cluster silently stays uncovered. `libreyt://watch?v=`
# drives the universal-link path straight to the player, every time.
# ============================================================================

HOME_BTN   = "id.ui.pivotbar.FEwhat_to_watch.button"

SHORTS_BTN = "id.ui.pivotbar.FEshorts.button"

YOU_BTN    = "id.ui.pivotbar.FElibrary.button"

CELL       = "eml.vwc"            # feed video cell ("video with context")

# KEBAB was `eml.overflow_button`. That identifier is GONE as of YouTube 21.36.6: the kebab is no
# longer an element at all, it is an accessibility CUSTOM ACTION ("Action menu") on the cell --
# `customActions: "Action menu"` in the tree, with no node of its own, so no selector can find it
# and WDA has no endpoint to invoke a custom action. Verified against a live tree, not guessed.
#
# So we tap where it is drawn instead, derived from the cell's own rect rather than hardcoded:
# the kebab sits at the right edge of the title row, which is the bottom strip of the cell.
KEBAB      = "eml.overflow_button"   # kept for reference; see tap_kebab()

def step(s, label, fn):
    t0 = time.time()
    try:
        ok = fn()
    except Exception as e:
        ok = "EXC %s" % e
    print("      - %-34s %s  (%.1fs)" % (label, ok, time.time() - t0), flush=True)
    return ok

def tap_name(s, name, timeout=8):
    end = time.time() + timeout
    while time.time() < end:
        eid = s.find("name", name)
        if eid:
            s.click(eid); return True
        time.sleep(0.6)
    return False

def tap_pred(s, pred, timeout=8):
    end = time.time() + timeout
    while time.time() < end:
        eid = s.find("predicate string", pred)
        if eid:
            s.click(eid); return True
        time.sleep(0.6)
    return False

def first_rect(s, name):
    """Rect of the first element with this accessibility id, read off the live tree."""
    src = s.source()
    found = []
    def w(n):
        if not isinstance(n, dict): return
        if (n.get("name") or "") == name:
            r = n.get("rect") or {}
            if r.get("width", 0) > 40 and r.get("height", 0) > 40:
                found.append(r)
        for c in (n.get("children") or []): w(c)
    w(src)
    return found[0] if found else None

def safe_cell_rect(s, timeout=8, scroll=3):
    """First feed cell that is comfortably ON SCREEN, not merely present in the tree.

    first_rect() returns the first match in tree order, which after a scroll is routinely a cell
    sliding under the header -- a long-press at y=124 landed on chrome, the sheet never opened,
    and "tap Play next" failed twice in a row while looking like a tweak bug. Require the whole
    cell to sit below the header and above the tab bar.
    """
    end = time.time() + timeout
    while time.time() < end:
        src = s.source()
        found = []
        def w(n):
            if not isinstance(n, dict): return
            if (n.get("name") or "") == CELL:
                r = n.get("rect") or {}
                # Band widened after a long-press found nothing twice: a cell can sit low on
                # screen and still be entirely usable. Too narrow a band fails the step and reads
                # as a tweak bug.
                if r.get("width", 0) > 40 and r.get("height", 0) > 120 and 150 < r.get("y", 0) < 700:
                    found.append(r)
            for c in (n.get("children") or []): w(c)
        w(src)
        if found: return found[0]
        time.sleep(0.6)
    # Present in the tree but never inside the band is the common case on a tall screen, not an
    # error: on the 18 Pro a fresh Home has its first cell at y=754, below the window. Failing
    # here reads as a tweak bug ("long-press cell 1  False") when the truth is the harness never
    # had anything to press. Nudge the feed and look again before giving up.
    for _ in range(scroll):
        s.swipe(200, 620, 200, 360, 0.35)
        time.sleep(1.5)
        r = safe_cell_rect(s, timeout=3, scroll=0)
        if r: return r
    return None

def tap_kebab(s, timeout=10):
    """Open a feed cell's ... menu without an identifier for it (see KEBAB above)."""
    end = time.time() + timeout
    while time.time() < end:
        r = first_rect(s, CELL)
        if r:
            # Right edge, inside the title strip under the thumbnail. A 16:9 thumbnail is
            # ~56% of a standard cell's height, so 80% down lands in the title row; 22pt in
            # from the right edge is the kebab's centre at every width we have seen.
            x = int(r["x"] + r["width"] - 22)
            y = int(r["y"] + r["height"] * 0.80)
            s.tap(x, y)
            return "tap(%d,%d)" % (x, y)
        time.sleep(0.6)
    return False

def open_video(vid=None):
    """Deterministic watch-page entry via the tweak's own libreyt:// scheme."""
    url = "libreyt://watch?v=%s" % (vid or TEST_VIDEO)
    r = subprocess.run(["xcrun", "devicectl", "device", "process", "launch",
                        "--device", DEVICE, "--payload-url", url, "--activate", BUNDLE],
                       capture_output=True, text=True)
    return "launched" if r.returncode == 0 else "fail:%s" % r.stderr.strip()[:60]

def sleep_(n):
    return lambda: (time.sleep(n), True)[1]

def reset(s):
    """Return the app to a known Home state before a journey.

    Without this the journeys are order-dependent: `watch` leaves a player up and
    `pip` leaves a miniplayer, and the pivot bar is then not in the tree -- so the
    Shorts/You/Subscriptions taps that follow all fail and their whole flag clusters
    go uncovered. That looks like "those hooks are dead" when it is really just the
    harness tapping at a screen that moved. Terminate + relaunch is the cheap fix;
    it also gives every journey its own RUNSTART, which makes the log readable."""
    s.app_terminate(); time.sleep(1.5)
    s.app_launch();    time.sleep(6)
    for _ in range(3):
        # A foreground check first: if a banner tap (or anything else) pushed us into another
        # app, every selector below would miss and the journey would report success while
        # driving someone else's UI. Relaunch rather than guess.
        if s.active_bundle() != BUNDLE:
            s.app_launch(); time.sleep(5)
        if tap_name(s, HOME_BTN, 4):
            time.sleep(2.5)
            # Tapping Home is not the same as BEING home: after a watch page the tap can be
            # swallowed by the player. Confirm the feed is actually on screen -- the menu
            # journey tapped a "kebab" on a leftover watch page for exactly this reason.
            if first_rect(s, CELL):
                return True
        time.sleep(2)
    return False
