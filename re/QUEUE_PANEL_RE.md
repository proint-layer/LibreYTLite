# The native queue and its panel — how it actually fits together

RE notes for YouTube **21.36.6**, written while making `nativeQueue` work. Re-derive before
trusting on another version (AGENTS.md §7). Everything here was either read out of the binary or
observed on device; where it is inference, it says so.

## Why this exists

We reimplemented the queue because "Add to queue" is Premium-gated. That gate is real, but it is
on the **menu command**, not on the queue: the server hands a non-Premium account an upsell
command where the real queue-add command would be, so no client handler ever fires. Everything
behind that is ordinary playback machinery that free accounts use for every playlist and mix.

## Three layers, fed from different places

The single most useful thing to understand, and the thing that cost the most rounds to learn:
**the queue, the panel's logic, and the panel's presentation are three separate objects**, and
filling the first does nothing for the third.

```
  DATA        YTQueueItemsController         -appendQueueItem: / -insertQueueItem:atIndex:
                                             built FIRST, before any panel exists
                 ▲ _queueItemsController
  LOGIC       YTQueueController
                 ▲ .queueController
              YTPlaylistPanelController      -shouldShowPlaylist      ← the gate
                                             -refreshPlaylistCollectionViewController
                                             -playlistPanelCollectionViewControllerWithParentResponder:
                 ▲ .playlistPanelController
              YTWatchController
                 │ .playlistPanelUpdateDelegate
                 ▼
  PRESENT     YTWatchNextResponseViewController   -updatePlaylistPanelContents:
              (owns `id.watch_next.view`, the area under the player)
```

Supporting cast: `YTPlaylistPanelActionCoordinator` holds the
`YTPlaylistPanelCollectionViewController`; `YTWatchViewController` is the
`YTPlaylistPanelControllerDelegate` (`playlistEngagementPanelWillCollapse`,
`isPlaylistMiniBarVisible`, `willMakeWatchNextRequest:`).

## Getting at the queue

`-appendQueueItem:` is an ordinary instance method. There is no permission to obtain, only an
instance to hold — so hold it:

```objc
%hook YTQueueItemsController
- (id)initWithQueueItems:(id)items { id s = %orig; if (s) gItems = s; return s; }
- (id)initWithQueueItems:(id)items omitUnplayableItems:(BOOL)omit { id s = %orig; if (s) gItems = s; return s; }
%end
```

Hook **both** initialisers; YouTube picks between them.

**Do not latch via `-[YTWatchController setPlaylistPanelController:]`.** That selector is in the
binary and *never fires* — the owning class assigns its `_playlistPanelController` ivar directly,
which no property hook can see. Construction cannot be bypassed that way; property setters can.

Items are `YTQueueItem`, built with `+queueItemWithPlaylistPanelVideoRenderer:` from a
`YTIPlaylistPanelVideoRenderer`. That renderer is a `GPBMessage` with **readwrite** `videoId`,
`navigationEndpoint`, `title`, `thumbnail`, `shortBylineText` — the readonly `videoId` and
`navigationEndpoint` you see in a class dump are the `YTClientBindingData` *protocol's*
declarations, not the class's. `navigationEndpoint` takes exactly the
`[YTICommand watchNavigationEndpointWithVideoID:]` we already build.

**Confirmed on device**: appending a client-built item works, `count 0 -> 1`, repeatedly.

### Ordering trap

`YTQueueItemsController` is constructed **before** `YTPlaylistPanelController`. Anything you want
to do to the panel at append time must be deferred — the panel is nil then. Observed:

```
.768  flushing 1 held video(s) (items-controller built)
.770  ACCEPTED (append, count 0 -> 1)
.771  panel latched
```

### The queue model

YouTube's queue holds the **currently playing video at `videoIndex`**, with "up next" after it.
Append into an empty queue and you get `count=1, videoIndex=0` — the one entry is both the current
item and the last, so `isEndOfPlaylist` correctly returns YES. Seed the now-playing video at index
0 first; then `count 1 -> 2` and `endOfPlaylist 1 -> 0`.

## The gate: `-[YTPlaylistPanelController shouldShowPlaylist]`

