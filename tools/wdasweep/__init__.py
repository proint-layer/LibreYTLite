"""
Coverage-driven UI sweep for LibreYTLite, driven by WebDriverAgent.

WHY THIS EXISTS
---------------
`tools/flagsweep.sh allon` can only *launch* the app. Launch-only reaches ~55 of the 97
flag-gated branches; everything behind the watch page, the kebab menu, Shorts, share and the
settings UI is simply never evaluated, so a clean sweep proved much less than it looked like.
This drives the real UI and measures what it reached.

THE METRIC
----------
The FLAG_DEBUG build emits `FLAGREAD <key>=<value>` on first read of every settings key, into
Documents/YTLFlagDiag.log. So coverage is *measured, not estimated*: distinct FLAGREAD keys over
the 97 keys that appear in a flag-gated branch. A journey that doesn't move the number reached
nothing new, however good the screenshots looked.

Caveat worth keeping in mind: FLAGREAD proves a branch was *evaluated*, not that it did the right
thing. It finds untested surface. FLAGRISK lines and crashes are the actual fault signals.

PROFILES, AND WHY ONE all=on RUN IS NOT ENOUGH
----------------------------------------------
`all=on` forces every bool YES, which is what unblocks *nested* gates -- `24hrFormat` is only read
inside addEndTime(), which early-returns unless `videoEndTime` is on. But all=on also switches on
every flag whose job is to REMOVE UI: hideShorts hides Shorts, removeShareMenu removes the share
row, removeSubscriptions deletes the tab. Those make the very surfaces we need unreachable.
So we run several profiles and take the UNION. `off=` beats the `all=on` baseline in the control
file, which is exactly the lever that makes this work.
"""
