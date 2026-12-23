# AGENTS.md — LibreYTLite

This file orients human and AI contributors working in this repo. Read it before making changes.

## 1. What this project is

LibreYTLite is a clean, **from-source** open fork of [YTLite](https://github.com/Dayanch96/YTLite), an iOS tweak that patches the stock YouTube app to add ad-blocking, background playback, quality/speed unlocks, and UI cleanup. It is written in Objective-C using **Theos + Logos** and is injected into a decrypted YouTube IPA for sideloading (rootless-capable).

**Philosophy — from source, no DRM.** The fork is branched from the last MIT-licensed release of upstream YTLite (`Copyright (c) 2023 dayanch96`, see `LICENSE`) before that project went closed-source. The closed 5.x line ships a separately-injected DRM binary and obfuscates its identifier strings with XOR encoding. This fork deliberately contains **only buildable source** — no pre-built blobs, no DRM, no obfuscation — so the entire tweak can be audited and compiled by anyone. When adding code, never introduce a pre-compiled binary dependency or anything that can't be built from source in CI.

Note the internal name is still `YTLite`: the tweak target, the `com.dvntm.ytlite` package/defaults suite, and the `YTLite.bundle` resource bundle all keep the upstream names for drop-in compatibility. "LibreYTLite" is the fork's public identity only.

## 2. Repo layout

```
YTLite.x            Main tweak — all runtime/player/feed/ad hooks (~3700 lines)
Settings.x          In-app settings UI (hooks YTSettingsSectionItemManager etc.)
Sideloading.x       Keychain access-group + bundle-ID patching for sideloaded IPAs
YTNativeShare.x     Native iOS share sheet integration
YTLite.h            Shared header: LOC/ytlBool macros + private class/method decls
YouTubeHeaders.h    Imports of PoomSmart YouTubeHeader classes used across the tweak
YTLite.plist        Logos filter — loads only into com.google.ios.youtube
Makefile            Theos build config
control             dpkg control (package com.dvntm.ytlite)
Utils/
  YTLLog.{h,m}            The logger: levels + categories, os_log + file sink (see §9)
  YTLUserDefaults.{h,m}   Settings store (NSUserDefaults suite) + registerDefaults
  NSBundle+YTLite.{h,m}   ytl_defaultBundle lookup backing LOC()
  Reachability.{h,m}      Network reachability helper (vendored — leave as-is)
layout/Library/Application Support/YTLite.bundle/
                    Localization (.lproj/Localizable.strings) + assets, staged into the package
tweaks/             Optional features as git submodules (see .gitmodules)
tools/              Build + on-device verification harnesses (§8)
  flagdbg-ipa.sh    Splice a freshly built dylib into an already-patched IPA
                    (MODE=flag | post | release), asserting the right markers landed
  wdadrive.py       CLI front door for the WebDriverAgent UI sweep
  wdasweep/         …and the harness behind it, one concern per module:
                    config, wda (HTTP + session), device (devicectl file I/O +
                    the log gate), tree, actions (selectors + gestures),
                    journeys, profiles, report, run
  flagsweep.sh      Launch-only flag sweep; pipcold/piphunt: PiP capture
.github/workflows/build.yml   CI: build tweaks + inject into IPA
```

`YTClean/`, `HANDOFF.md`, `*.ipa`, `*.deb`, and `.theos/` are gitignored local artifacts (not in the repo). If you have a local `HANDOFF.md`, ignore it — it is a stale pre-fork plan (it predates the rename of `Tweak.x` → `YTLite.x`, the switch from azule → cyan, and iSponsorBlock replacing a hand-written SponsorBlock).

## 3. Architecture

**Logos hooks.** Behavior is added by `%hook <Class> … %end` blocks with `%orig` to call through, `%new` for injected methods/properties, and a single `%ctor` (bottom of `YTLite.x`) for load-time setup. Private YouTube classes/selectors not covered by the YouTubeHeader project are forward-declared in `YTLite.h` / `YouTubeHeaders.h`. `Sideloading.x` wraps its hooks in a `%group` that is `%init`-ed only when running sideloaded.

**Settings pattern — `ytlBool()`.** All feature flags live in `YTLUserDefaults` (suite `com.dvntm.ytlite`). `YTLite.h` defines the accessors used everywhere:
- `ytlBool(@"key")` / `ytlInt(@"key")` — read
- `ytlSetBool(v,@"key")` / `ytlSetInt(v,@"key")` — write

Every hook guards its effect on a flag, e.g. `if (ytlBool(@"noAds")) …`. Defaults are declared once in `-[YTLUserDefaults registerDefaults]`.

The settings screen is built in `Settings.x` by `-[YTSettingsSectionItemManager updateYTLiteSectionWithEntry:]`. Simple toggle rows use the `%new` helper `-[YTSettingsSectionItemManager switchWithTitle:key:]`, which binds a switch to a defaults key. Multi-choice rows (rate, quality, startup tab, language) are **not** switches — they use `detailTextBlock`/`selectBlock` and push a `YTSettingsPickerViewController`. Some whole sections are gated behind `ytlBool(@"advancedMode")`.

**Localization — `LOC()`.** `LOC(@"Key")` resolves against `NSBundle.ytl_defaultBundle` (the injected `YTLite.bundle`). Keys are self-documenting English identifiers; strings live in `layout/Library/Application Support/YTLite.bundle/<lang>.lproj/Localizable.strings`. To list all keys in use: `grep -o 'LOC(@"[^"]*")' *.x`.

**Optional tweaks as submodules.** Bundled features that are their own upstream projects are git submodules under `tweaks/` (see `.gitmodules`): PoomSmart's `YouGroupSettings`, `Return-YouTube-Dislikes`, `YTABConfig`; `DontEatMyContent` (therealFoxster); `iSponsorBlock` (Galactic-Dev); and `Alderis` (hbang — the color-picker framework iSponsorBlock depends on). They are built independently and injected alongside the main tweak — the core `YTLite` tweak does not link against them.

**Branch layout.** `main` is the lean default. The 4K/high-bitrate + in-player quality-switcher tweaks — `YTUHD`, `YouQuality`, and their shared `YTVideoOverlay` library (both consumers need it at runtime) — were pruned from `main` and live on the **`full`** branch, along with their CI build steps and `enable_*` inputs. Land core fixes on `main`; to propagate them to `full`, **cherry-pick** those commits — do *not* `git merge main` into `full`, which would replay the prune commit and delete the tweaks again. Keep tweak-set changes (adding/removing an optional tweak) branch-specific. `YouGroupSettings` stays on `main` — it's the settings-grouping dependency of the PoomSmart tweaks that remain (RYD/DontEatMyContent), not standalone.

## 4. Build & inject workflow

**Prerequisites (local):** a working [Theos](https://theos.dev) install (`$THEOS` set), the **iOS 16.5 SDK** in `$THEOS/sdks`, and these header sources where the build expects them:
- PoomSmart's YouTubeHeader cloned to `../YouTubeHeader` (relative to repo root)
- protobuf `v3.25.8` cloned to `../protobuf`
- For optional tweaks: PoomSmart's `PSHeader` in `$THEOS/include/PSHeader` (and YouTubeHeader copied into `$THEOS/include/`)

**Build the core tweak:**
```bash
git submodule update --init --recursive     # only if building optional tweaks
make clean package DEBUG=0 FINALPACKAGE=1    # → packages/com.dvntm.ytlite_*.deb
```
Makefile facts: `TWEAK_NAME = YTLite`, `ARCHS = arm64`, target `iphone:clang:latest:13.0`, `-fobjc-arc`, `-DTWEAK_VERSION` from `PACKAGE_VERSION`, and `YTLite_FILES = $(wildcard *.x Utils/*.m)` (new `.x` files at the root and `.m` files in `Utils/` are picked up automatically). Pass `ROOTLESS=1` for the rootless package scheme.

**Inject into a YouTube IPA with cyan** (asdfzxcvbn's pyzule-rw). Each deb/dylib/framework is a separate `-f` argument:
```bash
cyan --overwrite -i youtube.ipa -o LibreYTLite.ipa \
  -f packages/com.dvntm.ytlite_*.deb \
     tweaks/YTABConfig/packages/*.deb  ...other tweak debs... \
     tweaks/iSponsorBlock/packages/*.deb \
     tweaks/Alderis/libcolorpicker.dylib \
     tweaks/Alderis/.theos/obj/install_Alderis.xcarchive/Products/Library/Frameworks/Alderis.framework
```

**Open-in-app scheme (`libreyt://`)** — the `YTAppDelegate application:openURL:sourceApplication:annotation:` hook only fires if the app actually registers the `libreyt` URL scheme. cyan can't *append* to an array key without clobbering it, so after the inject, safe-append the scheme to `CFBundleURLTypes` (this preserves YouTube's own schemes — critically `com.google.sso.*`, the OAuth scheme login needs):
```bash
d=$(mktemp -d); (cd "$d" && unzip -q /abs/path/LibreYTLite.ipa "Payload/YouTube.app/Info.plist" \
  && plutil -insert CFBundleURLTypes -json '{"CFBundleURLName":"com.libreyt.openinapp","CFBundleURLSchemes":["libreyt"]}' -append "Payload/YouTube.app/Info.plist" \
  && zip -q /abs/path/LibreYTLite.ipa "Payload/YouTube.app/Info.plist")
```
Do NOT set a different bundle id for it — Sideloadly's automatic bundle id already mangles for coexistence, and keeping the base id lets the build update in place (login survives). The scheme is what the redirect keys off, not the id. (The GitHub Actions `package` job needs this same post-inject step.)

iSponsorBlock is special: build `tweaks/Alderis` first, copy its `libcolorpicker.dylib` into `$THEOS/lib` **before** building `tweaks/iSponsorBlock`, and inject **both** `libcolorpicker.dylib` and `Alderis.framework` alongside the iSponsorBlock deb or it crashes on launch. (Alderis' `lcpshim`/libcolorpicker needs the `Preferences` private framework, which only exists in Theos' 16.5 SDK, not the Xcode SDK.)

**GitHub Actions path (`.github/workflows/build.yml`)** — the supported/reproducible build. `workflow_dispatch` inputs: `ipa_url` (decrypted YouTube IPA), `display_name`, `bundle_id`, and `enable_*` toggles per optional tweak. Two jobs:
1. **build** (macOS): installs deps, restores/pins Theos at `9bc73406…`, fetches the 16.5 SDK, clones YouTubeHeader/protobuf, `make package` for `YTLite`, then conditionally builds each enabled submodule tweak (plus its deps) and uploads all `*.deb`/`*.dylib`/`*.framework` as an artifact.
2. **package** (macOS): downloads the artifacts + the user's IPA, `pipx install`s cyan, and injects everything into the final IPA. Mirror this job structure when adding a new optional tweak.

## 5. Adding a hook or a setting

Adding a **hook**: forward-declare any unknown class/selector in `YTLite.h` (or import it via `YouTubeHeaders.h` if PoomSmart's headers already cover it), add a `%hook … %end` block in `YTLite.x` under the relevant section banner, and gate its effect behind `ytlBool(@"yourKey")` so it can be toggled.

Adding a **setting** end-to-end:
1. Register its default in `-[YTLUserDefaults registerDefaults]` (`Utils/YTLUserDefaults.m`).
2. Add a toggle row in the right section of `Settings.x`, e.g. `[self switchWithTitle:@"YourTitleKey" key:@"yourKey"]` (or a `detailTextBlock`/`selectBlock` row for a multi-choice setting).
3. Add `YourTitleKey` (and its `…Desc` description key, if used) to `layout/Library/Application Support/YTLite.bundle/en.lproj/Localizable.strings`.
4. Read it in the hook with `ytlBool(@"yourKey")`.

**Every commit must build.** Never commit or push code that doesn't compile. Before committing, run `make clean package DEBUG=0 FINALPACKAGE=1` (see §4) and confirm it finishes with **zero errors and zero warnings** — `-Werror` is on (see §6), so a warning *is* a failed build. Every commit on `main` must leave the tree in a buildable state: if a change spans multiple commits, keep each one compilable, not just the last. Release builds must also be clean of diagnostics — no `[YTLITE]` strings in the shipped dylib (build without `-DYTL_POST_DEBUG`).

**Comment the gnarly bits — explain the WHY and the traps, not the what.** This codebase deliberately over-documents its hard-won parts, and contributions (human or LLM) are expected to keep that up. The house style is set by the code itself and stated in the git history — see commits `a147659` ("HolyC-style comments on the gnarly bits") and `f3441e9` ("human/LLM-friendly comments"): a blunt, first-person voice that captures the *reason* a hook exists and the *trap* that bites you, not a restatement of what the line literally does. When you add or change a non-obvious hook, leave a war-story comment so the next contributor doesn't have to re-derive it from a device session — the race/ordering quirk, the version-specific class name, the `%orig` you must (or must not) call, the thing that looks removable but isn't. Group new hooks under the right `// ===` feature section banner in `YTLite.x`, and if you add or move a section, update the section-map header at the top of the file. Self-evident code needs no comment; a subtle gesture-arbitration, a class-cluster gotcha, or an EML byte-scan earns a paragraph.

## 6. Hard-won gotchas

- **EML / ASDK identifiers drift between YouTube versions — match broadly.** Feed cells, ads, and buttons are EML `elementRenderer`s (YouTube 19+); identify them by substring-scanning `-[… description]` against **arrays of candidate fragments** (see `isAdElementRenderer` and the `adStrings` / shorts arrays), not exact equality. Ads also expose `compatibilityOptions.hasAdLoggingData` — check that too. Never hardcode a single full identifier; it will break on the next app update.
- **Gesture recognizers on feed cells must be coordinated and scroll-gated, and a long-press must out-arbitrate YouTube's own cell-tap.** Injected long-presses on an `_ASDisplayView` (community posts) compete with YouTube's tap that opens the post detail page. All injected recognizers share the `YTLGestureCoordinator` delegate: it returns `YES` from `shouldRecognizeSimultaneouslyWithGestureRecognizer:` (so our gesture never blocks a native one) **and** `YES` from `shouldBeRequiredToFailByGestureRecognizer:` scoped to *tap-vs-long-press only* — that makes YouTube's cell-tap wait for our long-press to fail, so when the long-press wins (menu opens) the tap never fires and the app doesn't navigate on finger-lift; a quick tap fails the long-press instantly, so normal tap-to-open-post still works. `ytlConfigureLongPress()` also sets `cancelsTouchesInView = YES`, `delaysTouchesBegan/Ended = NO`, `minimumPressDuration = 0.4`; `postManager:` additionally disables ancestor tap recognizers for 0.6s (`ytlSuppressAncestorTaps()`) as belt-and-suspenders. Always bail out of the handler when an enclosing scroll view `isDragging`/`isDecelerating` (`ytlEnclosingScrollActive()`) so a scroll-stopping touch isn't misread as an interaction. **Lesson: don't try to hijack YouTube's cell-tap to open the viewer — use a long-press menu (as paid YTLite 5.x does); the failure-requirement is what reliably suppresses the stray navigation.** Build with `ADDITIONAL_CFLAGS="-DYTL_POST_DEBUG"` to get `ytlDumpRecognizers()` output (the full recognizer tree at long-press time) when diagnosing gesture issues.
- **Google image CDN: rewrite to `=s0` for full-res.** ggpht / googleusercontent URLs carry a size/crop token after the first `=` (e.g. `=s800-c-fcrop64=…`). Replace the whole token with `=s0` (original, uncropped) via `ytSizedURLString()` / `ytMaxResURLString()`; use `=s2048` for a fast progressive preview. Leave non-Google URLs (`i.ytimg.com`, `/vi/` video thumbnails) untouched.
- **Photos save needs read-write authorization.** This app's Info.plist has no `NSPhotoLibraryAddUsageDescription`, so the shared save path (`ytlEnsurePhotosAuth`) requests `PHAccessLevelReadWrite` (with the pre-iOS-14 fallback) before `performChanges:`, and saves the original downloaded **bytes** via `addResourceWithType:` — not `creationRequestForAssetFromImage:` (which re-encodes and fails with `PHPhotosErrorInvalidResource` 3302) and not `UIImageWriteToSavedPhotosAlbum` (needs the missing add-only key).
- **Community-post images load lazily — capture URLs at feed time.** A multi-image post's attachment is an EML `elementRenderer` (not a plain image array), and its images render lazily so they aren't reachable from the view tree when tapped. `ytlScanAndCacheImages()` (called from the `YTIElementRenderer` `elementData` hook, cheaply gated on the `fcrop64` byte marker) parses the raw EML bytes and caches the ordered, `=s0`-normalized URL group in `gYTLImageGroups`; the tap handler looks the tapped URL up to page the whole set in `YTLImageViewer`.
- **The "queue" is a from-scratch reimplementation — YouTube's native queue is server-locked.** "Add to queue" / "Play next in queue" is Premium-gated *server-side*: for a non-Premium account the server delivers those buttons with an upsell command inside a generic `YTICommand` (no client-side queue handler ever fires), so it can't be unlocked by flipping flags or hooking a handler. Instead `enableQueue` gives us our own queue: a long-press on a feed video cell (`YTVideoWithContextNode`, attached in `setKeepalive_node:`) reads the 11-char videoID straight from the cell's thumbnail URL (`i.ytimg.com/vi/<ID>/…`, via `ytlVideoIDFromThumbnailURL`), stores it in the in-memory `YTLQueueManager`, and `%hook YTPlayerViewController playbackControllerDidFinishPlayback:` auto-plays the next one. Playback (`ytlPlayVideoID`) fires a `YTCommandResponderEvent` built from `[YTICommand watchNavigationEndpointWithVideoID:]` handed the live player as first responder — this plays in-place and, crucially, **works while backgrounded** (the old `vnd.youtube://<ID>` deep-link is blocked when backgrounded and now survives only as a last-ditch fallback). A long-press "View queue (N)" opens `YTLQueueViewController`, a bottom-sheet table (tap-to-play, swipe-remove, drag-reorder, clear) that stands in for the native "Up next" panel. The cells' own native long-press menu is AsyncDisplayKit-internal (`_ASCollectionViewCell`, fires only from a live gesture) so it can't be re-triggered from our sheet — its actions stay on the cell's ⋯ button.
- **Stripping the share `si=` identifier means hooking two divergent paths — and `UIPasteboard` is a class cluster.** The `noShareChunk` feature (SHARE LINK PRIVACY section) removes YouTube's per-share `si=` tracking token from links you share, without replacing the share sheet (unlike `nativeShare`). "Copy link" is ELM-driven and lands the URL on the clipboard as a plain **string**, so an NSURL-typed sharer hook never sees it. Critically, `[UIPasteboard generalPasteboard]` returns a private **`_UIConcretePasteboard`** whose setters override the public class's — so `%hook UIPasteboard` instance hooks **never fire** for the real pasteboard. Hook **`_UIConcretePasteboard`** instead (confirmed via a `+generalPasteboard` class probe). We scrub `si` there across the setter surface (`setString:` is the one copy-link uses) via `ytlStringStripSi`, a regex gated to youtube links carrying an `si` param. Messages/Mail/system-sheet still use the legacy `YT*Sharer` composers, whose `shareObjectWithID:…:URL:…` NSURL arg we clean with `NSURLComponents`. Lesson for any clipboard interception: hook the concrete class, not `UIPasteboard`.
- **You cannot wrap a `%hook`/`%new` block in a C `#if`.** Logos preprocesses `%`-directives *before* the C preprocessor runs, so it emits a trampoline declaration that `#if defined(YTL_POST_DEBUG) … %hook … %end … #endif` then guts in release builds → `_logos_meta_method$… has internal linkage but is not defined` (`-Werror,-Wundefined-internal`). Put the `#if` *inside* the method body, or leave the hook unconditional and no-op its effect — never gate the `%hook` itself.
- **`YTL_POST_DEBUG` compile flag** enables `[YTLITE]`-prefixed diagnostics: `YTLDBG(...)` maps to `os_log(… "%{public}@" …)` (plain `NSLog` redacts dynamic values as `<private>`, and `%{public}@` is rejected by `-Werror` outside `os_log`). Off in release; build with `ADDITIONAL_CFLAGS="-DYTL_POST_DEBUG"` to trace feed/post capture, then read on device with `log stream --predicate 'eventMessage CONTAINS "YTLITE"'`.
- **`-Werror` is on.** Warnings fail the build: no deprecated-API calls, no unused code/variables/parameters. Clean up dead branches and unused locals before committing.

## 7. Reverse-engineering the current YouTube binary

Identifiers change across YouTube releases, so re-derive them from the actual binary rather than trusting old constants:
- `ipsw macho info --objc <YouTube binary>` — dumps the Objective-C class/protocol/method layout (the primary way to confirm a class name, selector, or property before hooking it). `otool` (`-ov`, `-L`, `-s __TEXT __cstring`) covers ObjC sections, linked libraries, and embedded C strings.
- Cross-check against PoomSmart's YouTubeHeader, which tracks many of these across versions.
- **Decompiler output stays off this repo.** Analysis databases, exported pseudocode, a decompiled
  corpus — keep them local (`~/ghidra-projects`, a scratch dir, anywhere gitignored). This is a
  public repo whose stated position is "only buildable source, no blobs" (§1), and decompiled
  YouTube code is Google's copyrighted work: committing it would be redistributing their binary in
  another form. Short excerpts inside an RE note, to explain a specific finding, are a different
  thing and are what `re/*.md` is for — a wholesale dump is not. The useful durable artifact is the
  *finding*, written down; the decompilation is working material that regenerates on demand and is
  invalidated by the next YouTube release anyway.
- **Static absence is NOT evidence of deadness — three kinds of member are invisible to a dump.**
  Burned three times in one night, each time while "proving" a working feature was broken:
  1. **Protobuf (`GPBMessage`) accessors** are `@dynamic`, resolved from the descriptor at
     runtime. `YTIPlaylistPanelRenderer_PlaylistPanelVideoSupportedRenderers` has one method
     (`+descriptor`) and zero ivars, yet `setValue:forKey:@"playlistPanelVideoRenderer"` is
     correct — the field name is in the binary as a descriptor string, not as a selector.
     **But a `foo`/`hasFoo` pair is not proof that `foo` IS a field.** Some of these are
     hand-written read-only convenience getters over a nested path, and they are indistinguishable
     from real fields at the call site. `-[YTIWatchNextResponse singleColumnPlaylistPanelRenderer]`
     (`0x10438ea88`) is just `contents.singleColumnWatchNextResults.playlist.playlist`, and its
     `has…` twin (`0x10438f67c`) tests `…playlist.rendererOneOfCase == 0x3049158`. There is no
     field of that name, so there is no generated setter and nothing for KVC to find: writing it
     needs the real path, ending in the oneof member (`setPlaylist:`).
     **Read the getter's body before trying to write a field.** Two attempts failed here —
     `setValue:forKey:` with `NSUnknownKeyException`, then `-setSingleColumn…:` with
     `unrecognized selector` — and the first was mis-explained in this very file as a KVC-vs-
     `@dynamic` resolver-ordering problem, which is a plausible mechanism that happens to be the
     wrong one. Two different exceptions with one cause; the decompile settles it in a minute and
     guessing from the symptom cost two device round-trips.
     Then **read the field back** (`has…`) rather than assuming the write landed — GPB
     auto-creates intermediate submessages but only attaches them to the parent once a field is
     set, and a silent no-op otherwise looks exactly like a gate refusing you further downstream.
     Also note the app may only ever *read* something it never writes, so no setter call site will
     appear in the binary either way.
  2. **Server-delivered EML identifiers** (`id.ui.backstage.post`, …) arrive in the response
     payload and are assembled into node descriptions at runtime. *All four* fragments of
     `ytlDescIsPost` are absent from the 21.36.6 binary while the matcher works on device.
  3. **System-framework members** (`UIImageView`, `_UIConcretePasteboard`,
     `AVSampleBufferDisplayLayer.requiresFlushToResumeDecoding`) live in other images.
  The maps in `~/.local/share/ytlite-re/` and `tools/{hookaudit,kvcaudit,idlint}.py` are
  excellent at the converse — a class or selector that *is* present is really there, and a
  renamed one is really renamed (that is how `ELMController` was caught). Use them to find
  candidates, never to pronounce something dead. **Only a runtime log settles deadness** (§8),
  which is what the hook-fire census exists for.

- Do **not** try to lift identifiers from the closed YTLite 5.x binary: it XOR-obfuscates its strings, so they won't appear in a plain dump. Rebuild them from the clean, live YouTube binary instead — consistent with this fork's from-source, no-obfuscation stance.

## 8. Instrument-and-verify — the pipeline for any hook or feature

**A hook that compiles is not a hook that works.** Logos + `-Werror` only prove the code is well-formed — nothing about whether the selector exists on the class at runtime, whether the hook fires, or whether it does the right thing. This tweak has repeatedly shipped hooks that silently never ran: a selector that was renamed/removed (`loadWithPlayerTransition:playbackConfig:` off `YTPlayerViewController`), a class cluster where the real object is a private subclass (`UIPasteboard` → `_UIConcretePasteboard`), a callback that simply doesn't fire. **Static verification proves a hook _can_ fire; only an on-device log proves it _does_.** Treat every new hook or behavior change as unverified until you've watched it in the log — and never tell the user something is "fixed" on the strength of a compile.

The loop for a new hook / feature / bug fix:

0. **Trace what fires.** Build with `-DYTL_POST_DEBUG` and exercise the flow you care about — the **DYNAMIC-ANALYSIS TRACE** section in `YTLite.x` logs every ELM command (`-[ELMController handleCommand:]`), command-responder-event `send`, and player-overlay insert as `TRACE …` lines (inert passthroughs in release). That map — "tap X → command Y with payload Z" — tells you which dispatcher/callback your feature actually hangs off, so step 1 starts from a real target instead of a guess. Extend the trace section with another choke point if your area isn't covered.
1. **RE first.** Before writing a `%hook`, confirm the class **and the exact selector** exist in the current binary's dump (§7; grep `-[Class selector]` / `+[Class selector]`). If it's a rename or a class cluster, find the real target. Don't trust an old header, an upstream-inherited hook, or a name that "looks right" — re-derive it. (See `HOOK_AUDIT.md` for what happens when you don't: a pile of silent dead hooks.)
2. **Instrument.** Put a `YTLLogD(...)` / `YTLLogT(...)` call (§9 — picking the level is part of the contract) at the decision points of the new code — the hook entry (did it fire at all?), the branch taken, the values read, the action taken. Log the *why*, not just "reached here".
3. **Dynamic RE build.** `make clean package DEBUG=0 FINALPACKAGE=1 ADDITIONAL_CFLAGS="-DYTL_POST_DEBUG"`, inject, install.
4. **Read the log on-device.** `log stream --predicate 'eventMessage CONTAINS "YTLITE"'` (or Console.app filtered on `YTLITE`). Confirm the hook fires and the branches/values are what you expected. **A line you expected but don't see means the hook didn't fire — go back to step 1**, don't paper over it.
5. **Ship clean.** Rebuild *without* `-DYTL_POST_DEBUG` (Info/Debug/Trace compile to nothing) and confirm **0 `[YTLITE]` strings** in the shipped dylib. Leave the log calls in the source — they cost nothing in release and are the instrumentation for the next change.

Jumping straight to a clean build and asserting "fixed" is exactly how silent dead hooks ship. When in doubt, log it and look.

**Driving the UI.** `tools/wdadrive.py run` sweeps the app with WebDriverAgent — one *journey* per flag cluster, because a launch-only run never evaluates anything behind the watch page, the kebab, Shorts or settings. Edit the module that owns what you are changing: the journeys rot every time YouTube moves a button, and they live in `tools/wdasweep/journeys.py`, away from the plumbing. Two standing lessons are baked in: **verify a selector against a live tree before trusting it** (`eml.overflow_button` ceased to exist in 21.36.6 — the kebab is an accessibility *custom action* now, with no node of its own), and **never screenshot blind** — `/screenshot` captures the whole device, so a journey that wanders out of YouTube photographs whatever the user has open. `shot()` refuses unless the app under test is frontmost.

`set_log_level()` raises YTLLog's runtime gate by editing the defaults plist in the app container, so a sweep can instrument a build it did not compile — including a release build (§9). Zero `FLAGREAD` keys means the build has no `FLAGREAD`, not that the sweep reached nothing.

**Worked example — the ELM subsystem.** `re/ELM_RE.md` maps YouTube's ELM (Element) UI framework (the kebab menu, feed cells, cell long-press menus) and `re/ELMTrace.x` is a dedicated dynamic-validation harness for it (opt-in: `make package ELM_RE=1`; excluded from all normal builds). It also captures a step-1 lesson worth internalizing: **verify argument *types*, not just selectors.** The ELM command object crosses the C++/ObjC boundary as a `const void *` on `ELMController`/`ELMCommandResolver` — hooking it as `(id)` and messaging it crashes. `ipsw class-dump <MachO> --class '^Name$'` gives typed signatures; the plain `--objc` dump does not.

## 9. Logging — the contract

**Every new feature, hook or non-trivial function gets at least one log line.** Not as a favour to the next debugger: as the thing that makes §8's verify step possible at all, and the thing that catches a server-side change *before* a user reports a dead feature. A hook with no log line is a hook nobody can prove fires.

One logger: `Utils/YTLLog.{h,m}`, reached through `YTLite.h`. It replaces the three ad-hoc mechanisms that came before it (`YTLDBG` → os_log, `ytlPipEvent` → PiP file, `YTL_NOTE` → diag file), each of which had its own gate and its own sink — so picking one used to decide which *harness* could see your output. That is backwards. The question "how important is this line?" should pick the level; the transport is the logger's problem.

```objc
YTLLogE(YTLCatQueue, @"no player for videoID %@", vid);       // error
YTLLogW(YTLCatAds,   @"ad heuristic matched on string only"); // drift
YTLLogI(YTLCatQueue, @"queued %@ at %lu", vid, (unsigned long)idx);
YTLLogD(YTLCatMenu,  @"insert index %ld (fallback=%d)", idx, fb);
YTLLogT(YTLCatPost,  @"scan %lu bytes", (unsigned long)len);
```

### Pick the level by what the line *means*

| | | |
|---|---|---|
| **Error** | we are broken | a selector vanished, a cast failed, a required object was nil. A feature *cannot* work. Someone must fix code. |
| **Warn** | drift | it still works, but YouTube's data or shape isn't what we expect — a heuristic that stopped matching, a fallback that had to be taken. **This is the level that catches a server-side change before a user does.** |
| **Info** | a user-visible action happened | queued a video, suppressed a row, saved an image. One line per user action, not per frame. |
| **Debug** | the branch taken and the values behind it | the "why did it do that" level. |
| **Trace** | hot paths | per-element, per-frame, per-cell. Assume thousands per minute. |

Choose by meaning, not by how interesting the line felt while you were debugging. The common mistake is logging a hot path at Info because it was the line you cared about that day; it then drowns every real event in a release capture.

### Categories

`YTLCatCore/Ads/Queue/PiP/Post/Menu/Share/Shorts/Player/Settings/Sideload`. They exist so a sweep can say "only ads" without rebuilding. A Trace-level sweep over the whole tweak is thousands of lines a minute — narrowing to one category is what makes Trace usable. Adding one means editing the `YTLLogCat` enum *and* `kYTLLogCatNames` in `YTLLog.m`; they are positional and a mismatch mislabels every line.

### What release does

Release compiles in **Error and Warn only**, and both are **silent until the `logLevel` setting is raised** (Settings → About → Log level, or the `logLevel` key in the `com.dvntm.ytlite` suite). Info/Debug/Trace are compiled out entirely — the macro expands to `((void)0)`, so the format string and its arguments never reach the compiler and the literals can't survive in the binary. `-DYTL_POST_DEBUG` or `FLAG_DEBUG=1` raises the floor to Trace and the default level to Trace together.

A watch may legitimately buy its evidence with work the normal path skips — `isAdElementRenderer` short-circuits on the structural answer in a normal run, and stops short-circuiting only when ads logging is switched on, because comparing two detectors means computing two detectors. Gate that on `ytlLogEnabled(...)`, never on a compile flag: the whole point is that the person sweeping already has the build installed.

That runtime gate in release is not decoration. **The PiP freeze was a release-only intermittent that no debug build ever reproduced** — `ytlPipEvent`'s runtime gate is the only reason it was ever captured. Keep that property: never make a level's *presence* in release depend on a compile flag that a shipped build can't have.

Output goes to **both** os_log and `Documents/YTLite.log`, so live-streaming (`log stream --predicate 'eventMessage CONTAINS "[YTL]"'`) and harness-pull stop being different decisions:

```
12-17 10:42:03.118 WRN ads      YTLite.x:772   ADHEUR structOnly=14 stringOnly=0 both=31
```

### Two traps, both already paid for

- **The floor is `#define`d in plain integers (`YTL_LVL_*`), never the `YTLLogLevel` enum.** The preprocessor cannot see enum values: an unknown identifier in an `#if` evaluates to `0`, so `#if YTL_LOG_FLOOR >= YTLLogLevelInfo` silently becomes `0 >= 0` — always true — and **every level compiles into release while the source looks perfectly correct**. This shipped in the first draft and was caught only because the release dylib still contained an Info-level format string.
- **The registered default and the code fallback must be the same macro** (`YTL_LOG_DEFAULT_LEVEL`). `registerDefaults` registers it and `ytlLogRefreshSettings()` falls back to it when the key is absent. An earlier draft hardcoded `0` in one and Trace in the other, so a `-DYTL_POST_DEBUG` build compiled every level in and then sat **completely silent** — and no compile-time check could see it, because all the strings were present in the binary.

- **A variable read only by a compiled-out log line is `-Werror` dead in release.** Counters that exist for a `YTLLogD` tally become "set but not used" the moment Debug compiles to `((void)0)`, and §6's `-Werror` turns that into a failed build — in release only, so a debug build won't warn you. Every counter a Debug line reads must also appear in a Warn line, or not exist. (Found the honest way, by the release build refusing to compile.)

The first two are the same lesson: *the presence of a string in the binary does not mean the line can be emitted.* Check the level you expect actually appears in a run, the way §8 says — not that it compiled.