Read it rather than guessing at it. Method symbols are stripped from the symtab, so
`ipsw macho disass --symbol` cannot find it and `--re` wants a shared cache. **radare2 resolves it
from ObjC metadata**:

```
r2 -q -e scr.color=0 -c "ic YTPlaylistPanelController" <binary>   # -> 0x1016cebdc
r2 -q -e scr.color=0 -c "s 0x1016cebdc; pd 48" <binary>
```

The decisive part:

```
ldr  x8, [x19, 0xa0]     ; _playlistEngagementPanelSupportedRenderers
cmp  x8, 0
cset w9, ne
and  w22, w9, w10        ; w22 = (renderers != nil) && !w21
cbz  x8, <end>           ; nil -> skip the other branch, w20 stays 0
cbz  w21, <end>
   ...                   ; -> w20
<end>:
orr  w8, w22, w20        ; return (w22 || w20)
```

**Nil that ivar and both terms are zero: the method returns NO regardless of everything else.**
Offset `0xa0` = 160 in the ivar layout:

```
 48  _playlistPanelRenderer
 ...
152  _watchNextResponse
160  _playlistEngagementPanelSupportedRenderers   ← the gate
168  _delegate
192  _videoIndex
200  _queueController
```

So `watchNextResponse` is only an **indirect** input — it is what
`+playlistEngagementPanelSupportedRenderersWithWatchNextResponse:` consumes to produce the ivar.
And `playlistPanelRenderer` is **not** consulted at all: we installed one, confirmed non-nil, and
`shouldShowPlaylist` stayed 0.

Setting the ivar (KVC falls through to it, the property being readonly) flips the gate:
`shouldShow 0 -> 1`. **Confirmed on device.**

## Where it still stops

Gate open, queue populated, and the panel **still does not render**. A live accessibility dump of
the portrait watch page shows the ordinary related-videos area (`id.watch_next.view`, channel bar,
like/dislike, share) and nothing queue-shaped.

That fits the layering: `shouldShowPlaylist` is a question the presentation layer asks, and by the
time we answer differently, nobody is asking again. The push channel is
`-[YTPlaylistPanelUpdateDelegate updatePlaylistPanelContents:]`, implemented by
`YTWatchNextResponseViewController`.

**Established on device, in three readings that each corrected the last:**

1. `playlistPanelUpdateDelegate` read as nil at append time → "never wired". **Wrong.**
2. At watch setup, the delegate arrivesnon-nil: `updateDelegate=YTWatchNextResponseViewController`.
   The watch controller always gets a real presenter. What was nil was the *panel's* pointer, and
   only because we looked before it was set.
3. By the next watch setup the panel has it too: `panel already has a delegate
   (YTWatchNextResponseViewController)`. **Everything is wired. The delegate was never the gap.**

Two of those three "findings" were timing artifacts — state read before it was assigned. In a
layered construction sequence, *when* you read is part of *what* you read.

**And forcing the gate is a trap.** `%hook shouldShowPlaylist { return YES; }` works, and makes
`playlist_fab_view` ("Show Playlist Videos") appear on the watch page. Tapping it does nothing:
the gate only decides whether to OFFER the panel, and the collection view controller behind it is
still never built. A dead button is worse than no button, so the forcing hook was removed.

Flipping a decision is cheap and safe only when you also own what happens next. Here we owned the
question and not the answer.

**Superseded:** the note below said the delegate is nil.

```
native-queue: gate is open; updateDelegate=NIL (panel was never wired for this video)
```

With no server playlist, YouTube never connects the panel controller to the watch-next view
controller. The panel is not hidden — **it was never built**. There is no presentation layer to
talk to, so there is nothing to push contents into.

### Verdict on the panel

Not worth constructing. Building the presentation side means standing up
`YTPlaylistPanelCollectionViewController` and its coordinator ourselves and splicing them into the
watch-next view hierarchy — which is reimplementing the panel, except coupled to YouTube's private
view tree and therefore far more fragile across versions than `YTLQueueViewController`, which
already does the job and breaks on nothing.

