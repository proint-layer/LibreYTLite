#!/usr/bin/env python3
"""Flag server-delivered identifiers compared inline instead of through a named matcher.

Why this exists: "Copy post text" was dead for a whole YouTube release because two sites
tested the post container against ONE hardcoded spelling while ytlDescIsPost -- already
written, already handling four spellings -- sat unused 780 lines below them. Nothing caught
it. The heuristic existed; the call sites bypassed it.

AGENTS.md section 6 is the rule this enforces: identify server-driven things by scanning
against ARRAYS of candidate fragments, never by equality with one identifier.

Risk ranking:
  HIGH   isEqualToString: on a dotted/id.* identifier  -- one spelling, exact match, no give
  MED    containsString: on a dotted/id.* identifier   -- one spelling, but substring
  (hostnames, URL schemes and our own internal strings are not server-controlled: ignored)

Exit 1 if anything HIGH is outside a matcher. Not wired into the build: run it when touching
identifier matching, or before a YouTube version bump.

WHAT THIS CANNOT SEE -- read before believing a clean run.

It only recognises a literal handed STRAIGHT to a comparison on one line. Put the identifier
anywhere else and it is invisible, and both shapes have already shipped real bugs here while
this lint reported zero:

  * stored in a structure, compared later through a variable. The comment long-press carried
    "id.ui.comment_cell" in a table walked with NSSelectorFromString, so it matched one
    spelling while the capture site feeding it used ytlDescIsComment and its three.
  * passed as an argument to a helper that does the comparing. Three player-button toggles
    call findCell(node, @["id.video.remix.button"], 0), and findCell compared that with
    containsObject: -- exact equality on a full server identifier, one per feature.

A broader scan that flags every identifier-shaped literal was tried and produces ~47 hits of
which ~90% are icon assets, SF Symbol names and URL schemes. A lint nobody can read is a lint
nobody runs, so it was not kept. The gap is real; this note is the mitigation. When you touch
identifier matching, grep the literal itself, do not just trust a green run here.
"""
import re, sys, os

# Matched inside these, an identifier literal is fine -- that IS the matcher.
# Must be a DEFINITION, so it has to end in '{'. The first draft matched any line mentioning
# a matcher name, so the forward declaration of ytlDescIsPost opened a bogus "inside a matcher"
# region that swallowed the next 77 lines, and bare call sites swallowed a couple each -- a lint
# that silently stops looking is worse than no lint.
MATCHER = re.compile(r'^\s*(?:static\s+)?\w[\w\s*]*\b(ytl\w*Is\w*|is\w*ElementRenderer|ytlDescIs\w*)\s*\([^;]*\{\s*$')
CMP     = re.compile(r'(containsString:|isEqualToString:|hasPrefix:|hasSuffix:)@"([^"]+)"')

# Not server-controlled: our own strings, hosts, schemes, log fragments.
# Word-anchor the hostnames. Unanchored, "\.com" matches inside "id.ui.comment_cell" -- so the
# lint excused a real server identifier because the word "comment" contains "com". Precisely the
# too-loose-match bug this tool is meant to find, committed inside the tool itself.
BENIGN = re.compile(r'(\.com\b|\.be\b|^libreyt|^https?|^yt3\.|^i\.ytimg|ggpht|googleusercontent|'
                    r'^recreateDisplayLayer|^no playlist panel|hamReady|^Resources:|^history\*)')
def server_ident(s):
    # Shapes YouTube uses for element/overlay/accessibility ids. The first draft of this
    # required BOTH a dot and an underscore and so missed player_overlay_paid_content, which
    # is as server-controlled as anything here -- snake_case alone is enough.
    if BENIGN.search(s): return False
    if re.match(r'^id\.', s):                      return True   # id.ui.*, id.video.*
    if re.match(r'^[a-z][a-z0-9_]*\.[a-z]', s):    return True   # foo.bar
    if s.count('_') >= 2 and s.islower():          return True   # player_overlay_paid_content
    return False

def main(paths):
    hits = []
    for path in paths:
        in_matcher, depth = False, 0
        for ln, line in enumerate(open(path, encoding='utf-8'), 1):
            if MATCHER.match(line): in_matcher, depth = True, 0
            if in_matcher:
                depth += line.count('{') - line.count('}')
                if depth <= 0 and '}' in line: in_matcher = False
                continue
            if line.lstrip().startswith('//'): continue
            for op, lit in CMP.findall(line):
                if not server_ident(lit): continue
                sev = 'HIGH' if op == 'isEqualToString:' else 'MED'
                hits.append((sev, path, ln, op.rstrip(':'), lit))
    for sev in ('HIGH', 'MED'):
        for s, path, ln, op, lit in [h for h in hits if h[0] == sev]:
            print(f"  {s:<5} {path}:{ln:<5} {op}(\"{lit}\")")
    high = sum(1 for h in hits if h[0] == 'HIGH')
    print(f"\n  {len(hits)} inline server identifiers ({high} HIGH) outside any named matcher")
    return 1 if high else 0

if __name__ == '__main__':
    sys.exit(main(sys.argv[1:] or ['YTLite.x', 'Settings.x', 'YTNativeShare.x']))
