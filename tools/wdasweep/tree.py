"""Flattening and dumping the accessibility tree."""
import os
from .config import OUT

# -------------------------------------------------------------- tree helpers
def flatten(node, out=None, depth=0):
    if out is None: out = []
    if not isinstance(node, dict): return out
    out.append((depth, node.get("type", ""), node.get("name") or "",
                node.get("label") or "", node.get("rect") or {}))
    for c in (node.get("children") or []):
        flatten(c, out, depth + 1)
    return out

def dump_tree(s, tag):
    src = s.source()
    if not src: return []
    flat = flatten(src)
    with open(os.path.join(OUT, "tree_%s.txt" % tag), "w") as fh:
        for d, t, n, l, r in flat:
            fh.write("%s%s | name=%s | label=%s | %s\n" % ("  " * min(d, 10), t, n[:70], l[:70], r))
    return flat
