"""WebDriverAgent plumbing: one HTTP helper and one session object."""
import json, os, time, urllib.request, urllib.error
from .config import WDA, BUNDLE, OUT

# ---------------------------------------------------------------- WDA plumbing
def rq(method, path, body=None, timeout=60):
    url = WDA + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        try:    return json.loads(e.read().decode())
        except Exception: return {"value": {"error": "http %s" % e.code}}
    except Exception as e:
        return {"value": {"error": str(e)}}

class S:
    def __init__(self):
        self.sid = None
    def start(self):
        r = rq("POST", "/session", {"capabilities": {"alwaysMatch": {
            "bundleId": BUNDLE, "shouldWaitForQuiescence": False}}}, timeout=120)
        self.sid = (r.get("value") or {}).get("sessionId")
        return self.sid
    def stop(self):
        if self.sid: rq("DELETE", "/session/" + self.sid)
        self.sid = None
    def p(self, path): return "/session/%s%s" % (self.sid, path)
    def source(self):
        return rq("GET", self.p("/source?format=json"), timeout=90).get("value")
    def find(self, using, value):
        r = rq("POST", self.p("/element"), {"using": using, "value": value}, timeout=30)
        v = r.get("value")
        if isinstance(v, dict) and ("ELEMENT" in v or "element-6066-11e4-a52e-4f735466cecf" in v):
            return v.get("ELEMENT") or v.get("element-6066-11e4-a52e-4f735466cecf")
        return None
    def click(self, eid):
        return rq("POST", self.p("/element/%s/click" % eid), {}, timeout=30)
    def tap(self, x, y):
        return rq("POST", self.p("/wda/tap"), {"x": x, "y": y}, timeout=30)
    def hold(self, x, y, dur=1.0):
        return rq("POST", self.p("/wda/touchAndHold"), {"x": x, "y": y, "duration": dur}, timeout=40)
    def swipe(self, x1, y1, x2, y2, dur=0.35):
        return rq("POST", self.p("/wda/dragfromtoforduration"),
                  {"fromX": x1, "fromY": y1, "toX": x2, "toY": y2, "duration": dur}, timeout=40)
    def app_terminate(self):
        return rq("POST", self.p("/wda/apps/terminate"), {"bundleId": BUNDLE}, timeout=40)
    def app_launch(self):
        return rq("POST", self.p("/wda/apps/launch"), {"bundleId": BUNDLE}, timeout=90)
    def background(self, secs):
        return rq("POST", self.p("/wda/deactivateApp"), {"duration": secs}, timeout=secs + 60)
    def active_bundle(self):
        return ((rq("GET", "/wda/activeAppInfo", timeout=20).get("value")) or {}).get("bundleId", "")
    def shot(self, name):
        # NEVER screenshot blind. /screenshot captures the whole DEVICE, not the app under test,
        # so any journey that wanders out of YouTube -- a tap landing on a notification banner is
        # all it takes -- writes a picture of whatever the user happens to have open to disk.
        # That happened: a settings journey left the app and captured a private conversation.
        # A screenshot is worthless if it isn't of the app anyway, so refusing costs us nothing.
        cur = self.active_bundle()
        if cur != BUNDLE:
            print("      !! NOT screenshotting '%s': foreground is %s, not the app under test"
                  % (name, cur or "<unknown>"))
            return False
        r = rq("GET", "/screenshot", timeout=60)
        v = r.get("value")
        if isinstance(v, str):
            import base64
            open(os.path.join(OUT, name + ".png"), "wb").write(base64.b64decode(v))
        return True
