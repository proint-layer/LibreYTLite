#!/usr/bin/env python3
"""Coverage-driven UI sweep for LibreYTLite -- command-line entry point.

The harness itself lives in tools/wdasweep/ (config, wda, device, tree, actions, journeys,
profiles, report, run). It was one 620-line file until the journeys -- the part that rots every
time YouTube moves a button -- became impossible to find in it. Keep edits in the module that
owns the thing you are changing; this file is only the front door.

    tools/wdadrive.py run                 # the whole plan
    tools/wdadrive.py explore             # dump the live accessibility tree
    ONLY=nav:queue,feed tools/wdadrive.py run
    LOGLEVEL=4 OUT=/tmp/sweep tools/wdadrive.py run
"""
import os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from wdasweep.run import main

if __name__ == "__main__":
    sys.exit(main())
