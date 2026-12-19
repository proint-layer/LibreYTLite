#!/usr/bin/env python3
"""Check every KVC key the tweak uses against the real class/ivar/method maps.

A wrong KVC key is a silent nil on read, or an NSUnknownKeyException on write. Neither
shows up at compile time, so this is the only cheap check there is.

READ THIS BEFORE BELIEVING A HIT. Three kinds of member are INVISIBLE to the static maps,
and all three will report as "exists nowhere" while working perfectly at runtime:

  1. Protobuf (GPBMessage) accessors -- @dynamic, resolved from the descriptor at runtime.
     YTIPlaylistPanelRenderer_PlaylistPanelVideoSupportedRenderers has exactly one method
     (+descriptor) and zero ivars, yet setValue:forKey:@"playlistPanelVideoRenderer" is
     correct. Confirm by grepping the BINARY for the bare field name: descriptor strings
     are there even when no selector is.
  2. System-framework members -- AVSampleBufferDisplayLayer's requiresFlushToResumeDecoding
     lives in AVFoundation, not in the YouTube image these maps were built from.
  3. Server-delivered identifiers -- not members at all; they arrive in EML payloads.

So treat output as "worth a look", never as proof. Both findings on the first run of this
script were false positives of kinds 1 and 2.

Usage: python3 -I tools/kvcaudit.py YTLite.x Settings.x
"""
import re, sys, collections

D = '/Users/mukyoku/.local/share/ytlite-re/'
ivars  = {l.split('\t')[1] for l in open(D+'ivars.tsv',   encoding='utf-8') if l.count('\t') >= 1}
meths  = {l.split('\t')[2] for l in open(D+'methods.tsv', encoding='utf-8') if l.count('\t') >= 2}
KEY = re.compile(r'(?:ytlSafeValueForKey\(\s*\w+\s*,\s*|valueForKey:|forKey:)@"([^"]+)"')

def main(paths):
    keys = collections.defaultdict(list)
    for path in paths:
        for ln, line in enumerate(open(path, encoding='utf-8'), 1):
            if line.lstrip().startswith('//'): continue
            for k in KEY.findall(line):
                keys[k].append(f"{path}:{ln}")
    miss = []
    for k, sites in sorted(keys.items()):
        bare = k.lstrip('_')
        if bare in meths or k in meths or ('_'+bare) in ivars or k in ivars:
            continue
        miss.append(k)
        print(f"  NOT-IN-MAPS  {k:<34} {sites[0]}")
    print(f"\n  {len(keys)} distinct KVC keys, {len(miss)} not in the static maps.")
    print("  Each needs the three checks in this file's docstring before you call it a bug.")
    return 0

if __name__ == '__main__':
    sys.exit(main(sys.argv[1:] or ['YTLite.x', 'Settings.x']))