**What the native queue is still good for is playback, not UI.** Items really are in YouTube's own
queue (`count 1 -> 2 -> 3` observed). The open question worth answering is whether YouTube's own
"next" advances through them once our paddle hijack is out of the way — if it does, `queuePaddles`
and the `playbackControllerDidFinishPlayback:` auto-advance can both go, which is a real
simplification. Test it by turning `queuePaddles` OFF with `nativeQueue` ON.

## Method lesson

Three device rounds went into testing inputs that `shouldShowPlaylist` does not read. Ten minutes
of disassembly named the one it does. **When behaviour depends on a decision inside someone else's
code, read the decision.** Device rounds are for confirming what the code says, not for guessing
what it might say — and the binary and r2 were available the whole time.

---

# CORRECTION (2026-12-19): the panel builds itself from the queue. One nil ivar blocks it.

**The "not worth constructing" verdict above is wrong.** It was reached by reading the
presentation side (`YTPlaylistPanelCollectionViewController` and friends) and concluding we would
have to build the panel's contents ourselves. We do not. YouTube builds them, from our queue
items, with its own converter. The whole feature is blocked on a single ivar being nil.

This was found by reading the procedures instead of their signatures, with two indexes built from
the Mach-O ObjC metadata (see "Tooling" below) that make any method readable by name in seconds.

## The data chain, read from the code

`-[YTPlaylistPanelController playlistPanelRenderer]` (0x1016d0760) **never reads its own
`_playlistPanelRenderer` ivar (0x30)**. That ivar is a decoy. It reads the queue controller:

```objc
- (YTIPlaylistPanelRenderer *)playlistPanelRenderer {
    p = [_queueController playlistPanel];                  // _playlistPanel, ivar 0x110
    [p setLocalCurrentIndex:[_queueController nowPlayingIndex] + [self offsetForHeaderItem]];
    [p setCurrentIndex:     [_queueController nowPlayingIndex] + [self offsetForHeaderItem]];
    [p setTotalVideos:      [_queueController totalVideosCount]];
    return [_queueController playlistPanel];               // tail call
}

- (YTIPlaylistPanelRenderer *)fullPlaylistPanelRenderer {  // 0x1016d0824
    copy = [[self playlistPanelRenderer] copy];
    [copy setContentsArray:
        [self playlistPanelContentsArrayFromQueueItems:[_queueController playbackQueueItems]]];
    return copy;
}
```

