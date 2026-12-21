#!/bin/bash
# Build an INSTRUMENTED YTLite and splice it into an already-cyan-patched IPA, replacing only
# YTLite.dylib. Much faster than re-running cyan (no submodule tweak rebuilds) and it keeps every
# other injected tweak byte-identical to the build under test.
#
#   tools/flagdbg-ipa.sh <patched-input.ipa> [output.ipa]          # MODE=flag (default)
#   MODE=post tools/flagdbg-ipa.sh <patched.ipa> [out.ipa]         # -DYTL_POST_DEBUG
#   MODE=release tools/flagdbg-ipa.sh <patched.ipa> [out.ipa]      # clean, runtime-gated logging
#
# The two instrumentations are separate builds with separate markers, and mixing them up wastes a
# whole install round -- so the marker each mode expects is ASSERTED on the built dylib and again
# on the spliced copy. A dylib that lacks its mode's marker is an instrument that will log nothing,
# which on device is indistinguishable from "the hook never fired" (AGENTS.md §8).
#
#   flag    -> FLAG_DEBUG=1           markers: FLAGRISK   (flag-hazard sweep, tools/flagsweep.sh)
#   post    -> -DYTL_POST_DEBUG       markers: YTLITE     (YTLDBG traces, read with `log stream`)
#   release -> no flags               markers: NONE       (the shipped build)
#
# `release` is here because a shipped build is now a diagnostic target in its own right: YTLLog
# compiles Error and Warn into release and gates them at RUNTIME (Settings -> About -> Log level),
# so a drift sweep can be run against the exact binary people are running instead of a debug build
# that may not reproduce the problem. For that mode the marker assertion is INVERTED -- finding a
# YTLITE string in a release dylib is the failure, and it is the same check the project ships by.
#
# cyan rewrites the tweak's CydiaSubstrate dependency to @rpath; a fresh Theos build still points
# at /Library/Frameworks, so we redo that one rewrite here. Signatures are invalidated on purpose
# -- re-sign the result before installing.
set -euo pipefail
IN="${1:?usage: [MODE=flag|post|release] tools/flagdbg-ipa.sh <patched.ipa> [out.ipa]}"
MODE="${MODE:-flag}"
case "$MODE" in
  flag)    BUILD_ARGS=(FLAG_DEBUG=1);                         MARKER=FLAGRISK; WANT=some; SUFFIX=flagdbg ;;
  # MARKER must be a string that exists IFF Debug-level logging compiled in. It used to be
  # YTLITE, the prefix of the old YTLDBG macro -- but the logger migration (Utils/YTLLog) retired
  # YTLDBG, so YTLITE stopped appearing in ANY build. That made the post check fail on a perfectly
  # good build and, far worse, made the release check pass vacuously: "0 YTLITE markers" was true
  # of a build with every Debug line compiled in. A safety net that cannot fail is not one.
  # "FIRE %s %s" is the hook-fire census line, a YTLLogD, so it is present exactly when Debug is.
  # Do NOT use "[YTL]" here: release ships Error and Warn, so that prefix survives on purpose.
  post)    BUILD_ARGS=(ADDITIONAL_CFLAGS=-DYTL_POST_DEBUG);   MARKER='FIRE %s %s'; WANT=some; SUFFIX=postdbg ;;
  release) BUILD_ARGS=();                                     MARKER='FIRE %s %s'; WANT=none; SUFFIX=release ;;
  *)    echo "!! MODE must be 'flag', 'post' or 'release' (got '$MODE')"; exit 1 ;;
esac
OUT="${2:-${IN%.ipa}_${SUFFIX}.ipa}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT

cd "$REPO"
# ${a[@]+"${a[@]}"} not "${a[@]}": macOS still ships bash 3.2, where expanding an EMPTY array
# under `set -u` is an unbound-variable error. MODE=release passes no build args at all.
make clean package DEBUG=0 FINALPACKAGE=1 ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"} >/dev/null
DEB=$(ls -t packages/com.dvntm.ytlite_*.deb | head -1)
echo "==> built $DEB (MODE=$MODE, expecting $([ "$WANT" = none ] && echo "NO" || echo "$MARKER") markers)"

MEMBER=$(ar t "$DEB" | grep '^data.tar')
case "$MEMBER" in
  *.xz)   ar p "$DEB" "$MEMBER" | tar xJ -C "$WORK" ;;
  *.gz)   ar p "$DEB" "$MEMBER" | tar xz -C "$WORK" ;;
  *.lzma) ar p "$DEB" "$MEMBER" | tar --lzma -x -C "$WORK" ;;
  *)      ar p "$DEB" "$MEMBER" | tar x  -C "$WORK" ;;
esac
DYLIB="$WORK/Library/MobileSubstrate/DynamicLibraries/YTLite.dylib"
[ -f "$DYLIB" ] || { echo "!! no YTLite.dylib in $DEB"; exit 1; }
marks=$(strings -a "$DYLIB" | grep -cF -- "$MARKER" || true)
if [ "$WANT" = none ]; then
  [ "$marks" -eq 0 ] || { echo "!! release dylib carries $marks $MARKER markers -- a debug flag leaked in"; exit 1; }
  echo "==> 0 $MARKER markers in the built dylib (clean release)"
else
  [ "$marks" -ne 0 ] || { echo "!! built dylib carries no $MARKER markers -- wrong MODE or a stale build"; exit 1; }
  echo "==> $marks $MARKER markers in the built dylib"
fi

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
vmarks=$(strings -a "$WORK/verify.dylib" | grep -cF -- "$MARKER" || true)
# In release the marker count cannot prove the swap landed (0 is also what the OLD dylib would
# give), so cmp against the freshly built one is the only real proof. It is the authoritative
# check in every mode -- the marker count just names the failure more usefully when it differs.
if [ "$WANT" != none ]; then
  [ "$vmarks" -ne 0 ] || { echo "!! swap did not land in $OUT ($MARKER missing from the spliced copy)"; exit 1; }
fi
cmp -s "$DYLIB" "$WORK/verify.dylib" || { echo "!! spliced dylib differs from the built one"; exit 1; }
echo "==> wrote $OUT (MODE=$MODE, $vmarks $MARKER markers, spliced copy byte-identical to the build)"
