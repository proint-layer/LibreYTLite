"""Flag profiles, and why one all=on run is not enough."""

# Flags whose whole job is to REMOVE navigation UI. A pure all=on run switches these on
# and then cannot reach Shorts, the share row or half the tab bar -- so the deep surfaces
# go uncovered precisely because coverage was maximised. Forced off in the `nav` profile;
# their on-branch is still covered by the `allon` profile at launch.
NAV_BLOCKERS = ",".join([
    "hideShorts", "removeShorts", "shortsOnlyMode", "removeSubscriptions", "removeLibrary",
    "removeUploads", "reExplore", "addExplore", "noSearchButton", "removeShareMenu",
    "noSubbar", "removeDownloadMenu", "removeSaveToPlaylistMenu", "removePlayNext",
    "removeNotInterestedMenu", "removeDontRecommendMenu", "removeReportMenu",
])

PROFILES = {
    "allon": "all=on\nlabel=allon",
    # --- PiP isolation pair -------------------------------------------------
    # Under all=on the PiP log shows PiP never even becomes possible: a `deactivate`
    # lands just before every background and `APP -> background` reports possible=0.
    # backgroundPlayback is the obvious suspect -- with background AUDIO enabled
    # YouTube has no reason to keep a PiP controller armed. These two profiles differ
    # in exactly that one flag, so whichever way it falls the answer is attributable.
    "pipbg":   "all=off\non=pipReentryFix,pipDiagLog,backgroundPlayback\nlabel=pipbg",
    "pipnobg": "all=off\non=pipReentryFix,pipDiagLog\noff=backgroundPlayback\nlabel=pipnobg",
    "nav":   "all=on\noff=%s\nlabel=nav" % NAV_BLOCKERS,
    "off":   "all=off\nlabel=off",
}

PLAN = [
    ("nav",   ["feed", "watch", "fullscreen", "pip", "menu", "share", "shorts", "settings"]),
    ("allon", ["feed", "watch", "pip"]),
]
