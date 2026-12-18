"""Talking to the DEVICE rather than the app: devicectl file I/O and the log gate."""
import os, plistlib, subprocess
from .config import DEVICE, BUNDLE, OUT, PREFS, LOGNAME, YTLLOG, SWEEPF, PIPLOG

# ------------------------------------------------------------ device file I/O
def dev_put(local, rel):
    return subprocess.run(["xcrun", "devicectl", "--quiet", "device", "copy", "to",
        "--device", DEVICE, "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
        "--user", "mobile", "--source", local, "--destination", rel],
        capture_output=True).returncode == 0

def dev_get(rel, local):
    return subprocess.run(["xcrun", "devicectl", "--quiet", "device", "copy", "from",
        "--device", DEVICE, "--domain-type", "appDataContainer", "--domain-identifier", BUNDLE,
        "--user", "mobile", "--source", rel, "--destination", local],
        capture_output=True).returncode == 0

def kill_app():
    subprocess.run(["xcrun", "devicectl", "device", "process", "terminate",
                    "--device", DEVICE, "--bundle-identifier", BUNDLE],
                   capture_output=True)

def clear_profile():
    """Remove the flag-forcing profile from the device.

    MUST run at the end of a sweep. The control file makes a FLAG_DEBUG build force every boolean
    flag at READ time, which the settings screen cannot override -- so a sweep that exits without
    clearing it leaves the user with every conflicting option switched on and no way to turn any
    of them off. That happened: `all=on` sat on the device for hours and quietly confounded
    manual testing, and nothing in the harness had ever deleted it.
    """
    f = os.path.join(OUT, SWEEPF)
    open(f, "w").write("label=cleared\n")
    return dev_put(f, "Documents/" + SWEEPF)

def set_profile(text):
    f = os.path.join(OUT, SWEEPF)
    open(f, "w").write(text + "\n")
    return dev_put(f, "Documents/" + SWEEPF)

def clear_log():
    f = os.path.join(OUT, "empty.log")
    open(f, "w").write("")
    ok = dev_put(f, "Documents/" + LOGNAME)
    dev_put(f, "Documents/" + PIPLOG)   # same for the PiP log, so each profile stands alone
    dev_put(f, "Documents/" + YTLLOG)
    return ok

def pull_piplog(tag):
    dst = os.path.join(OUT, "pip_%s.log" % tag)
    if os.path.exists(dst): os.remove(dst)
    if not dev_get("Documents/" + PIPLOG, dst) or not os.path.exists(dst):
        return ""
    return open(dst, errors="replace").read()

def set_log_level(level=2, cats=0xFFFFFFFF):
    """Raise YTLLog's RUNTIME gate by editing the defaults plist in the app container.

    This is what lets a sweep instrument a build it did not compile: a release build carries
    Error and Warn and emits nothing until logLevel is raised, so the harness raises it instead
    of asking for a reinstall. Read-modify-write -- the file holds every other setting the user
    has ever toggled and clobbering it would silently reset their app. Binary plist because that
    is what CFPreferences writes; it reads either, but matching avoids surprises.

    Must happen while the app is DEAD (kill_app first) or NSUserDefaults will overwrite it from
    its in-memory copy on the next write.
    """
    local = os.path.join(OUT, "prefs.plist")
    pl = {}
    if dev_get(PREFS, local):
        try:    pl = plistlib.load(open(local, "rb"))
        except Exception: pl = {}
    pl["logLevel"] = level
    pl["logCats"]  = cats
    with open(local, "wb") as fh:
        plistlib.dump(pl, fh, fmt=plistlib.FMT_BINARY)
    return dev_put(local, PREFS)

def pull_ytllog(tag):
    dst = os.path.join(OUT, "ytl_%s.log" % tag)
    if os.path.exists(dst): os.remove(dst)
    if not dev_get("Documents/" + YTLLOG, dst) or not os.path.exists(dst):
        return ""
    return open(dst, errors="replace").read()

def pull_log(tag):
    # devicectl's --destination must be a FILE path here. Passing a directory silently
    # copies nothing and the harness reports 0 flags for a run that actually worked --
    # which looks exactly like "the build is broken". Keep it a file.
    dst = os.path.join(OUT, "raw_%s.log" % tag)
    if os.path.exists(dst):
        os.remove(dst)
    if not dev_get("Documents/" + LOGNAME, dst) or not os.path.exists(dst):
        return ""
    return open(dst, errors="replace").read()
