#!/usr/bin/env python3
"""Every %hook'd class+selector in the tweak, checked against the real YouTube binary.

A hook that compiles proves nothing (AGENTS.md section 8). This proves the class and
the selector still EXIST -- necessary, not sufficient. %new methods are ours by
definition and are skipped.
"""
import re, sys, collections

D = '/Users/mukyoku/.local/share/ytlite-re/'

# Classes that live in ANOTHER IMAGE (UIKit, Foundation, AVFoundation). The maps are built from
# the YouTube binary, so these are absent from them no matter how healthy the hook is -- the
# third of section 7's three invisible member kinds. Reporting them as NO-CLASS buried the one
# line that mattered (ELMController) under sixteen that never did.
#
# They are NOT thereby verified: this tool simply cannot see them, and a misspelled selector on
# NSBundle looks identical to a correct one. The hook-fire census is what settles them.
SYSTEM_PREFIXES = ('NS', 'UI', '_UI', 'AV', 'CA', 'CG', 'CF', 'PH', 'WK', 'SF')

def in_system_image(cls):
    return cls.startswith(SYSTEM_PREFIXES)

methods = collections.defaultdict(set)     # class -> {selector}
for line in open(D + 'methods.tsv', encoding='utf-8'):
    f = line.rstrip('\n').split('\t')
    if len(f) >= 3:
        methods[f[1]].add(f[2])

sup = {}
for line in open(D + 'classes.tsv', encoding='utf-8'):
    f = line.rstrip('\n').split('\t')
    if len(f) >= 2:
        sup[f[0]] = f[1]

def has_sel(cls, sel):
    """Walk the chain. Returns 'own', 'inherited:X', 'external' (chain leaves image), or None."""
    seen, c = set(), cls
    while c and c not in seen:
        seen.add(c)
        if sel in methods.get(c, ()):
            return 'own' if c == cls else f'inherited:{c}'
        nxt = sup.get(c)
        if nxt in (None, '-'):
            return 'external' if c in sup else None
        c = nxt
    return None

MDEF = re.compile(r'^\s*[-+]\s*\(([^)]*)\)\s*(.+?)\s*\{')
def selector_of(sig):
    sig = re.sub(r'\([^)]*\)', '', sig)                  # drop arg types
    parts = re.findall(r'([A-Za-z_][A-Za-z0-9_]*:)', sig)
    if parts:
        return ''.join(parts)
    m = re.match(r'\s*([A-Za-z_][A-Za-z0-9_]*)\s*$', sig)
    return m.group(1) if m else None

# A run with no files prints "0 hooked methods checked; 0 cannot bind", which reads exactly like
# a clean pass. It is not one -- it is the tool reaching nothing, which is the failure mode this
# repo keeps relearning (see the sweep note in AGENTS.md section 8). Refuse instead.
if len(sys.argv) < 2:
    sys.exit(f"usage: {sys.argv[0]} <file.x> [file.x ...]\n"
             "refusing to run on no files: an empty audit is indistinguishable from a clean one")

rows = []
for path in sys.argv[1:]:
    cur, is_new = None, False
    for ln, line in enumerate(open(path, encoding='utf-8'), 1):
        s = line.strip()
        if s.startswith('%hook '):
            cur = s.split()[1]; continue
        if s.startswith('%end'):
            cur = None; continue
        if s.startswith('%new'):
            is_new = True; continue
        if cur and (s.startswith('-') or s.startswith('+')):
            m = MDEF.match(line)
            if m:
                if is_new:
                    is_new = False; continue
                sel = selector_of(m.group(2))
                if sel:
                    rows.append((path, ln, cur, sel))
        if s and not s.startswith('//') and not s.startswith('%'):
            if '{' in s or ';' in s:
                is_new = False

print(f"{'STATUS':<12} {'CLASS':<38} {'SELECTOR':<46} SITE")
bad = unver = 0
for path, ln, cls, sel in rows:
    if cls not in methods and cls not in sup:
        if in_system_image(cls):
            st, unver = 'sys-image', unver + 1
        else:
            st, bad = 'NO-CLASS', bad + 1
    else:
        r = has_sel(cls, sel)
        if r is None:
            st, bad = 'NO-SELECTOR', bad + 1
        elif r == 'external':
            st = 'ext-chain'
        elif r == 'own':
            st = 'ok'
        else:
            st = r
    if st in ('ok',):
        continue
    print(f"{st:<12} {cls:<38} {sel:<46} {path}:{ln}")
print(f"\n{len(rows)} hooked methods checked; {bad} cannot bind (NO-CLASS / NO-SELECTOR); "
      f"{unver} unverifiable (sys-image -- another image, only the hook-fire census settles those)")
sys.exit(1 if bad else 0)