Read that second one again: **the panel's contents are built from `[_queueController
playbackQueueItems]`** — the very array our native-queue insert populates — by YouTube's own
`playlistPanelContentsArrayFromQueueItems:`. No server response is involved. We never needed to
synthesize panel content, and we never needed to impersonate a watch-next response.

## The one thing that is nil

`_playlistPanel` (`YTQueueController` ivar 0x110) is written in **exactly one place**:
`-[YTQueueController replacePlaylistFromPlaylistPanel:]` (0x1016e35c8, `str x0, [x19, #0x110]`).

The *add* path does not write it. `addItemsFromPlaylistPanel:response:atIndex:…` contains no store
to 0x110, and neither does the `insertQueueItems:atIndex:` route we currently use. So for a
singleton watch our inserts populate `playbackQueueItems` and leave `_playlistPanel` nil, and the
chain dies on the first hop:

```
[queueController playlistPanel]          -> nil
[panelController playlistPanelRenderer]  -> messages nil, returns nil
[panelController fullPlaylistPanelRenderer] -> [nil copy] = nil
                                             -> setContentsArray: on nil = no-op
                                             -> nil renderer
                                             -> collection VC never built
```

**This explains every symptom we chased for days**, and each one is now accounted for rather than
merely consistent:

| observed on device | cause |
|---|---|
| insertion works, `count 0 -> 1 -> 2 -> 3` | the add path populates `playbackQueueItems`, which is a different ivar |
| forcing `shouldShowPlaylist` summons a **dead** `playlist_fab_view` | the gate opened; there is no renderer behind it |
| panel's collection VC never built for a singleton | nil renderer, so nothing to build from |

## `shouldShowPlaylist`, in full

Re-read with ivars named (0x1016cebdc). The earlier note had the gate right; this is the rest:

```objc
- (BOOL)shouldShowPlaylist {
    BOOL isRQ = [MDXFeatureFlags.sharedInstance isPlaylistPerfectionQueueEnabled]
                  ? [_playlistID hasPrefix:@"RQ"] : NO;     // "RQ" = remote/cast queue
    BOOL mdxActive = NO;
    BOOL ok = (_playlistEngagementPanelSupportedRenderers != nil) && !isRQ;
    if (_playlistEngagementPanelSupportedRenderers != nil && isRQ)
        mdxActive = [[<MDX> sessionManager] hasActiveSession];
    if (ok || mdxActive) return YES;
    return [<singleton 0x101912e08> isFiniteQueueMode];     // fallback, previously unseen
}
```

`_playlistEngagementPanelSupportedRenderers` (0xa0) is derived from the watch-next response by the
class method `+playlistEngagementPanelSupportedRenderersWithWatchNextResponse:` (0x1016cda18).

## The shape of the fix

`_playlistPanel` only has to **exist**. It does not have to contain our videos — `fullPlaylistPanelRenderer`
overwrites `contentsArray` from the live queue items on every call. So an empty
`YTIPlaylistPanelRenderer` seeded once is sufficient, which is a far smaller and more durable
intervention than building panel contents.

Ordering matters, and so does the one hazard here: `replacePlaylistFromPlaylistPanel:` is the only
writer, and it *replaces* the queue (`loadPlaylistPanel:` wraps it and is likewise destructive —
it bails on a nil copy, then replaces, reloads shuffle state, resets continuations and the
prefetch counter, and updates the lock screen). **Seed before inserting, while the queue is still
empty**, never after — seeding afterwards would wipe the items we just added.

Two ivars gate the visible feature, and both are now reachable:
1. `_playlistPanel` non-nil — seed an empty renderer via `replacePlaylistFromPlaylistPanel:`.
2. `_playlistEngagementPanelSupportedRenderers` non-nil — or the `isFiniteQueueMode` fallback.

**Unverified on device.** This is a code read, not an observation; §8 of AGENTS.md applies and it
stays a hypothesis until a log line shows the panel populated.

## Tooling that made this readable (scratchpad, not committed)

`ipsw macho info --objc` gives ivars in order but no offsets, and the binary is stripped of
`OBJC_IVAR_$_` symbols, so decompiled field accesses are bare `*(x + 0xa0)`. Two scripts walk the
Mach-O ObjC metadata directly and fix that:

- **ivar map** — `__objc_classlist` -> `class_t.data` (+0x20) -> `class_ro_t.ivars` (+48) ->
  `ivar_list_t`, reading each `ivar_t.offset`. 83,086 ivars / 13,482 classes.
- **method map** — same walk to `class_ro_t.baseMethods` (+32), plus the metaclass via `isa` for
  class methods. 298,971 methods / 32,606 classes, each with its IMP address — so any method can
  be disassembled **by name** with no whole-binary analysis pass.

Both were validated against addresses derived independently by r2 days earlier
(`shouldShowPlaylist` = 0x1016cebdc, `updatePlaylistPanelContents:` = 0x101310e58, and
`_playlistEngagementPanelSupportedRenderers` = 0xa0). All three matched.

Two traps worth keeping:
- The binary uses **chained fixups**: pointer fields in `__DATA` are not raw vaddrs. A
  `DYLD_CHAINED_PTR_64` rebase packs the target into the low 36 bits as an offset from the image
  base, with bit 63 meaning bind rather than rebase. Read them naively and every class name is garbage.
- Method lists come in **two encodings**. iOS 14+ uses "small" lists (entsize flag 0x80000000):
  three int32 offsets relative to each field's own address, and the name field points to a selector
  *reference*, not the string. Handle only the classic 24-byte form and you silently get nothing.

## Method lesson, second pass

The first lesson in this file was "read the decision". The correction needed a second one:
**read the data path too, not just the gate.** Knowing what `shouldShowPlaylist` tested bought
three device rounds of forcing it true — and a dead button each time — because the gate was never
the blocker. The blocker was one nil ivar two classes away, and it was visible the moment the
*getter* was read instead of assumed to be a getter.

## The same nil also explains the "next paddle plays a recommendation" bug

This was reported as a separate complaint — *"I click add next or last and click the next paddle on
the player and it plays next recommended instead of next in queue"* — and treated as a separate
problem. It is the same nil.

`-[YTQueueController advanceToNextWithAutoplay:isPlaybackControllerInternalTransition:unplayableVideoID:]`
(0x1016e0c74) tests `_playlistPanel` as its **first act**, before it looks at anything else:

```objc
- (void)advanceToNextWithAutoplay:(BOOL)autoplay
    isPlaybackControllerInternalTransition:(BOOL)internal
                         unplayableVideoID:(NSString *)unplayableVideoID {
    if (_playlistPanel == nil) {              // ldr x8,[x21,#0x110]; cbz -> loc_1016e0cd4
        _autoplayOnLoad = YES;                // strb w8,[x21,#0x58]
        return;                               // b loc_1016e0e2c (the epilogue)
    }
    if (unplayableVideoID) { [self handleAutoplayForUnplayableVideoID:unplayableVideoID]; return; }

    NSUInteger next = [self nextNavigableVideoIndexWithAutoplay:autoplay];
    if (next < [_queueItemsController count])
        [self checkVideoRendererAndMaybePlayItemAtIndex:next ...];   // loc_1016e0e18: play the queued item
    else if (_autoExtendPlaybackQueueEnabled)
        ... [_queueAutoplayController autoplayItems] ...             // recommended
}
```

Both branch targets were verified rather than assumed: `loc_1016e0e18` is the call to
`checkVideoRendererAndMaybePlayItemAtIndex:autoplay:isPlaybackControllerInternalTransition:`, and
`loc_1016e0e2c` is the release / stack-check / epilogue sequence, i.e. a plain return.

So with `_playlistPanel` nil the advance path **never consults the queue at all**. It sets
`_autoplayOnLoad = YES` and returns, and the next load autoplays a recommendation. The queue items
are sitting right there in `_queueItemsController`, correctly inserted, and the code never reaches
the line that would read them.

**One nil ivar, three symptoms**, all previously chased as separate bugs:

| symptom | mechanism |
|---|---|
| panel never appears | `[nil copy]` -> nil renderer -> collection VC never built |
| forced gate gives a dead `playlist_fab_view` | gate opened in front of a nil renderer |
| next paddle plays a recommendation | `advanceToNext...` bails at its first test, sets `_autoplayOnLoad` |

### Consequence for `queuePaddles`

Our paddle hijack and the `playbackControllerDidFinishPlayback:` auto-advance exist because native
advance appeared to be dead. The code says it is not dead — it is short-circuited by the nil. If
seeding the panel restores native advance, both become redundant and can go, which is the
simplification the first version of this note guessed at and could not justify.

**Do not remove them before the device confirms it.** The order is: seed, verify native advance
with `queuePaddles` OFF and `nativeQueue` ON, and only then delete. Removing our fallback on the
strength of a code read would leave no working advance at all if the read is wrong.

---

## CORRECTION 2 — the installer was destructive (found 2026-12-20, from the full decompile)

The previous section got the *shape* right (seed a shell, contents rebuild themselves) and the
*installer* wrong. `-[YTQueueController replacePlaylistFromPlaylistPanel:]` @ `0x1016e35c8` is
the only writer of `_playlistPanel` (ivar `0x110`), which is what made it look like the way in.
Reading the body is what settles it:

```c
// line 3571 of the decompile -- NO guard above it, no condition
objc_stub::clearQueueAndNotifyObservers_(param_1,0);
...
*(ID *)(param_1 + 0x110) = param_3;                    // _playlistPanel = your panel
...
objc_stub::addItemsFromPlaylistPanel_response_atIndex_ignoreSelectedProperty_notifyObservers_
    (param_1,param_3,0,0,0,0);                         // refill the queue FROM that panel
```

So it is clear-then-refill-from-the-panel. Hand it an **empty** shell, as our seed did, and the
net effect is **wipe the queue and add nothing back** — taking the now-playing video with it.
Shipped in 4.9.25 and never caught, because the device test for it had not run yet.

Two further facts from the same read, both load-bearing:

- **Line 3658 sets the stored panel's `contentsArray` to nil** immediately before notifying.
  YouTube *deliberately* keeps the stored panel contentless; `fullPlaylistPanelRenderer` rebuilds
  contents on demand from `playbackQueueItems`. That is independent confirmation of F2 — the
  stored panel is a metadata shell by design, not an oversight we are working around.
- **Line 3659–3660** ends with `[[_observerManager dispatcher] queueController:self
  didReplacePlaylistWithPlaylistPanel:panel]`, and `YTPlaylistPanelController` implements that
  callback (`0x1016d0b58`). It is how the panel controller learns a playlist exists, so setting
  the ivar alone is not enough.

### What we do instead

There is **no `setPlaylistPanel:`** on the class (checked against the full method map), so:

1. `setValue:forKey:@"playlistPanel"` — KVC finds no setter and falls through to the `_playlistPanel`
   ivar. By **name**, not offset: a rename throws and gets logged, where an offset poke would
   silently corrupt the neighbouring ivar (`_currentPlaylistID` sits at `0x38`, `_totalVideosCount`
   at `0x130`).
2. Verify it stuck, then fire the observer callback by hand — the one part of YouTube's path we
   actually want, without the clear.

**Lesson, and it is the same one as the ELM `const void *`:** the selector that writes the ivar you
want is not automatically the call you should make. Read what else it does first. A call graph will
happily tell you "this is the only writer" and that fact, on its own, is a trap.

### Still CR, not DEV

Everything above is read from the binary. Two decompilers agreeing is one independent *reading*,
not independent *evidence*. The device log is what moves it: look for
`native-queue: seeded playlist panel (was nil) and notified observers`, then GATE2/4/5.

---

## The paddle's index math, and why "play next" played a recommendation

*Read out of the full 21.36.6 Ghidra decompile, 2026-12-21. Addresses are from that
image; re-derive them on the next YouTube version rather than trusting them.*

### The arithmetic

```
YTQueueController::nextNavigableVideoIndexWithAutoplay:   1016e3260
    base = nowPlayingIndex (ivar 0x118) + offsetForHeaderItem
    idx  = nextVideoIndexAfterIndex:(base) withAutoplay:

YTQueueController::nextVideoIndexAfterIndex:withAutoplay: 1016e3314
    loop off -> return param_3 + 1        // unconditionally, no bounds check
    loop on  -> wraps to 0 past the end
```

So the next item is **`nowPlayingIndex + offsetForHeaderItem + 1`**, and with loop off
nothing stops that running past the end of the array. `advanceToNextWithAutoplay:`
(`1016e0c74`) then takes the autoplay-promotion branch and plays a recommendation —
which on a phone is indistinguishable from "the queue didn't work".

`offsetForHeaderItem` (`1016e2244`) is 1 only when item 0 is a message/header renderer
and the Phase4V2 config flag is on; for a queue of plain video renderers it is 0. Ask
for it anyway — it is one message send on a user action.

### The trap

**`insertQueueItems:atIndex:` (`1016e3a18`) never writes `nowPlayingIndex`.** Its whole
body is: `videosWillBeInsertedInQueueController:`, `addQueueItems:numItemsToReveal:
atIndex:ignoreSelectedProperty:`, `queueController:didInsertVideoCount:atIndex:`,
`updateLockScreenTrackIndexAndCount`, and conditionally `updateMDXPlaybackOrder`.

That is the whole bug. Inserting in front of the playhead does not move the playhead's
*index*, so the array shifts underneath a stale `nowPlayingIndex`. We seeded the
now-playing video at index 0 and then inserted "play next" at index 0 as well, giving
`[new3, new2, new1, now-playing]` — every queued item behind the playhead — and
`nowPlayingIndex + 1` walked off the end every time.

A fresh watch leaves `nowPlayingIndex` at the `NSIntegerMax` sentinel that
`clearQueueAndNotifyObservers:` writes (`YTQueueController.m:3478`), so the overrun is
guaranteed, not occasional.

### The setter is safe

`setNowPlayingIndex:` (`1016e08e8`) is a real public setter and does bookkeeping only:

```c
if (param_3 < count(_queueItemsController)) {     // bounds-checked; silently no-ops otherwise
    *(0x118) = param_3;
    queueController:nowPlayingItemAtIndex:(dispatcher, self, param_3);
    updateLockScreen; revealMoreItemsIfNeeded; fetchMoreItemsIfNeeded;
    fetchAutoplaySectionIfNeeded;
}
```

No playback call anywhere in it. Calling it to announce the seed is safe — but it must
come *after* the seed is in the array, or the bounds check swallows it.

### Does a new watch wipe the queue?

Mostly no, and the distinction matters:

```
YTQueueController::loadPlaylistPanel:  1016dfa4c
    panel == nil -> triggerPendingAutoplay; updateLockScreenTrackIndexAndCount
                    // queue LEFT ALONE
    panel != nil -> replacePlaylistFromPlaylistPanel:   // 1016e3... -> clearQueue...(self, 0)
                    loadShuffleStateFromPlaylistPanel:
```

An ordinary single video's watch-next response carries no playlist panel, so our queue
survives the transition. A real server playlist (Watch Later, a playlist page) carries
one and legitimately replaces the queue — which is also the path behind the
`updatePlaylistPanelContents:` crash, see the entry above.

---

## Why the FAB appears and tapping it does nothing (2026-12-23)

*Reported: "tapping the fab just makes the fab disappear". Traced end to end in the 21.36.6
decompile. This is the same failure the note in YTLite.x already warned about — "the gate only
decides whether to OFFER the panel" — now with the full chain behind it.*

### The FAB does not draw a list. It asks for a panel by name.

```
-[YTPlaylistMiniBarViewController playlistMiniBarViewDidTapExpand:]   0x1015fd414
    endpoint = YTIShowEngagementPanelEndpoint
    endpoint.panelIdentifier = "engagement-panel-playlist"
    cmd = YTICommand{ extension: endpoint, pageType: 0x1b1d3 }
    [YTAccountScopedCommandResponderEvent …command:cmd firstResponder:self] send
```

That is the whole method. If no engagement panel is registered under that identifier, the command
resolves to nothing, no panel is presented, and the bar hides itself. Hence: tap → FAB vanishes,
no list.

The BAR itself is populated straight off `_playlistPanelController`
(`showPlaylistMiniBar`, 0x101508944: `nextVideoTitle`, `isEndOfPlaylist`,
`playlistTitleAndCurrentIndex`, `currentIndexText`, `playlistEntrypointIcon`,
`isInfinitePlaylist`, `currentVideoRenderer`, `playlistMiniBarClickTrackingParams`) — which is
exactly why the bar can look right while the panel does not exist at all.

### What actually builds the list

```
-[YTPlaylistPanelController playlistPanelCollectionViewControllerWithParentResponder:]  0x1016ce870
    if (_cachedParentResponder(0x10) != responder) {
        0x10 = responder
        vc = [[YTPlaylistPanelCollectionViewController alloc]
                 initWithService:… parentResponder:responder format:0
                          layout:[UICollectionViewFlowLayout new]]
        0x18 = vc
        [vc setControlsDelegate:self]
        [vc setPlaylistPanelSectionControllerDelegate:self]
        [ivar(0x58) setCollectionViewController:vc]
    }
    return 0x18
```

A lazy constructor, and **the only writer of ivar 0x18**. Until something calls it, 0x18 is nil —
so every list operation in `refreshPlaylistCollectionViewController` (0x1016ce960:
`updateEngagementPanelHeaderWithSubtitle:`, `setHeaderHidden:`, …) is a message to nil and
silently does nothing. We have been calling that refresh after every insert; it has never had a
collection view controller to refresh.

### The two conditions the content factory requires

`YTMainAppEngagementPanelContentViewControllerFactory` (…:110-123) reaches the constructor only
when BOTH hold:

1. the panel's content renderer `isKindOfClass:` **`YTIPlaylistPanelRenderer`** — we already build
   one of these (`ytlBuildPanelVideoRenderer` feeds `fullPlaylistPanelRenderer`); and
2. `sectionListRenderer.panelIdentifier` `isEqualToString:` **`"engagement-panel-playlist"`**.

Then:

```
provider = [YTResponderProvider providerForProtocol:@protocol(YTPlaylistEngagementPanelContentProvider)
                                     firstResponder:responder optional:YES]
return [provider playlistPanelCollectionViewControllerWithParentResponder:responder]
```

`YTWatchController` implements that provider method (0x101305764) by forwarding to its
`_playlistPanelController` (ivar 0x1c8) — so the responder-chain half is already satisfied on a
normal watch page.

### So the missing piece is precisely one object

An engagement-panel section-list renderer carrying `panelIdentifier = "engagement-panel-playlist"`
whose content is our `YTIPlaylistPanelRenderer`, registered among the watch page's engagement
panels. `YTIEngagementPanelSupportedRenderers
+playlistEngagementPanelSupportedRenderersWithWatchNextResponse:` (already forward-declared in
YTLite.h) is YouTube's own builder for it, and `_playlistEngagementPanelSupportedRenderers` on
the watch controller is where it lands.

**Do not just flip the gate again.** An earlier session set that ivar and got a FAB that did
nothing, for exactly the reason above: the gate was answered, the content was not. The content —
conditions 1 and 2 — is the work.

### The bail, and YouTube's own construction recipe

`+[YTPlaylistPanelController playlistEngagementPanelSupportedRenderersWithWatchNextResponse:]`
(`0x1016cda18`) opens with:

```c
if (!hasSingleColumnPlaylistPanelRenderer(response)) return 0;
```

**That is the root cause in one line.** A video with no server playlist has no
`singleColumnPlaylistPanelRenderer` on its watch-next response, so the builder returns nil, no
engagement panel is registered under `engagement-panel-playlist`, and the FAB's command resolves
to nothing. Everything downstream is working correctly on nil input.

Its consumer is `-[YTPlaylistPanelController updateWithWatchNextResponse:]` (`0x1016ce4f8`):

```c
ivar(0xa0) = [YTPlaylistPanelController playlistEngagementPanelSupportedRenderersWithWatchNextResponse:resp];
…
if (hasSingleColumnPlaylistPanelRenderer(resp))
    [self setPlaylistPanelRenderer:resp.singleColumnPlaylistPanelRenderer];
```

So ivar 0xa0 holds the supported renderers, and the SAME response field feeds both it and the
panel renderer.

The recipe, if we ever have to build the object by hand (lines 58-100 of the builder):

```objc
elr = [YTIEngagementPanelSectionListRenderer message];
elr.panelIdentifier = @"engagement-panel-playlist";
elr.isPersistent = YES;  elr.resizability = 1;
elr.veType = 0x1b1d3;    elr.disablePullRefresh = YES;
slsr = [YTISectionListSupportedRenderers message];
slsr.playlistPanelRenderer = <YTIPlaylistPanelRenderer>;          // ours
[elr.content.sectionListRenderer.contentsArray addObject:slsr];
// header.engagementPanelTitleHeaderRenderer: title, contextualInfo (playlistCounts…), menu,
// hideBottomShadow = YES
```

### The intervention, and the trap in the obvious version

Preferred: give the response the one field the builder bails on, then let YouTube build
everything — header, menu, action buttons, VE types — rather than reimplementing 60 lines of
protobuf. `singleColumnPlaylistPanelRenderer` is a `GPBMessage` field, so it is reachable by
`setValue:forKey:` even though no selector for it appears in a class dump (AGENTS.md §7 trap 1,
the same property as `playlistPanelVideoRenderer`).

**Trap, found before writing any code:** the obvious way to apply it — inject the field and then
re-call `-updateWithWatchNextResponse:` — is dangerous. That method begins with

```c
if (shouldClearQueueContextParamsForAutonav(isAutonavTransition(ivar 0x88)))
    clearQueue(self);
```

so re-running it can **wipe the queue we just built**. Prefer calling the class builder directly
and installing its result, which is a pure function of the response and touches nothing else.
