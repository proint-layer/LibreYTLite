#!/bin/bash
# Build an INSTRUMENTED YTLite and splice it into an already-cyan-patched IPA, replacing only
# YTLite.dylib. Much faster than re-running cyan (no submodule tweak rebuilds) and it keeps every
# other injected tweak byte-identical to the build under test.
#
#   tools/flagdbg-ipa.sh <patched-input.ipa> [output.ipa]          # MODE=flag (default)
#   MODE=post tools/flagdbg-ipa.sh <patched.ipa> [out.ipa]         # -DYTL_POST_DEBUG
#
# The two instrumentations are separate builds with separate markers, and mixing them up wastes a
# whole install round -- so the marker each mode expects is ASSERTED on the built dylib and again
# on the spliced copy. A dylib that lacks its mode's marker is an instrument that will log nothing,
# which on device is indistinguishable from "the hook never fired" (AGENTS.md §8).
#
#   flag -> FLAG_DEBUG=1              markers: FLAGRISK   (flag-hazard sweep, tools/flagsweep.sh)
#   post -> -DYTL_POST_DEBUG          markers: YTLITE     (YTLDBG traces, read with `log stream`)
#
# cyan rewrites the tweak's CydiaSubstrate dependency to @rpath; a fresh Theos build still points
# at /Library/Frameworks, so we redo that one rewrite here. Signatures are invalidated on purpose
# -- re-sign the result before installing.
set -euo pipefail
IN="${1:?usage: [MODE=flag|post] tools/flagdbg-ipa.sh <patched.ipa> [out.ipa]}"
MODE="${MODE:-flag}"
case "$MODE" in
  flag) BUILD_ARGS=(FLAG_DEBUG=1);                            MARKER=FLAGRISK; SUFFIX=flagdbg ;;
  post) BUILD_ARGS=(ADDITIONAL_CFLAGS=-DYTL_POST_DEBUG);      MARKER=YTLITE;   SUFFIX=postdbg ;;
  *)    echo "!! MODE must be 'flag' or 'post' (got '$MODE')"; exit 1 ;;
esac
OUT="${2:-${IN%.ipa}_${SUFFIX}.ipa}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

cd "$REPO"
make clean package DEBUG=0 FINALPACKAGE=1 "${BUILD_ARGS[@]}" >/dev/null
DEB=$(ls -t packages/com.dvntm.ytlite_*.deb | head -1)
echo "==> built $DEB (MODE=$MODE, expecting $MARKER markers)"

MEMBER=$(ar t "$DEB" | grep '^data.tar')
case "$MEMBER" in
  *.xz)   ar p "$DEB" "$MEMBER" | tar xJ -C "$WORK" ;;
  *.gz)   ar p "$DEB" "$MEMBER" | tar xz -C "$WORK" ;;
  *.lzma) ar p "$DEB" "$MEMBER" | tar --lzma -x -C "$WORK" ;;
  *)      ar p "$DEB" "$MEMBER" | tar x  -C "$WORK" ;;
esac
DYLIB="$WORK/Library/MobileSubstrate/DynamicLibraries/YTLite.dylib"
[ -f "$DYLIB" ] || { echo "!! no YTLite.dylib in $DEB"; exit 1; }
marks=$(strings -a "$DYLIB" | grep -c "$MARKER" || true)
[ "$marks" -ne 0 ] || { echo "!! built dylib carries no $MARKER markers -- wrong MODE or a stale build"; exit 1; }
echo "==> $marks $MARKER markers in the built dylib"

install_name_tool -change /Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate \
                          @rpath/CydiaSubstrate.framework/CydiaSubstrate "$DYLIB" 2>/dev/null

rm -f "$OUT"
cp "$IN" "$OUT"
# Resolve to an ABSOLUTE path before the cd below: zip runs from the staging dir, so a relative
# archive path would silently create a brand-new zip in there instead of updating ours.
OUT_ABS="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
mkdir -p "$WORK/stage/Payload/YouTube.app/Frameworks"
cp "$DYLIB" "$WORK/stage/Payload/YouTube.app/Frameworks/YTLite.dylib"
( cd "$WORK/stage" && zip -q "$OUT_ABS" "Payload/YouTube.app/Frameworks/YTLite.dylib" )

# Prove the swap actually landed -- this is exactly the failure mode the line above fixes.
unzip -p "$OUT_ABS" "Payload/YouTube.app/Frameworks/YTLite.dylib" > "$WORK/verify.dylib"
vmarks=$(strings -a "$WORK/verify.dylib" | grep -c "$MARKER" || true)
[ "$vmarks" -ne 0 ] || { echo "!! swap did not land in $OUT ($MARKER missing from the spliced copy)"; exit 1; }
cmp -s "$DYLIB" "$WORK/verify.dylib" || { echo "!! spliced dylib differs from the built one"; exit 1; }
echo "==> wrote $OUT (MODE=$MODE, $vmarks $MARKER markers verified in place)"
