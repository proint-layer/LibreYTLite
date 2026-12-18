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
