/*
 * YTLite.x — SECTION MAP  (search a title, or jump to its line)
 * Keep in sync when you add or move a "// ====" section banner below.
 *
 *     93  ADS, BACKGROUND PLAYBACK & FEED FILTERING
 *    291  PREMIUM PROMO / INTERSTITIAL SUPPRESSION
 *    330  NAVIGATION BAR & SEARCH
 *    379  WATCH PAGE & PLAYER OVERLAY
 *    463  PLAYER CONFIG FLAGS (YTColdConfig / YTHotConfig)
 *    489  QUEUE — our own "watch queue" (Premium's is a lie, we built a real one)
 *    944  PLAYBACK AUTOMATION
 *   1172  MISC UI FIXES & MENU / PLAYER-BUTTON REMOVAL
 *   1292  SHORTS
 *   1432  COMMUNITY POST: IMAGE URL HELPERS, FULLSCREEN GALLERY & GESTURES
 *   2496  PIVOT BAR / TABS
 *   2613  ENGAGEMENT PANEL: COPY VIDEO INFO BUTTON
 *   2670  SPEEDMASTER (long-press to temporarily change playback speed)
 *   2722  SHARE LINK PRIVACY (strip YouTube's "si=" tracking identifier)
 *   2911  MISCELLANEOUS (RTL formatting fix, album-cover CDN host fix)
 */

#import <os/lock.h>
#import "YTLite.h"
#import <CommonCrypto/CommonDigest.h>

static UIImage *YTImageNamed(NSString *imageName) {
    return [UIImage imageNamed:imageName inBundle:[NSBundle mainBundle] compatibleWithTraitCollection:nil];
}

// imageNamed: returns nil for asset names absent from Assets.car -- and several classic
// yt_outline_* aliases simply aren't in every YouTube build (in 21.25.5 list_view survives but
// list_queue/list_remove are gone). A nil icon collapses a menu sheet's icon column and shifts
// every other row left (the "Add to queue" offset bug), so resolve to the first name that
// actually loads, with an SF Symbol backstop that always does. Logs the winner for RE.
static UIImage *ytlMenuIcon(NSArray<NSString *> *names, NSString *sfFallback) {
    for (NSString *n in names) {
        UIImage *img = YTImageNamed(n);
        if (img) { YTLLogD(YTLCatMenu, @"menu-icon: '%@' %@", n, NSStringFromCGSize(img.size)); return img; }
    }
    UIImage *sf = [UIImage systemImageNamed:sfFallback];
    YTLLogD(YTLCatMenu, @"menu-icon: SF '%@' %@", sfFallback, sf ? NSStringFromCGSize(sf.size) : @"nil");
    return sf;
}

// --- Multi-image community post cache ------------------------------------------------
// A post with a swipeable gallery is one EML element whose bytes list every image URL.
// Trouble is, the extra images render LAZILY -- at the moment you tap, only the first one
// exists in the view tree, so you can't find the rest by walking views. The dodge: the raw
// element bytes already hold all of them at FEED time. So we scan those bytes once as they
// go by (in the elementData hook), stash the ordered URL group, and when a post image is
// tapped we look the group up and page the whole set. Ugly, but it's the only place the
// full list is ever sitting in one piece.
static NSString *ytMaxResURLString(NSString *urlString);
static void ytlAddPhotoURLsFromString(NSString *s, NSMutableArray<NSURL *> *out);
static void ytlRecordImageGroupsSplitByPost(NSString *s, NSArray<NSURL *> *found);

// Is this image URL a community-post ATTACHMENT (as opposed to an author avatar or a badge)?
//
// Through 21.31.x every post attachment carried "fcrop64" and nothing else did, so the whole
// feature keyed off that one substring. 21.36.x dropped it: attachments now arrive as
// "…=s1024-rw-nd-v1". The filter silently matched nothing, the feed-time cache stayed empty, and
// multi-image posts degraded to a single image with no error anywhere -- the gallery just falls
// back to the tapped image when no group is found.
//
// So match on what actually separates the two, and keep accepting the legacy form (some surfaces
// still emit it):
//   - avatars/badges are circular-cropped thumbnails ("-c-k-c0x…") at small sizes (=s48/s88/s176)
//   - attachments come through at a large explicit size (=s1024 today)
// The two substrings that say "a post attachment URL may be in here". Single-sourced because the
// byte gate (ytlScanAndCacheImages) and the string gate (ytlPostImageURLFromEntry) ask the same
// question in different types -- and they DID drift: 21.36 dropped fcrop64, the fix landed on the
// feed side only, and the ⋯-menu path stayed dead for weeks with no crash and no log to show it.
#define YTL_POST_IMAGE_MARKER_LEGACY  @"fcrop64"   // <= 21.31.x
#define YTL_POST_IMAGE_MARKER_CURRENT @"-rw-nd"    // 21.36.x, e.g. "=s1024-rw-nd-v1"

// Settings store a raw index; the arrays it indexes live in a different file (Settings.x builds
// the picker rows, YTLite.x reads them). Add an option on one side only, or let a user's stored
// index outlive a list edit, and the read goes out of bounds. Clamp every such read.
static NSInteger ytlClampIndex(NSInteger idx, NSUInteger count) {
    if (count == 0) return 0;
    if (idx < 0) return 0;
    return idx >= (NSInteger)count ? (NSInteger)count - 1 : idx;
}

static BOOL ytlStringHasPostImageMarker(NSString *s) {
    return s.length
        && ([s containsString:YTL_POST_IMAGE_MARKER_LEGACY]
         || [s containsString:YTL_POST_IMAGE_MARKER_CURRENT]);
}

// FRAGMENT-LIST DRIFT WATCH (shared)
//
// This file matches `-[... description]` against lists of candidate EML fragments in four places,
// and every one of them is a heuristic a SERVER-side YouTube change can break. Nothing catches
// that: the binary is untouched, so no selector check fires, no cast fails, nothing crashes. The
// feature just quietly stops working and keeps reporting success.
//
// We cannot log what we failed to recognise -- by definition we did not recognise it. What we can
// observe is the shape of our own answers over a window: a list that matched NOTHING is a list
// that has stopped working, and fragments that have never once fired in a whole session are
// probably already dead. Re-derive them from a live description, NOT from a binary dump: these
// identifiers are delivered in the server's response, and most of them cannot be grepped out of
// the app binary at all even while they are matching perfectly well (§7).
//
// The gate is checked first so the counters stay completely cold -- not just unprinted -- when
// nobody has asked. These sit on per-element paths.
typedef struct { NSUInteger total, hits; uint32_t fired; } YTLFragStats;

// Pulls the identifier-looking token out of a node/element description.
//
// Every drift report is only as useful as the name it hands you, and a description is mostly
// pointers and geometry that differ per instance -- so this is both what we KEY the dedup on and
// what we PRINT. Two spellings are in play and both have to be recognised: the `id.ui.*` form
// that backstage/comment identifiers use, and the `*.eml` filename form the feed shelves use.
// Only the first was handled before, which meant a caller matching on an `.eml` fragment fell
// through to its family string and reported "identifier is now 'a Shorts shelf'" -- the one thing
// the message exists to tell you, replaced by the thing you already knew.
static NSString *ytlIdentifierToken(NSString *desc) {
    if (!desc) return nil;
    NSRange r = [desc rangeOfString:@"id\\.[a-z0-9_.]+" options:NSRegularExpressionSearch];
    if (r.location == NSNotFound)
        r = [desc rangeOfString:@"[a-z0-9_]+\\.eml" options:NSRegularExpressionSearch];
    return r.location == NSNotFound ? nil : [desc substringWithRange:r];
}

// Defined down in the post/comment matchers; declared here because the ad and Shorts watches in
// this section need it too.
static void ytlDriftWarn(YTLLogCat cat, NSString *family, NSString *desc, NSString *where);

static void ytlFragmentNote(YTLFragStats *st, YTLLogCat cat, NSString *tag,
                            NSArray<NSString *> *fragments, NSInteger hitIdx, NSUInteger window) {
    if (!ytlLogEnabled(YTLLogLevelWarn, cat)) return;
    st->total++;
    if (hitIdx >= 0) {
        st->hits++;
        if (hitIdx < 32) st->fired |= (1u << hitIdx);
    }
    if (st->total < window) return;
    NSMutableArray *dead = [NSMutableArray array];
    for (NSUInteger i = 0; i < fragments.count && i < 32; i++)
        if (!(st->fired & (1u << i))) [dead addObject:fragments[i]];
    if (st->hits == 0)
        YTLLogW(cat, @"%@: 0/%lu matched -- this list is dead, re-derive it [%@]",
                tag, (unsigned long)st->total, [fragments componentsJoinedByString:@","]);
    else
        YTLLogD(cat, @"%@: %lu/%lu matched, neverFired=[%@]",
                tag, (unsigned long)st->hits, (unsigned long)st->total,
                [dead componentsJoinedByString:@","]);
    // `fired` deliberately survives the window: "never fired" has to mean never, in this whole
    // session, not "not in the last 200 elements" -- which would be true of almost everything.
    st->total = st->hits = 0;
}

// POST-IMAGE URL DRIFT WATCH
//
// This heuristic has already been broken once by a server-side change, and the break was silent:
// 21.36.x dropped `fcrop64` from post attachment URLs, every multi-image gallery quietly collapsed
// to a single image, and nothing anywhere said so (see the git history for YTL_POST_IMAGE_MARKER_*).
// A URL format is data, not code -- no selector check, no compile error, no crash can catch it.
//
// What we CAN observe is the shape of our own answers. Across a window of candidates, zero matches
// means the gallery feature is dead right now. Which era's marker is showing up tells us whether
// we are living on the legacy path, the current one, or something new we do not handle yet.
//
// Warn, not Debug, and so compiled into release: the point is that a SHIPPED build can be asked
// what it is seeing after a YouTube update, without a rebuild and without a reinstall.
static void ytlPostImageNote(NSString *c, BOOL matched) {
    static NSUInteger window, matches, legacy, current, neither;
    window++;
    if (matched) matches++;
    if ([c containsString:YTL_POST_IMAGE_MARKER_LEGACY]) legacy++;
    else if ([c containsString:YTL_POST_IMAGE_MARKER_CURRENT]) current++;
    else neither++;
    if (window < 200) return;

    // Zero matches over a whole window is not "the user saw no posts" -- we are only called with
    // candidates that already looked like attachment URLs. It means we stopped recognising them.
    if (matches == 0)
        YTLLogW(YTLCatPost, @"post-image heuristic matched NOTHING in %lu candidates "
                            @"(legacy=%lu current=%lu neither=%lu) -- galleries are dead, "
                            @"re-derive the marker from a live URL",
                (unsigned long)window, (unsigned long)legacy, (unsigned long)current,
                (unsigned long)neither);
    else if (legacy == 0 && current == 0)
        YTLLogW(YTLCatPost, @"post-image: %lu/%lu matched but NEITHER era marker present -- "
                            @"only the =s<size> fallback is still carrying this",
                (unsigned long)matches, (unsigned long)window);
    else
        YTLLogD(YTLCatPost, @"post-image: %lu/%lu matched (legacy=%lu current=%lu other=%lu)",
                (unsigned long)matches, (unsigned long)window, (unsigned long)legacy,
                (unsigned long)current, (unsigned long)neither);
    window = matches = legacy = current = neither = 0;
}

static BOOL ytlIsPostImageURLString(NSString *c) {
    if (!c.length) return NO;
    BOOL matched;
    if ([c containsString:YTL_POST_IMAGE_MARKER_LEGACY]) matched = YES;        // legacy, <= 21.31.x
    else if ([c containsString:@"-c-k-c0x"]) matched = NO;    // circular crop == avatar/badge
    else {
        NSRange r = [c rangeOfString:@"=s"];
        // "1024-rw-nd-v1" -> 1024, "88-c-k-…" -> 88. Well clear of any avatar size.
        matched = r.location != NSNotFound && [[c substringFromIndex:NSMaxRange(r)] integerValue] >= 300;
    }
    ytlPostImageNote(c, matched);
    return matched;
}

static NSMutableArray<NSArray<NSString *> *> *gYTLImageGroups;   // each: ordered =s0 URLs
static NSObject *gYTLImageGroupsLock;

static void ytlRecordImageGroup(NSArray<NSURL *> *urls) {
    if (urls.count < 2) return;
    NSMutableArray<NSString *> *norm = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) [norm addObject:ytMaxResURLString(u.absoluteString)];
    @synchronized (gYTLImageGroupsLock ?: (gYTLImageGroupsLock = [NSObject new])) {
        if (!gYTLImageGroups) gYTLImageGroups = [NSMutableArray array];
        for (NSArray<NSString *> *g in gYTLImageGroups) {
            if ([g.firstObject isEqualToString:norm.firstObject]) return; // already cached
        }
        [gYTLImageGroups insertObject:norm atIndex:0];
        while (gYTLImageGroups.count > 60) [gYTLImageGroups removeLastObject];
    }
}

static NSArray<NSString *> *ytlImageGroupContaining(NSString *normURL) {
    if (!normURL) return nil;
    @synchronized (gYTLImageGroupsLock ?: (gYTLImageGroupsLock = [NSObject new])) {
        for (NSArray<NSString *> *g in gYTLImageGroups) {
            if ([g containsObject:normURL]) return g;
        }
    }
    return nil;
}

#if defined(YTL_FLAG_DEBUG)
// Dump RAW image-URL candidates from element bytes with NO marker filter. When the filter stops
// matching (as it did on 21.36.6) the cache silently empties and the gallery degrades to a single
// image with no error anywhere -- this is how we read back the shape the URLs ACTUALLY have now,
// instead of guessing a new discriminator.
static void ytlDumpRawImageURLs(NSString *s) {
    static int dumps = 0;
    if (dumps >= 4) return;
    NSScanner *sc = [NSScanner scannerWithString:s];
    sc.charactersToBeSkipped = nil;
    NSCharacterSet *stops = [NSCharacterSet characterSetWithCharactersInString:@" \t\n\r\f\"'<>(){}[]\\|,;"];
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    while (![sc isAtEnd] && cands.count < 8) {
        if (![sc scanUpToString:@"https://" intoString:NULL]) break;
        NSString *c = nil;
        if (![sc scanUpToCharactersFromSet:stops intoString:&c] || c.length == 0) continue;
        if (![c containsString:@"ggpht.com"] && ![c containsString:@"googleusercontent.com"]) continue;
        [cands addObject:(c.length > 130 ? [c substringToIndex:130] : c)];
    }
    // >=2 means this element plausibly IS a multi-image post -- the case we care about.
    if (cands.count >= 2) {
        dumps++;
        YTLLogT(YTLCatPost, @"POSTRAW n=%lu | %@", (unsigned long)cands.count, [cands componentsJoinedByString:@"  ||  "]);
    }
}
#endif

// Scans a feed elementRenderer's raw EML bytes for a multi-image post's image URLs and
// caches the group. Cheap-gated on the post-image markers so most renderers are skipped.
// Defined with the gallery code far below; declared here because the post-capture hooks above
// need it and moving it would drag its whole neighbourhood with it.
static BOOL ytlDescIsPost(NSString *desc);
static BOOL ytlDescIsComment(NSString *desc);
static BOOL ytlIsCommentLabelIdentifier(NSString *ident);
static BOOL ytlIsStatementBanner(NSString *ident);
static BOOL ytlIsPaidContentOverlay(NSString *ident);
static BOOL ytlIsPlayAllButton(NSString *ident);
static BOOL ytlIsScrollableActionBar(NSString *ident);
static BOOL ytlIsHorizontalCardList(NSString *desc);

static void ytlScanAndCacheImages(NSData *data) {
    if (data.length == 0 || data.length > 600000) return;
    // Cheap pre-filter so most elements never get converted to a string. See
    // ytlStringHasPostImageMarker for why the marker list lives in one place.
    static NSData *marker, *marker2; static dispatch_once_t once;
    dispatch_once(&once, ^{
        marker  = [YTL_POST_IMAGE_MARKER_LEGACY  dataUsingEncoding:NSASCIIStringEncoding];
        marker2 = [YTL_POST_IMAGE_MARKER_CURRENT dataUsingEncoding:NSASCIIStringEncoding];
    });
    BOOL hasMarker = [data rangeOfData:marker options:0 range:NSMakeRange(0, data.length)].location != NSNotFound
                  || [data rangeOfData:marker2 options:0 range:NSMakeRange(0, data.length)].location != NSNotFound;
#if defined(YTL_FLAG_DEBUG)
    if (!hasMarker) {
        static NSData *ggpht; static dispatch_once_t once2;
        dispatch_once(&once2, ^{ ggpht = [@"ggpht.com" dataUsingEncoding:NSASCIIStringEncoding]; });
        if ([data rangeOfData:ggpht options:0 range:NSMakeRange(0, data.length)].location != NSNotFound) {
            NSString *raw = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
            if (raw) ytlDumpRawImageURLs(raw);
        }
    }
#endif
    if (!hasMarker) return;
    NSString *s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding]; // lossless byte->char
    if (!s) return;
    NSMutableArray<NSURL *> *found = [NSMutableArray array];
    ytlAddPhotoURLsFromString(s, found);
#if defined(YTL_FLAG_DEBUG)
    // A "group" bigger than one post means this element spans SEVERAL posts (a channel's Posts
    // tab packs many into one element), so tapping any image pages all of them. The first probe
    // dumped the 48 raw bytes before each URL and found only protobuf framing -- identical before
    // every image, so no boundary lives that close. Widen the question: pull the PRINTABLE tokens
    // out of the element and look for a repeating structural name (a renderer, a post id) whose
    // count matches the number of posts rather than the number of images.
    if (found.count >= 5) {
        NSMutableArray<NSString *> *toks = [NSMutableArray array];
        NSMutableCharacterSet *ok = [NSMutableCharacterSet alphanumericCharacterSet];
        [ok addCharactersInString:@"_.-"];
        NSScanner *sc = [NSScanner scannerWithString:s];
        sc.charactersToBeSkipped = [ok invertedSet];
        NSString *t = nil;
        while ([sc scanCharactersFromSet:ok intoString:&t]) {
            // structural names only: long enough to be meaningful, not an image id or a number
            if (t.length < 8 || t.length > 40) continue;
            if ([t rangeOfString:@"ggpht"].location != NSNotFound) continue;
            if ([t rangeOfString:@"googleusercontent"].location != NSNotFound) continue;
            [toks addObject:t];
        }
        // frequency, so a per-post token stands out from a per-image one
        NSCountedSet *freq = [NSCountedSet setWithArray:toks];
        NSArray *sorted = [freq.allObjects sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            return [@([freq countForObject:b]) compare:@([freq countForObject:a])];
        }];
        NSMutableArray<NSString *> *top = [NSMutableArray array];
        for (NSString *k in sorted) {
            [top addObject:[NSString stringWithFormat:@"%@x%lu", k, (unsigned long)[freq countForObject:k]]];
            if (top.count >= 18) break;
        }
        YTLLogD(YTLCatPost, @"POSTSPLIT imgs=%lu toks=%@", (unsigned long)found.count,
                 [top componentsJoinedByString:@" "]);
    }
#endif
    if (found.count >= 2) {
        ytlRecordImageGroupsSplitByPost(s, found);
        YTLLogD(YTLCatPost, @"cached image group: %lu", (unsigned long)found.count);
        // NB this is the PRE-split total for the whole element; the POSTSPLIT line beside it
        // reports how many per-post groups were actually cached. Labelling this "cached group
        // of N" was misleading once the splitter landed.
        YTLLogD(YTLCatPost, @"POSTSCAN scanned %lu img(s) in element | first=%@", (unsigned long)found.count,
                 ytMaxResURLString(found.firstObject.absoluteString));
    } else if (found.count == 1) {
        // The bytes carried the crop marker but only ONE image URL -- i.e. the element no longer
        // holds the whole set. Distinguishes "scan broke" from "lookup key mismatched".
        YTLLogW(YTLCatPost, @"POSTSCAN only 1 url | %@", ytMaxResURLString(found.firstObject.absoluteString));
    }
}

// ============================================================================
// ADS, BACKGROUND PLAYBACK & FEED FILTERING
//   background playback, ad/spam-signal suppression, EML ad-string filtering,
//   section/shelf ad removal, statement_banner view stripping
// ============================================================================

// YouTube-X (https://github.com/PoomSmart/YouTube-X/)
// Background Playback
// Turning the toggle OFF must mean "don't intervene", not "force NO". These used to return a
// hard NO in the off case, so the setting never restored YouTube's own answer -- it inverted it,
// and could suppress background playback that the server actually allowed. It also made a clean
// A/B impossible: "off" was still us overriding, so there was no way to compare against stock.
// %orig gives a real control, which is what the black-PiP investigation needs.
%hook YTIPlayabilityStatus
- (BOOL)isPlayableInBackground { YTLFIRE("YTIPlayabilityStatus", "isPlayableInBackground"); return ytlBool(@"backgroundPlayback") ? YES : %orig; }
%end

%hook MLVideo
- (BOOL)playableInBackground { YTLFIRE("MLVideo", "playableInBackground"); return ytlBool(@"backgroundPlayback") ? YES : %orig; }
%end

// PiP re-entry bug diagnostic. YouTube's PiP (MLPIPController, MediaLibrary layer) is inconsistent
// on non-Premium: works the first time, then a home-gesture re-entry fails until the video reloads.
// Since it's intermittent and won't repro on demand, we route every PiP event -- plus app
// background/foreground (see %ctor) -- to a persistent, exportable file (Player > PiP diagnostic
// log; export/clear in Advanced) so it can be captured UNTETHERED. The failure signature is an
// "APP -> background" with no following "didStart" (and/or possible stuck 0). ytlPipEvent is
// defined after the queue statics below (so it can stamp the current video ID); it also os_logs.
@interface MLPIPController : NSObject
- (BOOL)pictureInPicturePossible;
- (BOOL)pictureInPictureActive;
- (void)activatePiPController;
// The in-app PiP button's entry point. Verified present on MLPIPControllerImpl in 21.36.6 with
// `ipsw class-dump --class '^MLPIPControllerImpl$'` -- not assumed from the fact that we hook it.
- (void)startPictureInPictureWithPaused:(BOOL)paused;
@end
// YouTube renamed this class MLPIPController -> MLPIPControllerImpl in 21.31.x. Declaring the new
// name as a (compile-time) subclass of the old lets ONE set of types + selector decls cover both,
// so we hook both class names below with identical bodies; whichever is absent on a given YouTube
// build just no-ops at %init (objc_getClass returns nil). See [MLPIP dual-hook] in the two %hook
// blocks -- keep them in sync. (21.25.x = MLPIPController, 21.31.x = MLPIPControllerImpl.)
@interface MLPIPControllerImpl : MLPIPController @end
// "Last controller TOUCHED" -- written by activate/deactivate/start/stop, which fire for EVERY
// controller instance, not only the one presenting PiP: two days of log show 358 activates and
// 254 deactivates spread across many videos. So this is a best-effort handle, never "the PiP
// owner", and being __weak it silently becomes nil once that controller deallocs.
static __weak MLPIPController *gYTLPipController;
// The controller that actually OWNS the live PiP: set at willStart/didStart, cleared at didStop
// and at failedToStart. gYTLPipController cannot serve this role (see above), and re-arming while
// a DIFFERENT controller is presenting is the one thing we must never do -- iOS allows exactly one
// PiP, so activating a second controller can hand it the slot with no ready layer behind it. That
// is a PiP window which is present but black, i.e. the reported symptom.
static __weak MLPIPController *gYTLPipLive;

// Defined below the hook block (it needs nothing from here), but the hooks log it -- so declare it
// up front rather than reordering the file around one call.
static NSString *ytlPipLayerState(MLPIPController *pip);
static NSString *ytlPipLayerHealth(MLPIPController *pip);
static void ytlPipWatchStart(MLPIPController *pip);
static void ytlPipWatchStop(NSString *why);
static BOOL ytlPipLayerCold(MLPIPController *pip);

// FIX for the intermittent PiP re-entry failure. After a foreground display-layer recreation
// YouTube leaves its PiP controller on a not-yet-ready layer, so pictureInPicturePossible sticks at
// 0 and the next home swipe's auto-PiP silently fails -- until the layer becomes readyForDisplay a
// beat later (why "fail, return, retry" works). This gives it that beat and re-arms YouTube's OWN
// controller once the layer can actually draw.
//
// READ THIS BEFORE LOOSENING THE GUARD BELOW. As first written, this fix armed the controller
// WITHOUT looking at the layer -- which was its stated purpose: force possible=1 even though the
// layer is not ready yet. That is precisely how a black PiP is made. Captured on 11-12 with the
// 4.8.7 watch:
//
//   14:53:49.838  re-arm #1 (active=0 possible=0)      <- layer status=0, never fed a frame
//   14:53:49.840  after re-arm #1 possible=1           <- WE armed a controller with no content
//   14:55:02.842  APP -> background (home swipe)
//   14:55:03.173  willStart ... hamReady=0 status=0    <- auto-PiP fires because possible=1
//   14:55:04.205  didStart  ... hamReady=0 status=0    <- black window
//   14:56:34.392  watch t+90s steady hamReady=0        <- and it NEVER recovers
//
// So arming early does not buy a beat, it buys a dead window: "auto-PiP silently fails" (harmless,
// retryable) becomes "auto-PiP starts black" (stuck for the life of the window). The retries are
// still the right shape -- wait for the layer, THEN arm -- but the waiting has to be real. Called both after recreateDisplayLayer AND on every app foreground (the
// user's manual "return and retry", automated -- covers the slower bg-playback-on recovery too).
// Low-risk: no AVPiPController re-creation, just bounded, guarded re-calls of activatePiPController,
// each a no-op the instant PiP is possible/active. If the log shows possible stays 0 through all
// tries (layer never readies -> the bg-on "dead until reload" case), re-arm is insufficient and the
// next step is re-attaching the player (MLAVPIPPlayerLayerView setPlayer:/setVideo:playerConfig:).
// `reason` names the trigger (which call site scheduled this batch) -- without it a trace shows
// re-arms appearing from nowhere and you cannot tell a display-layer recreation from an app
// foreground.
static void ytlPipRearm(MLPIPController *pip, NSString *reason) {
    // Both early-outs used to return in SILENCE, and that silence cost two days of diagnosis: 50
    // app-foregrounds and 31 display-layer recreations produced not one line between them, so
    // there was no way to tell "the fix ran and declined to act" from "the fix never ran". Say so.
    if (!ytlBool(@"pipReentryFix")) {
        static dispatch_once_t once;   // once per launch -- this would otherwise log every foreground
        dispatch_once(&once, ^{ YTLLogD(YTLCatPiP, @"reentry-fix: DISABLED by setting"); });
        return;
    }
    if (!pip) {
        YTLLogW(YTLCatPiP, @"reentry-fix: no controller (%@)", reason);
        return;
    }
    // Never re-arm while a DIFFERENT controller owns the live PiP. The per-attempt guard further
    // down reads active/possible on `pip` itself, so an idle controller honestly reports 0/0 and
    // sails straight through it -- while a real PiP is up on another controller. We would then
    // call activatePiPController on a second one. See gYTLPipLive above for why that goes black.
    MLPIPController *live = gYTLPipLive;
    if (live && live != pip) {
        @try {
            if ([live pictureInPictureActive]) {
                YTLLogD(YTLCatPiP, @"reentry-fix: SKIP ALL (%@) -- another controller owns live PiP (live=%p target=%p)",
                    reason, (void *)live, (void *)pip);
                return;
            }
        } @catch (__unused id e) {}
    }
    // Coalesce: recreateDisplayLayer and the app-foreground fire ~together, and rapid swipe cycles
    // can stack schedules. One batch of retries per ~1.5s is plenty (each is a no-op once possible).
    // recreateDisplayLayer carries the controller the layer actually belongs to and is the trigger
    // this fix was designed around; app-foreground only has the best-effort global. They fire ~26ms
    // apart with foreground FIRST (33/33 in the log), so a plain time window made the weaker call
    // site win every single time and suppressed the stronger one. Let the authoritative one through.
    BOOL authoritative = [reason isEqualToString:@"recreateDisplayLayer"];
    static NSTimeInterval lastSchedule = 0;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!authoritative && now - lastSchedule < 1.5) {
        YTLLogD(YTLCatPiP, @"reentry-fix: coalesced (%@)", reason);
        return;
    }
    lastSchedule = now;
    YTLLogD(YTLCatPiP, @"reentry-fix: scheduled x8 (%@) target=%p", reason, (void *)pip);
    __weak MLPIPController *weak = pip;
    // 8 x 0.6s = 4.8s. The old 4 attempts covered 2.4s, which was fine when we armed
    // regardless; now that a cold layer makes us HOLD, the window has to outlast the warm-up --
    // tools/pipcold.sh measured a layer going ready at ~4.0s after a cold foreground.
    for (int attempt = 1; attempt <= 8; attempt++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * attempt * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            MLPIPController *s = weak;
            if (!s) { YTLLogW(YTLCatPiP, @"reentry-fix: #%d controller gone", attempt); return; }
            @try {
                // Read both ONCE: the guard and the log must report the same observation, and a
                // second send could legitimately return a different value mid-transition.
                BOOL act = [s pictureInPictureActive];
                BOOL poss = [s pictureInPicturePossible];
                // Log the SKIP as well as the fire. The old code returned here silently, so a
                // trace showed only attempts that acted -- #1 and #2 vanished with no record of
                // what the guard saw, which is exactly the evidence needed to judge whether a
                // re-arm ever lands on a live PiP.
                if (act || poss) {
                    YTLLogD(YTLCatPiP, @"reentry-fix: skip #%d (active=%d possible=%d)", attempt, act, poss);
                    return;
                }
                // Arm only a layer that can draw. status=0 (nothing ever enqueued) AND
                // readyForDisplay=0 is the exact state behind every black window we have
                // captured, and 10/10 healthy starts had status=1. ytlPipLayerCold is positive-
                // evidence-only: if the fields cannot be read it returns NO and we behave as
                // before, so a YouTube rename degrades to the old behaviour, not to no fix.
                if (ytlPipLayerCold(s)) {
                    YTLLogW(YTLCatPiP, @"reentry-fix: HOLD #%d -- layer cold (nothing enqueued); arming it would make a black PiP", attempt);
                    return;
                }
                YTLLogD(YTLCatPiP, @"reentry-fix: re-arm #%d (active=0 possible=0)", attempt);
                [s activatePiPController];
                YTLLogD(YTLCatPiP, @"reentry-fix: after re-arm #%d possible=%d", attempt, [s pictureInPicturePossible]);
            } @catch (__unused id e) {}
        });
    }
}

// REMOVED (21.36.6, ipsw class-dump): there is no MLPIPController CLASS on this build -- the
// name resolves to an `@protocol MLPIPController`, so `%hook MLPIPController` bound to nothing
// and this mirrored block never ran. Only MLPIPControllerImpl below is real.
//
// Worth the warning: a `strings` hit of "MLPIPController" x2 was used to argue this half was
// still live and should be kept. That hit was the PROTOCOL name. Check @interface in a
// class-dump, never a bare strings grep. See [selector ownership] in the memory notes.

// [MLPIP dual-hook] Exact mirror of the block above for YouTube 21.31.x, where MLPIPController was
// renamed MLPIPControllerImpl. Bodies are identical -- keep in sync. Only one of the two class names
// exists on any given YouTube build, so the other %hook simply no-ops at %init.
%hook MLPIPControllerImpl
- (void)startPictureInPictureWithPaused:(BOOL)paused { YTLFIRE("MLPIPControllerImpl", "startPictureInPictureWithPaused:");
    gYTLPipController = self;
    YTLLogD(YTLCatPiP, @"start(inApp) paused=%d possible=%d active=%d", paused, [self pictureInPicturePossible], [self pictureInPictureActive]);
    %orig;
}
- (void)stopPictureInPicture               { YTLFIRE("MLPIPControllerImpl", "stopPictureInPicture"); gYTLPipController = self; YTLLogD(YTLCatPiP, @"stop (active=%d) pip=%p", [self pictureInPictureActive], (void *)self); %orig; }
- (void)activatePiPController              { YTLFIRE("MLPIPControllerImpl", "activatePiPController"); gYTLPipController = self; YTLLogD(YTLCatPiP, @"activate (possible=%d) pip=%p", [self pictureInPicturePossible], (void *)self); %orig; }
- (void)deactivatePiPController            { YTLFIRE("MLPIPControllerImpl", "deactivatePiPController"); gYTLPipController = self; YTLLogD(YTLCatPiP, @"deactivate pip=%p", (void *)self); %orig; }
- (void)renderingViewWillRecreateDisplayLayer { YTLFIRE("MLPIPControllerImpl", "renderingViewWillRecreateDisplayLayer"); YTLLogD(YTLCatPiP, @"recreateDisplayLayer pip=%p", (void *)self); %orig; ytlPipRearm(self, @"recreateDisplayLayer"); }
// willStart/didStart/didStop are the ONLY callbacks that identify the controller presenting PiP,
// which is why gYTLPipLive is maintained here and nowhere else. Clearing it on failedToStart
// matters as much as setting it: willStart fires first, so a failed start would otherwise leave a
// stale "owner" behind and block every later re-arm.
- (void)pictureInPictureControllerWillStartPictureInPicture:(id)c { YTLFIRE("MLPIPControllerImpl", "pictureInPictureControllerWillStartPictureInPicture:"); gYTLPipLive = self; YTLLogD(YTLCatPiP, @"willStart possible=%d pip=%p %@", [self pictureInPicturePossible], (void *)self, ytlPipLayerHealth(self)); %orig; }
- (void)pictureInPictureControllerDidStartPictureInPicture:(id)c { YTLFIRE("MLPIPControllerImpl", "pictureInPictureControllerDidStartPictureInPicture:"); gYTLPipLive = self; YTLLogI(YTLCatPiP, @"didStart pip=%p %@", (void *)self, ytlPipLayerState(self)); ytlPipWatchStart(self); %orig; }
- (void)pictureInPictureControllerDidStopPictureInPicture:(id)c  { YTLFIRE("MLPIPControllerImpl", "pictureInPictureControllerDidStopPictureInPicture:"); if (gYTLPipLive == self) gYTLPipLive = nil; ytlPipWatchStop(@"didStop"); YTLLogI(YTLCatPiP, @"didStop (possible=%d) pip=%p", [self pictureInPicturePossible], (void *)self); %orig; }
- (void)pictureInPictureController:(id)c failedToStartPictureInPictureWithError:(id)error { YTLFIRE("MLPIPControllerImpl", "pictureInPictureController:failedToStartPictureInPictureWithError:"); if (gYTLPipLive == self) gYTLPipLive = nil; ytlPipWatchStop(@"failed"); YTLLogE(YTLCatPiP, @"FAILED %@ pip=%p", error, (void *)self); %orig; }
- (void)pictureInPictureControllerWillStopPictureInPicture:(id)c { YTLFIRE("MLPIPControllerImpl", "pictureInPictureControllerWillStopPictureInPicture:"); YTLLogD(YTLCatPiP, @"willStop"); %orig; }
- (void)pictureInPictureController:(id)c restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(id)handler { YTLFIRE("MLPIPControllerImpl", "pictureInPictureController:restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:");
    YTLLogD(YTLCatPiP, @"restoreUI (possible=%d)", [self pictureInPicturePossible]); %orig;
}
%end

// What is actually BEHIND the PiP window. A black PiP is "PiP is active but its layer or player
// is gone", and none of the callbacks above can tell those apart -- they only ever reported
// possible/active, which stay 1 while the picture is black. MLPIPControllerImpl holds two render
// paths (AVPlayer via MLAVPIPPlayerLayerView, and the HAM sample-buffer view) plus the AVKit
// controller; every field below was confirmed by class-dump on 21.36.6. Read through
// ytlSafeValueForKey so a renamed ivar degrades to "-" instead of aborting the app.
// __unused: its only caller is a Debug-level log line, which compiles to nothing in release,
// making this "unused" there and nowhere else (AGENTS.md section 9). It is genuinely used in
// any build that can emit Debug, so deleting it would cost the diagnostic.
__attribute__((unused)) static NSString *ytlPipLayerState(MLPIPController *pip) {
    if (!pip) return @"(no controller)";
    id av   = ytlSafeValueForKey(pip, @"AVPlayerView", @"pipDiagLog", YTL_SITE);
    id ham  = ytlSafeValueForKey(pip, @"HAMPlayerView", @"pipDiagLog", YTL_SITE);
    id avpc = ytlSafeValueForKey(pip, @"pictureInPictureController", @"pipDiagLog", YTL_SITE);

    // 4.8.5 read readyForDisplay off the AVPlayer view -- which is nil on every single one of the
    // 87 observations taken on 21.36.6, so the field printed "-" always and told us nothing. The
    // live path is HAM: HAMSBDLSampleBufferRenderingViewProtocol exposes readyForDisplay,
    // displayLayer (an AVSampleBufferDisplayLayer) and videoRect, and THAT is where a black PiP
    // shows up -- the window is alive while the layer behind it has nothing to draw.
    id hRect  = ham ? ytlSafeValueForKey(ham, @"videoRect",       @"pipDiagLog", YTL_SITE) : nil;
    CGRect vr = CGRectZero;
    if ([hRect isKindOfClass:[NSValue class]]) vr = [(NSValue *)hRect CGRectValue];

    // Controller-side state. contentSourceNeedsRefresh is the candidate left standing after the
    // view-binding theory died (ham/avpc pointers never change -- 73/73 identical across eight
    // re-navigations), so a stale CONTENT SOURCE is the remaining way the window can outlive
    // what feeds it. inApp distinguishes the in-app window from system PiP; prohibitsBgAudio is
    // the one place our backgroundPlayback hook could reach this subsystem.
    id inApp  = ytlSafeValueForKey(pip, @"inAppPictureInPictureActive",    @"pipDiagLog", YTL_SITE);
    id prohib = ytlSafeValueForKey(pip, @"prohibitsBackgroundAudioPlayback", @"pipDiagLog", YTL_SITE);

    // Structural fields only. Everything that can CHANGE while the window is up moved into
    // ytlPipLayerHealth, so the one-shot didStart line and the repeating watch below cannot
    // drift apart and report the same condition two different ways.
    return [NSString stringWithFormat:
        @"av=%p ham=%p avpc=%p hamRect=%.0fx%.0f inApp=%@ prohibitBgAudio=%@ %@",
        (void *)av, (void *)ham, (void *)avpc,
        vr.size.width, vr.size.height, inApp ?: @"-", prohib ?: @"-", ytlPipLayerHealth(pip)];
}

// The VOLATILE half of the PiP picture: everything that can change underneath a window that is
// already up. Split out of ytlPipLayerState for the watch below.
//
// WHY THESE FIELDS: a frozen PiP (last frame stuck, audio still playing) and a black PiP are the
// same failure seen at two different moments -- the AVSampleBufferDisplayLayer behind the window
// stopped being fed. AVFoundation says exactly how that presents: `status` goes Failed with
// `error` set, or `requiresFlushToResumeDecoding` latches YES (the decoder was torn down on a
// background transition and the layer will show its last frame forever until somebody calls
// -flush). Neither is reachable from `possible`/`active`, which stay 1 the whole time -- which is
// why two days of logging those two numbers explained nothing.
static NSString *ytlPipLayerHealth(MLPIPController *pip) {
    if (!pip) return @"(no controller)";
    id ham    = ytlSafeValueForKey(pip, @"HAMPlayerView", @"pipDiagLog", YTL_SITE);
    id hReady = ham ? ytlSafeValueForKey(ham, @"readyForDisplay", @"pipDiagLog", YTL_SITE) : nil;
    id hLayer = ham ? ytlSafeValueForKey(ham, @"displayLayer",    @"pipDiagLog", YTL_SITE) : nil;
    // Read through KVC, not the typed property: we build against the 16.5 SDK and these are read
    // off whatever concrete layer YouTube hands us, so a rename degrades to "-" instead of a crash.
    id st  = hLayer ? ytlSafeValueForKey(hLayer, @"status",                        @"pipDiagLog", YTL_SITE) : nil;
    id fl  = hLayer ? ytlSafeValueForKey(hLayer, @"requiresFlushToResumeDecoding", @"pipDiagLog", YTL_SITE) : nil;
    id rm  = hLayer ? ytlSafeValueForKey(hLayer, @"readyForMoreMediaData",         @"pipDiagLog", YTL_SITE) : nil;
    id er  = hLayer ? ytlSafeValueForKey(hLayer, @"error",                         @"pipDiagLog", YTL_SITE) : nil;
    id src = ytlSafeValueForKey(pip, @"contentSourceNeedsRefresh", @"pipDiagLog", YTL_SITE);
    return [NSString stringWithFormat:
        @"hamReady=%@ hamLayer=%p status=%@ needsFlush=%@ readyForMore=%@ srcNeedsRefresh=%@%@",
        hReady ?: @"-", (void *)hLayer, st ?: @"-", fl ?: @"-", rm ?: @"-", src ?: @"-",
        er ? [NSString stringWithFormat:@" ERR=%@", er] : @""];
}

// Can we prove the layer has never been fed? POSITIVE EVIDENCE ONLY -- every unreadable field
// returns NO (= "not provably cold"), so this can only ever narrow what ytlPipRearm does, never
// disable the fix outright if YouTube renames something.
//
// status is AVQueuedSampleBufferRenderingStatus: 0=Unknown (nothing enqueued yet), 1=Rendering,
// 2=Failed. Across 12 observed PiP starts the split was total -- 10 healthy at hamReady=1
// status=1, 2 black at hamReady=0 status=0 -- so both being 0 is the signature, and requiring
// BOTH keeps us from holding off on a layer that is merely between frames.
//
// NOTE needsFlush (requiresFlushToResumeDecoding) read 0 in both black cases, so the textbook
// "layer stalled, call -flush" remedy does NOT apply here and was never shipped. readyForMore
// read 1: the layer is willing to take frames and nobody is sending any. The producer is the
// broken side, not the layer.
static BOOL ytlPipLayerCold(MLPIPController *pip) {
    if (!pip) return NO;
    id ham = ytlSafeValueForKey(pip, @"HAMPlayerView", @"pipDiagLog", YTL_SITE);
    if (!ham) return NO;
    id ready = ytlSafeValueForKey(ham, @"readyForDisplay", @"pipDiagLog", YTL_SITE);
    id layer = ytlSafeValueForKey(ham, @"displayLayer",    @"pipDiagLog", YTL_SITE);
    if (!ready || !layer) return NO;
    id st = ytlSafeValueForKey(layer, @"status", @"pipDiagLog", YTL_SITE);
    if (!st) return NO;
    return ([ready intValue] == 0 && [st intValue] == 0);
}

// Watch the layer FOR THE LIFE OF THE WINDOW, not just at didStart.
//
// This exists because of a measurement failure, and the failure is worth recording. The black-PiP
// hunt sampled state once, at didStart, and judged the result with a screenshot oracle that only
// recognises BLACK (flat and dark). A frozen frame is a normal bright picture, so the oracle
// scored every freeze as "ok" and 57 runs produced one usable data point. Both halves were blind
// to the actual symptom. Sampling on a timer and logging only on CHANGE gives the one thing the
// one-shot could never give: the moment the layer went bad, and what flipped when it did.
//
// One PiP can exist at a time, so one static watch is enough; the generation counter is what stops
// a stale chain from a previous session logging over the current one.
static __weak MLPIPController *gYTLPipWatchTarget;
static uint32_t gYTLPipWatchGen;
static NSString *gYTLPipWatchPrev;
static NSUInteger gYTLPipWatchN;
// Wall clock at didStart. The "t+Ns" label USED to be (sample count x interval), which quietly
// assumes every tick fired on schedule -- and they do not: a backgrounded app gets its timers
// throttled, which is exactly the state PiP runs in. On the 11-15 freeze that arithmetic printed
// "t+54s" for a sample the log itself timestamps 73s after didStart, a ~40% under-report, and it
// cost an analysis pass before the raw timestamps settled it. Measure against the same [NSDate
// date] clock ytlPipEvent stamps lines with, so a label can never disagree with the line it is on.
static NSTimeInterval gYTLPipWatchT0;
static const NSTimeInterval kYTLPipWatchInterval = 2.0;

static void ytlPipWatchFire(uint32_t gen);

static void ytlPipWatchSchedule(uint32_t gen) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kYTLPipWatchInterval * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ ytlPipWatchFire(gen); });
}

static void ytlPipWatchFire(uint32_t gen) {
    if (gen != gYTLPipWatchGen) return;               // a newer session owns the watch
    MLPIPController *s = gYTLPipWatchTarget;
    if (!s) { YTLLogW(YTLCatPiP, @"watch: controller deallocated"); return; }
    @try {
        if (![s pictureInPictureActive]) { YTLLogD(YTLCatPiP, @"watch: PiP no longer active -- stopping"); return; }
        gYTLPipWatchN++;
        NSString *sig = ytlPipLayerHealth(s);
        // `age` is computed inline rather than hoisted: it feeds only log lines, and Trace/Debug
        // compile to nothing in release, which makes a hoisted local "set but not used" and fails
        // -Werror -- in release ONLY, so a debug build gives no warning. See AGENTS.md section 9.
        // The branches are mutually exclusive, so at most one subtraction runs.
        if (!gYTLPipWatchPrev) {
            YTLLogT(YTLCatPiP, @"watch t+%.0fs first   %@",
                    [NSDate timeIntervalSinceReferenceDate] - gYTLPipWatchT0, sig);
            gYTLPipWatchPrev = sig;
        } else if (![sig isEqualToString:gYTLPipWatchPrev]) {
            YTLLogD(YTLCatPiP, @"watch t+%.0fs CHANGED %@",
                    [NSDate timeIntervalSinceReferenceDate] - gYTLPipWatchT0, sig);
            gYTLPipWatchPrev = sig;
        } else if (gYTLPipWatchN % 15 == 0) {         // heartbeat every 15 TICKS (>=30s, more when throttled) so a silent log still proves the watch ran
            YTLLogT(YTLCatPiP, @"watch t+%.0fs steady  %@",
                    [NSDate timeIntervalSinceReferenceDate] - gYTLPipWatchT0, sig);
        }
    } @catch (__unused id e) {}
    ytlPipWatchSchedule(gen);
}

static void ytlPipWatchStart(MLPIPController *pip) {
    if (!ytlBool(@"pipDiagLog") || !pip) return;
    gYTLPipWatchTarget = pip;
    gYTLPipWatchN = 0;
    gYTLPipWatchT0 = [NSDate timeIntervalSinceReferenceDate];
    // Sample at t+0 rather than waiting for the first tick, and SAY SO when the window came up on
    // a layer that is not ready to draw. That is the whole bug in one line: hamReady=0 here means
    // PiP is showing whatever stale frame the layer still held when the app was backgrounded --
    // the "video froze but audio kept playing" report. Seen once in 18 sessions (11-08 12:01:34),
    // on a foreground-then-immediately-swipe-home, and invisible to every earlier probe because
    // possible/active both read 1 throughout. The ticks that follow answer the next question:
    // does the layer recover on its own, or stay stuck for the life of the window?
    gYTLPipWatchPrev = ytlPipLayerHealth(pip);
    // Sniffing the formatted string keeps ONE reader of the ivar; re-reading it here could
    // legitimately return a different value and make the verdict disagree with the line it prints.
    BOOL degraded = [gYTLPipWatchPrev containsString:@"hamReady=0"];
    // Split by level deliberately. DEGRADED-START is THE detector for the frozen/black PiP -- it
    // is the one line that has ever caught that bug, and the bug was a release-only intermittent
    // no debug build reproduced. Warn compiles into release and is runtime-gated on logLevel, so
    // a shipped build can still capture it; Debug would compile the detector out of every build a
    // user actually runs. A healthy start is routine and stays Debug.
    if (degraded)
        YTLLogW(YTLCatPiP, @"watch t+0s  DEGRADED-START -- layer not ready, expect a frozen/black window %@",
                gYTLPipWatchPrev);
    else
        YTLLogD(YTLCatPiP, @"watch t+0s  start   %@", gYTLPipWatchPrev);
    ytlPipWatchSchedule(++gYTLPipWatchGen);
}

static void ytlPipWatchStop(NSString *why) {
    if (!gYTLPipWatchTarget) return;
    YTLLogD(YTLCatPiP, @"watch: stopped (%@) after %lu samples / %.0fs", why,
                 (unsigned long)gYTLPipWatchN, [NSDate timeIntervalSinceReferenceDate] - gYTLPipWatchT0);
    gYTLPipWatchGen++;                                 // invalidates any in-flight dispatch_after
    gYTLPipWatchTarget = nil;
    gYTLPipWatchPrev = nil;
}

// Force-start PiP on demand, synchronously.
//
// WHY THIS EXISTS: auto-PiP -- the home-swipe path the user's bug happens on -- cannot be driven
// from any automation available here. WDA's wda/deactivateApp, a real HID home press via
// POST /wda/homescreen, and a genuine app switch (launching another app with devicectl) ALL leave
// `possible=0 active=0` at background with zero didStart, while a human swipe arms it every time
// (`activate possible=1 -> willStart -> didStart`). That made an intermittent bug untestable.
//
// So skip the heuristics: call YouTube's OWN in-app PiP entry point, the selector behind its
// in-app PiP button, which starts PiP directly from the foreground. Trigger it with
//   xcrun devicectl device process launch --device <udid> --payload-url "libreyt://pip" --activate <bundle>
// then background the app however you like and watch the log.
static void ytlStartPiPNow(void) {
    MLPIPController *pip = gYTLPipLive ?: gYTLPipController;
    if (!pip) { YTLLogW(YTLCatPiP, @"pip-now: no controller (play a video first)"); return; }
    @try {
        YTLLogD(YTLCatPiP, @"pip-now: requesting (possible=%d active=%d pip=%p) %@",
                     [pip pictureInPicturePossible], [pip pictureInPictureActive],
                     (void *)pip, ytlPipLayerState(pip));
        // activatePiPController is what the layer needs before a start can take; it is a no-op
        // when PiP is already possible, which is exactly how the re-arm uses it too.
        if (![pip pictureInPicturePossible]) [pip activatePiPController];
        [pip startPictureInPictureWithPaused:NO];
        YTLLogD(YTLCatPiP, @"pip-now: requested (possible=%d active=%d)",
                     [pip pictureInPicturePossible], [pip pictureInPictureActive]);
    } @catch (__unused id e) {
        YTLLogE(YTLCatPiP, @"pip-now: threw");
    }
}

// Kill ads. Video ads live on the player response, and they ride THREE
// separate arrays -- not one. We used to empty only playerAdsArray and the
// odd 6s bumper still snuck through as an "ad placement" or "ad slot" instead.
// So empty all three. An empty ad array is always valid; nothing downstream
// gets upset about it.
%hook YTIPlayerResponse
- (BOOL)isMonetized { YTLFIRE("YTIPlayerResponse", "isMonetized"); return ytlBool(@"noAds") ? NO : YES; } // Tell the app the video isn't monetized.
- (NSMutableArray *)playerAdsArray    { YTLFIRE("YTIPlayerResponse", "playerAdsArray"); return ytlBool(@"noAds") ? [NSMutableArray array] : %orig; }
- (NSMutableArray *)adPlacementsArray { YTLFIRE("YTIPlayerResponse", "adPlacementsArray"); return ytlBool(@"noAds") ? [NSMutableArray array] : %orig; } // DAI / bumpers hide here.
- (NSMutableArray *)adSlotsArray      { YTLFIRE("YTIPlayerResponse", "adSlotsArray"); return ytlBool(@"noAds") ? [NSMutableArray array] : %orig; } // ...and here too.
%end

// REMOVED: five Shorts/Reels ad-slot hooks (YTIReelWatchSequenceAdsConfig, YTIReelItemWatchResponse,
// YTIShortsAdsRenderer, YTIReelNonVideoAdRenderer, YTIReelPlayerOverlayRenderer), each nulling an
// adSlotsArray. Verified on-device 2026-09-23: ads still appear while scrolling Shorts, so the
// hooks install but achieve nothing -- Shorts ads do not come through adSlotsArray. Investigation
// was cancelled as low value. Don't re-add this shape; find where the Shorts ad actually enters
// (an ELM renderer or the reel sequence response) before trying again.

// Spam signals are the fingerprinting blob the app ships with ad requests.
// Hand back nil and it stops asking about ads with our device in tow.
// (YT 21.x moved these off YTDataUtils onto YTAdShieldUtils -- both are +class methods.)
%hook YTAdShieldUtils
+ (id)spamSignalsDictionary { YTLFIRE("YTAdShieldUtils", "spamSignalsDictionary"); return ytlBool(@"noAds") ? nil : %orig; }
+ (id)spamSignalsDictionaryWithoutIDFA { YTLFIRE("YTAdShieldUtils", "spamSignalsDictionaryWithoutIDFA"); return ytlBool(@"noAds") ? nil : %orig; }
%end

// These two stamp ad context onto every InnerTube request. Skip %orig and the
// request goes out clean -- no ad context, so the server has less to serve against.
%hook YTAdsInnerTubeContextDecorator
- (void)decorateContext:(id)context { YTLFIRE("YTAdsInnerTubeContextDecorator", "decorateContext:"); if (!ytlBool(@"noAds")) %orig; }
%end

%hook YTAccountScopedAdsInnerTubeContextDecorator
- (void)decorateContext:(id)context { YTLFIRE("YTAccountScopedAdsInnerTubeContextDecorator", "decorateContext:"); if (!ytlBool(@"noAds")) %orig; }
%end

// (Removed dead YTPlaybackConfig setEnablePlayerAdUIRendering: -- absent on 21.x, and ads are
// already stripped at YTIPlayerResponse, so it was redundant belt-and-suspenders that never fired.)

// Belt and suspenders: if an ad break ever does start, swallow it. skipAd is
// the "skip" button's guts -- no-op it too so a stray break can't wedge.
// (Removed the dead YTAdController hook — that class is gone in YT 21.x, and ads are already
// killed at the source via YTIPlayerResponse above. It was doing nothing.)

// elementData is the raw bytes for one EML feed element. It's called on EVERY
// nested renderer, not just section roots -- keep that in mind below, it bites.
%hook YTIElementRenderer
- (NSData *)elementData { YTLFIRE("YTIElementRenderer", "elementData");
    NSData *orig = %orig;

    // We're already looking at every element's bytes, so this is a free ride:
    // scan here to cache multi-image community-post URL groups (see cache up top).
    if (ytlBool(@"postManager")) ytlScanAndCacheImages(orig);

    // hasAdLoggingData is the app's own "this is an ad" tell. Trust it -- nil out
    // the whole element and the ad never renders.
    if (ytlBool(@"noAds") && self.hasCompatibilityOptions && self.compatibilityOptions.hasAdLoggingData)
        return nil;

    NSString *description = [self description];

    // WARNING: only match UNAMBIGUOUS ad names here. Generic layout names like
    // square_image_layout / carousel_headered_layout / text_image_button_layout
    // are ALSO used by community-post sub-renderers -- and since elementData
    // fires on every nested renderer, matching one of those nukes real posts too.
    NSArray *ads = @[@"brand_promo", @"text_search_ad", @"feed_ad_metadata",
                     @"statement_banner", @"ad_badge", @"promoted_sparkles_text_search_ad",
                     @"ads_video_bar"];
    // Note this is a SECOND, shorter ad list than isAdElementRenderer's -- deliberately, per the
    // warning above -- so it drifts on its own schedule and needs its own watch. Only counted
    // when noAds is actually on: with the feature off, zero matches is the correct answer and a
    // "this list is dead" warning would be pure noise.
    if (ytlBool(@"noAds")) {
        NSInteger adHit = -1;
        for (NSUInteger i = 0; i < ads.count; i++)
            if ([description containsString:ads[i]]) { adHit = (NSInteger)i; break; }
        static YTLFragStats adStats;
        ytlFragmentNote(&adStats, YTLCatAds, @"section-ads", ads, adHit, 200);
        if (adHit >= 0) return [NSData data];
    }

    NSArray *shortsToRemove = @[@"shorts_shelf.eml", @"shorts_video_cell.eml", @"6Shorts"];
    if (ytlBool(@"hideShorts")) {
        NSInteger shortsHit = -1;
        for (NSUInteger i = 0; i < shortsToRemove.count; i++)
            if ([description containsString:shortsToRemove[i]]) { shortsHit = (NSInteger)i; break; }
        static YTLFragStats shortsStats;
        ytlFragmentNote(&shortsStats, YTLCatShorts, @"hide-shorts", shortsToRemove, shortsHit, 200);
        // DRIFT: a Shorts shelf we have stopped recognising. The window watch above says "0/200
        // matched" eventually; this says WHICH spelling replaced ours, the first time one shows up.
        //
        // The family signal has to be narrow here or it cries wolf, which is worse than silence
        // because you then stop reading it. "shorts" appears in plenty of video titles and those
        // are in the description too -- so the test is not "mentions shorts", it is "has an EML
        // filename token containing short", which user text does not produce. We hand that token
        // to the report rather than the whole description, so a shelf carrying several .eml names
        // can't get the wrong one quoted back at us.
        //
        // Gate FIRST. This is a per-element feed path; a regex on every element is not a cost a
        // release build should pay before anyone has asked a question.
        if (shortsHit < 0 && ytlLogEnabled(YTLLogLevelWarn, YTLCatShorts)) {
            NSRange r = [description rangeOfString:@"[a-z0-9_]*short[a-z0-9_]*\\.eml"
                                           options:NSRegularExpressionSearch | NSCaseInsensitiveSearch];
            if (r.location != NSNotFound)
                ytlDriftWarn(YTLCatShorts, @"a Shorts shelf",
                             [description substringWithRange:r], @"hideShorts");
        }
        // The history* exclusion is applied AFTER the watch on purpose: a shelf we matched and
        // then spared is still evidence the fragment is alive, which is what the watch is for.
        if (shortsHit >= 0 && ![description containsString:@"history*"]) return nil;
    }

    return orig;
}
%end

// AD-HEURISTIC DRIFT WATCH
//
// The problem this exists for: a SERVER-side YouTube update cannot break a selector -- the binary
// is untouched -- but it can rename the EML identifiers we substring-match on, and that failure is
// completely silent. An ad we no longer recognise just shows up like content.
//
// We cannot log what we failed to identify. But we have TWO independent detectors -- the
// structural one (compatibilityOptions.hasAdLoggingData) and the identifier list -- and their
// DISAGREEMENT is the early warning we can actually observe:
//
//   struct=1 strings=0   the list is going stale; only the structural path is still catching
//                        these. Still correct today, broken the day YouTube drops adLoggingData.
//   struct=0 strings=1   the list is load-bearing and earning its keep.
//   both                 healthy.
//
// Plus: identifiers that NEVER fire across a whole sweep are probably already dead, which is the
// other half of drift. Emitted as a periodic summary rather than per-element -- this is a hot path
// (every feed element) and a line each would drown the log it shares with FLAGREAD.
//
// This used to be FLAG_DEBUG-only, which made it useless for the job it exists for: ad-blocking
// is the headline feature, and a sweep of the SHIPPED build could say nothing at all about it.
// It is Warn/Debug through YTLLog now, so it ships -- the counters only start moving when
// someone raises the log level (see isAdElementRenderer for what that costs).
static void ytlAdHeuristicNote(BOOL structHit, NSInteger stringIdx, NSArray *adStrings,
                               NSString *desc) {
    static NSUInteger examined, total, nStruct, nString, nBoth;
    static uint32_t fired;                       // bit i = adStrings[i] has matched at least once
    static NSMutableSet<NSString *> *missed;     // identifiers on confirmed ads the list didn't catch
    static dispatch_once_t missedOnce;
    if (!ytlLogEnabled(YTLLogLevelWarn, YTLCatAds)) return;
    dispatch_once(&missedOnce, ^{ missed = [NSMutableSet set]; });

    // Count every element we LOOKED at, not just the ones we called an ad. The first version
    // returned early here on a non-ad, and that blind spot cost a whole sweep: a run that
    // recognised zero ads printed nothing at all, which reads exactly like "no ads appeared"
    // when it could equally mean "we stopped recognising them". Silence is not evidence.
    examined++;
    if (structHit || stringIdx >= 0) {
        total++;
        if (structHit && stringIdx < 0) {
            nStruct++;
            // The app says "ad", we did not. Keep the spelling. This is the ONLY place the
            // replacement identifier is ever visible: it is server-delivered, so there is no
            // dump to go and look it up in (see the message below). Bounded and locked -- the
            // counters above race harmlessly, but a set mutated while another thread enumerates
            // it does not, and this sits on a per-element feed path.
            @synchronized (missed) {
                NSString *tok = missed.count < 12 ? ytlIdentifierToken(desc) : nil;
                if (tok) [missed addObject:tok];
            }
        }
        else if (!structHit && stringIdx >= 0) nString++;
        else nBoth++;
        if (stringIdx >= 0 && stringIdx < 32) fired |= (1u << stringIdx);
    }
    if (examined % 500) return;

    // Zero ads across 500 elements. On a non-Premium account that is not a quiet feed.
    if (total == 0) {
        YTLLogW(YTLCatAds, @"ad heuristic: examined %lu elements and recognised ZERO ads -- "
                           @"BOTH detectors are silent (structural hasAdLoggingData and the "
                           @"identifier list). Do NOT go looking for these in the binary: they "
                           @"are server-delivered and nearly all of them are absent from it even "
                           @"while they work (AGENTS.md section 7). Capture a live element "
                           @"description instead [%@]",
                (unsigned long)examined, [adStrings componentsJoinedByString:@","]);
        return;
    }
    NSMutableArray *dead = [NSMutableArray array];
    for (NSUInteger i = 0; i < adStrings.count && i < 32; i++)
        if (!(fired & (1u << i))) [dead addObject:adStrings[i]];

    // structOnly == everything is the shape that actually matters: the identifier list has gone
    // completely stale and only hasAdLoggingData is still catching ads. Still correct today,
    // broken the day YouTube stops emitting adLoggingData -- which is the whole point of saying
    // so NOW rather than after someone reports ads coming back.
    //
    // The zeros are printed on purpose, and not only for the reader: a variable referenced ONLY
    // by a compiled-out log level is set-but-never-used in release, and -Werror fails the build
    // for it. Every counter a Debug line reads has to appear in a Warn line too, or not exist.
    if (nString == 0 && nBoth == 0) {
        NSString *seen;
        @synchronized (missed) { seen = [[missed allObjects] componentsJoinedByString:@","]; }
        YTLLogW(YTLCatAds, @"ad heuristic: %lu/%lu matches structural-only "
                           @"(stringOnly=%lu both=%lu) -- the identifier list is dead weight. "
                           @"Identifiers seen on confirmed ads that it missed: [%@]. Current "
                           @"list, for replacement: [%@]",
                (unsigned long)nStruct, (unsigned long)total, (unsigned long)nString,
                (unsigned long)nBoth, seen.length ? seen : @"none captured",
                [adStrings componentsJoinedByString:@","]);
    }
    else
        YTLLogD(YTLCatAds, @"ad heuristic: %lu ads in %lu elements "
                           @"(structOnly=%lu stringOnly=%lu both=%lu) neverFired=[%@]",
                (unsigned long)total, (unsigned long)examined, (unsigned long)nStruct,
                (unsigned long)nString, (unsigned long)nBoth,
                [dead componentsJoinedByString:@","]);
}

// Returns YES if an element renderer is an ad (EML-based, YouTube 19+)
static BOOL isAdElementRenderer(YTIElementRenderer *elementRenderer) {
    if (!elementRenderer) return NO;
    BOOL structHit = ([elementRenderer respondsToSelector:@selector(hasCompatibilityOptions)] &&
                      elementRenderer.hasCompatibilityOptions &&
                      elementRenderer.compatibilityOptions.hasAdLoggingData);
    // The short-circuit is now RUNTIME-gated rather than compile-gated, which is exactly the
    // trade the logger was built to make possible. The structural answer is authoritative, so a
    // normal build still returns here without paying for a -description scan on every feed
    // element. But the drift watch needs BOTH answers for the SAME element -- comparing two
    // detectors means computing two detectors -- so when someone switches ads logging on for a
    // sweep, we stop short-circuiting and pay for it, on their say-so, in the build they already
    // have installed. Costs nothing when logging is off, which is the default.
    if (structHit && !ytlLogEnabled(YTLLogLevelWarn, YTLCatAds)) return YES;
    NSString *desc = [elementRenderer description];
    NSArray *adStrings = @[@"brand_promo", @"product_carousel", @"product_engagement_panel",
                           @"product_item", @"text_search_ad", @"feed_ad_metadata",
                           @"statement_banner", @"ad_badge", @"promoted_sparkles_text_search_ad",
                           @"shopping_companion", @"ads_video_bar"];
    NSInteger hit = -1;
    for (NSUInteger i = 0; i < adStrings.count; i++) {
        if ([desc containsString:adStrings[i]]) { hit = (NSInteger)i; break; }
    }
    ytlAdHeuristicNote(structHit, hit, adStrings, desc);
    return structHit || hit >= 0;
}

// Filters ad sections and unwanted shelves from a section renderer array (makes a copy, safe for ASDK)
static NSMutableArray *ytlFilteredSections(NSArray *array) {
    if (!array) return nil;
    BOOL filterAds = ytlBool(@"noAds");
    BOOL filterContinueWatching = ytlBool(@"noContinueWatching");

    if (!filterAds && !filterContinueWatching)
        return [array mutableCopy];

    NSMutableArray *filtered = [array mutableCopy];
    NSIndexSet *removeIndexes = [filtered indexesOfObjectsPassingTest:^BOOL(id sectionRenderer, NSUInteger idx, BOOL *stop) {
        // Filter ads embedded inside shelf renderers
        if (filterAds && [sectionRenderer isKindOfClass:%c(YTIShelfRenderer)]) {
            YTIHorizontalListRenderer *hList = ((YTIShelfRenderer *)sectionRenderer).content.horizontalListRenderer;
            NSMutableArray *items = hList.itemsArray;
            NSIndexSet *adIndexes = [items indexesOfObjectsPassingTest:^BOOL(YTIHorizontalListSupportedRenderers *item, NSUInteger i, BOOL *s) {
                return isAdElementRenderer(item.elementRenderer);
            }];
            [items removeObjectsAtIndexes:adIndexes];
        }

        if (![sectionRenderer isKindOfClass:%c(YTIItemSectionRenderer)])
            return NO;

        YTIItemSectionRenderer *section = (YTIItemSectionRenderer *)sectionRenderer;
        NSMutableArray *contents = section.contentsArray;

        // Filter ad items within multi-item sections
        if (filterAds && contents.count > 1) {
            NSIndexSet *adIndexes = [contents indexesOfObjectsPassingTest:^BOOL(YTIItemSectionSupportedRenderers *item, NSUInteger i, BOOL *s) {
                return isAdElementRenderer(item.elementRenderer);
            }];
            [contents removeObjectsAtIndexes:adIndexes];
        }

        YTIItemSectionSupportedRenderers *firstItem = contents.firstObject;
        YTIElementRenderer *elementRenderer = firstItem.elementRenderer;

        // EML-based ad check (YouTube 19+)
        if (filterAds && isAdElementRenderer(elementRenderer))
            return YES;

        // Legacy typed-renderer ad check (older YouTube)
        if (filterAds && (firstItem.hasPromotedVideoRenderer ||
                          firstItem.hasCompactPromotedVideoRenderer ||
                          firstItem.hasPromotedVideoInlineMutedRenderer))
            return YES;

        // Horizontal card list shelf (Continue Watching, Explore different subjects, etc.)
        if (filterContinueWatching) {
            NSString *desc = [elementRenderer description];
            if (ytlIsHorizontalCardList(desc))
                return YES;
        }

        return NO;
    }];
    [filtered removeObjectsAtIndexes:removeIndexes];
    return filtered;
}

// Hook YTInnerTubeCollectionViewController (parent of YTSectionListViewController) to filter sections
// at the rendered-state level — safe for ASDK, operates on a copy not the raw proto model
%hook YTInnerTubeCollectionViewController
- (void)displaySectionsWithReloadingSectionControllerByRenderer:(id)renderer { YTLFIRE("YTInnerTubeCollectionViewController", "displaySectionsWithReloadingSectionControllerByRenderer:");
    NSMutableArray *sectionRenderers = ytlSafeValueForKey(self, @"_sectionRenderers", @"feedFilter", YTL_SITE);
    NSMutableArray *filtered = ytlFilteredSections(sectionRenderers);
    if (filtered) ytlSafeSetValue(self, filtered, @"_sectionRenderers", @"feedFilter", YTL_SITE);
    %orig;
}
- (void)addSectionsFromArray:(NSArray *)array { YTLFIRE("YTInnerTubeCollectionViewController", "addSectionsFromArray:");
    NSMutableArray *filtered = ytlFilteredSections(array);
    %orig(filtered ?: array);
}
%end

// Remove statement_banner promo views at the view layer (only when noAds is on)
%hook _ASDisplayView
- (void)didMoveToWindow { YTLFIRE("_ASDisplayView", "didMoveToWindow");
    %orig;
    if (!ytlBool(@"noAds")) return;
    NSString *identifier = self.accessibilityIdentifier;
    if (ytlIsStatementBanner(identifier))
        [self removeFromSuperview];
}
%end

// ============================================================================
// PREMIUM PROMO / INTERSTITIAL SUPPRESSION
// ============================================================================

// NOYTPremium (https://github.com/PoomSmart/NoYTPremium)
// Alert
%hook YTCommerceEventGroupHandler
- (void)addEventHandlers { YTLFIRE("YTCommerceEventGroupHandler", "addEventHandlers");}
%end

// Full-screen
%hook YTInterstitialPromoEventGroupHandler
- (void)addEventHandlers { YTLFIRE("YTInterstitialPromoEventGroupHandler", "addEventHandlers");}
%end

%hook YTPromosheetEventGroupHandler
- (void)addEventHandlers { YTLFIRE("YTPromosheetEventGroupHandler", "addEventHandlers");}
%end

%hook YTPromoThrottleControllerImpl
- (BOOL)canShowThrottledPromo { YTLFIRE("YTPromoThrottleControllerImpl", "canShowThrottledPromo"); return NO; }
- (BOOL)canShowThrottledPromoWithFrequencyCap:(id)arg1 { YTLFIRE("YTPromoThrottleControllerImpl", "canShowThrottledPromoWithFrequencyCap:"); return NO; }
- (BOOL)canShowThrottledPromoWithFrequencyCaps:(id)arg1 { YTLFIRE("YTPromoThrottleControllerImpl", "canShowThrottledPromoWithFrequencyCaps:"); return NO; }
%end

%hook YTIShowFullscreenInterstitialCommand
- (BOOL)shouldThrottleInterstitial { YTLFIRE("YTIShowFullscreenInterstitialCommand", "shouldThrottleInterstitial"); return YES; }
%end

// "Try new features" in settings
%hook YTSettingsSectionItemManager
- (void)updatePremiumEarlyAccessSectionWithEntry:(id)arg1 { YTLFIRE("YTSettingsSectionItemManager", "updatePremiumEarlyAccessSectionWithEntry:");}
%end

// Survey
%hook YTSurveyController
- (void)showSurveyWithRenderer:(id)arg1 surveyParentResponder:(id)arg2 { YTLFIRE("YTSurveyController", "showSurveyWithRenderer:surveyParentResponder:");}
%end

// ============================================================================
// NAVIGATION BAR & SEARCH
//   cast disable, nav-button hiding, voice search, search history
// ============================================================================

// Navbar Stuff
// Disable Cast
%hook MDXPlaybackRouteButtonController
- (BOOL)isPersistentCastIconEnabled { YTLFIRE("MDXPlaybackRouteButtonController", "isPersistentCastIconEnabled"); return ytlBool(@"noCast") ? NO : YES; }
- (void)updateRouteButton:(id)arg1 { YTLFIRE("MDXPlaybackRouteButtonController", "updateRouteButton:"); if (!ytlBool(@"noCast")) %orig; }
- (void)updateAllRouteButtons { YTLFIRE("MDXPlaybackRouteButtonController", "updateAllRouteButtons"); if (!ytlBool(@"noCast")) %orig; }
%end

// YT 21.x moved these settings onto YTSettingsImpl (was YTSettings).
%hook YTSettingsImpl
- (void)setDisableMDXDeviceDiscovery:(BOOL)arg1 { YTLFIRE("YTSettingsImpl", "setDisableMDXDeviceDiscovery:"); %orig(ytlBool(@"noCast")); }
- (BOOL)areHintsDisabled { YTLFIRE("YTSettingsImpl", "areHintsDisabled"); return ytlBool(@"noHints") ? YES : NO; }
- (void)setHintsDisabled:(BOOL)arg1 { YTLFIRE("YTSettingsImpl", "setHintsDisabled:"); ytlBool(@"noHints") ? %orig(YES) : %orig; }
%end

// Hide Navigation Bar Buttons
%hook YTRightNavigationButtons
- (void)layoutSubviews { YTLFIRE("YTRightNavigationButtons", "layoutSubviews");
    %orig;

    if (ytlBool(@"noNotifsButton")) self.notificationButton.hidden = YES;
    if (ytlBool(@"noSearchButton")) self.searchButton.hidden = YES;
    // AUDIT: the cast button has an accessor (-MDXButton) exactly like the two above. We were
    // scanning every subview and string-comparing accessibilityIdentifier against
    // "id.mdx.playbackroute.button" to find the same object the class hands out directly. Ask the
    // view for its button; identifiers are for tests and traces, not for lookups.
    if (ytlBool(@"noCast") && [self respondsToSelector:@selector(MDXButton)]) self.MDXButton.hidden = YES;

    // Voice search has no accessor on this class, so it stays a scan -- and it is the fragile
    // one: it matches on a LOCALISED accessibility label, so it only works while the app's
    // locale resolves "search.voice.access" to whatever the button happens to say. Left alone
    // because there is nothing better to ask, not because it is good.
    if (ytlBool(@"noVoiceSearchButton")) {
        for (UIView *subview in self.subviews)
            if ([subview.accessibilityLabel isEqualToString:NSLocalizedString(@"search.voice.access", nil)])
                subview.hidden = YES;
    }
}
%end

%hook YTSearchViewController
- (void)viewDidLoad { YTLFIRE("YTSearchViewController", "viewDidLoad");
    %orig;

    if (ytlBool(@"noVoiceSearchButton")) ytlSafeSetValue(self, @(NO), @"_isVoiceSearchAllowed", @"noVoiceSearchButton", YTL_SITE);
}

- (void)setSuggestions:(id)arg1 { YTLFIRE("YTSearchViewController", "setSuggestions:"); if (!ytlBool(@"noSearchHistory")) %orig; }
%end

%hook YTPersonalizedSuggestionsCacheProvider
- (id)activeCache { YTLFIRE("YTPersonalizedSuggestionsCacheProvider", "activeCache"); return ytlBool(@"noSearchHistory") ? nil : %orig; }
%end

// ============================================================================
// WATCH PAGE & PLAYER OVERLAY
//   related videos, sticky navbar, logo, subbar, overlay controls, HUD,
//   watermarks, miniplayer, progress bar
// ============================================================================

// Remove Videos Section Under Player
%hook YTWatchNextResultsViewController
- (void)setVisibleSections:(NSInteger)arg1 { YTLFIRE("YTWatchNextResultsViewController", "setVisibleSections:");
    arg1 = (ytlBool(@"noRelatedWatchNexts")) ? 1 : arg1;
    %orig(arg1);
}
%end

%hook YTHeaderView
// Stick Navigation bar
- (BOOL)stickyNavHeaderEnabled { YTLFIRE("YTHeaderView", "stickyNavHeaderEnabled"); return ytlBool(@"stickyNavbar") ? YES : %orig; }

// Hide YouTube Logo
- (void)setCustomTitleView:(UIView *)customTitleView { YTLFIRE("YTHeaderView", "setCustomTitleView:"); if (!ytlBool(@"noYTLogo")) %orig; }
- (void)setTitle:(NSString *)title { YTLFIRE("YTHeaderView", "setTitle:"); ytlBool(@"noYTLogo") ? %orig(@"") : %orig; }
%end

#ifdef YTL_DEBUG_BUILD
// Debug/logging builds: crop the home YouTube wordmark to its left half ("You") so a device running
// a diagnostic build is obvious at a glance — fixes the "which build am I on?" confusion. Compile-
// gated; a normal build contains none of this. Applied via YTHeaderLogoControllerImpl below.
static UIImage *ytlDebugCropLogo(UIImage *img) {
    CGImageRef cg = img.CGImage;
    if (!cg) return img;
    size_t w = CGImageGetWidth(cg), h = CGImageGetHeight(cg);
    CGImageRef cropped = CGImageCreateWithImageInRect(cg, CGRectMake(0, 0, (size_t)(w * 0.5), h));  // left ½ ≈ "You"
    if (!cropped) return img;
    UIImage *out = [UIImage imageWithCGImage:cropped scale:img.scale orientation:img.imageOrientation];
    CGImageRelease(cropped);
    return out;
}
#endif

// Premium logo.
//
// AUDIT. This identifies an image by substring-matching its DEBUG DESCRIPTION -- `-[UIImage
// description]` happens to mention the asset name, so we read it like an API. It is the purest
// keyhole in the file: a format Apple owes nobody stability on, used as a lookup key.
//
// It is also expensive in a way the old shape hid. This is %hook UIImageView -setImage:, which
// fires for EVERY image view in the entire app -- every feed thumbnail, every avatar, every
// frame of a scrolling list -- and the old code built an NSBundle from a path string on each of
// those calls before deciding it had nothing to do. The bundle is now built once.
//
// Left in place rather than deleted because I cannot prove it never fires: the note below says
// the HOME wordmark moved to YTHeaderLogoControllerImpl and this classic path is dead there, but
// other surfaces (settings, about) may still set a plain youtube_logo image view. So it logs
// instead. If a device session never prints "premium logo: swapped", it is dead and can go --
// and that is a fact to collect, not to assume in either direction.
static NSBundle *ytlInnertubeResourcesBundle(void) {
    static NSBundle *bundle;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [[[NSBundle mainBundle] resourcePath]
            stringByAppendingPathComponent:@"Frameworks/Module_Framework.framework/Innertube_Resources.bundle"];
        bundle = [NSBundle bundleWithPath:path];
    });
    return bundle;
}

%hook UIImageView
- (void)setImage:(UIImage *)image { YTLFIRE("UIImageView", "setImage:");
    if (!image || !ytlBool(@"premiumYTLogo")) return %orig;

    NSString *desc = [image description];
    NSString *swap = nil;
    if ([desc containsString:@"Resources: youtube_logo)"])           swap = @"youtube_premium_logo";
    else if ([desc containsString:@"Resources: youtube_logo_dark)"]) swap = @"youtube_premium_logo_white";
    if (!swap) return %orig;

    UIImage *premium = [UIImage imageNamed:swap inBundle:ytlInnertubeResourcesBundle()
                     compatibleWithTraitCollection:nil];
    YTLLogI(YTLCatCore, @"premium logo: swapped -> %@ (%@)", swap, premium ? @"found" : @"MISSING from the bundle");
    %orig(premium ?: image);
}
%end

// The home wordmark is built by YTHeaderLogoControllerImpl (present on 21.25.x AND 21.31.x), NOT by a
// plain UIImageView -setImage: with a "Resources: youtube_logo)" name — that classic path is dead on
// these versions (it's an asset-catalog image now), which is why the earlier -setImage: crop silently
// no-op'd. Hook the controller's apply point instead: crop the default wordmark to its left half ("You")
// and force needsRescaling:YES so the logo view refits to the narrower image rather than stretching
// "You" back out to the full wordmark width. Yoodle (doodle) logos are left untouched.
//
// This hook is ALWAYS compiled (a named %group here would suppress Logos' auto-%init of the ~100
// ungrouped hooks — see the note above the %ctor). The crop is gated on YTL_DEBUG_BUILD, so a shipped
// build gets an inert %orig passthrough — exactly the pattern the ELM TRACE hooks use.
@interface YTHeaderLogoControllerImpl : NSObject
- (void)updateLogoWithImage:(UIImage *)image needsRescaling:(BOOL)rescaling withYoodle:(BOOL)yoodle;
@end

%hook YTHeaderLogoControllerImpl
- (void)updateLogoWithImage:(UIImage *)image needsRescaling:(BOOL)rescaling withYoodle:(BOOL)yoodle { YTLFIRE("YTHeaderLogoControllerImpl", "updateLogoWithImage:needsRescaling:withYoodle:");
#ifdef YTL_DEBUG_BUILD
    if (image && !yoodle) {
        UIImage *cropped = ytlDebugCropLogo(image);
        YTLLogD(YTLCatCore, @"debug-logo: crop %.0fx%.0f -> %.0fx%.0f (rescale %d->1)",
               image.size.width, image.size.height, cropped.size.width, cropped.size.height, rescaling);
        return %orig(cropped, YES, NO);
    }
#endif
    %orig(image, rescaling, yoodle);
}
%end

// ============================================================================
// OPEN-IN-APP URL SCHEME (libreyt://) — hand a YouTube link from Safari to THIS patched app
//   A Safari share Shortcut / action / web-extension opens `libreyt://watch?v=ID` (or
//   `libreyt://open?url=<percent-encoded youtube url>`); we translate it to YouTube's OWN
//   vnd.youtube://ID deeplink and pass it to %orig, so the app's native watch handling plays it.
//   The `libreyt` scheme is registered in Info.plist at build time (append-only — see build step) and
//   only this app claims it, so it survives Sideloadly's bundle-id mangling. YouTube has no scene
//   manifest, so the classic YTAppDelegate application:openURL:options: is the entry point.
// ============================================================================

// Best-effort 11-char video id out of a standard YouTube URL string (watch?v / youtu.be / shorts /
// embed / live / v). Returns nil if none found; the caller falls back to other forms.
static NSString *ytlVideoIDFromYouTubeURLString(NSString *s) {
    if (!s.length) return nil;
    NSURL *u = [NSURL URLWithString:s];
    if ([u.host.lowercaseString hasSuffix:@"youtu.be"] && u.path.length > 1)
        return [[[u.path substringFromIndex:1] componentsSeparatedByString:@"/"] firstObject];
    for (NSString *m in @[@"/shorts/", @"/embed/", @"/live/", @"/v/"]) {
        NSRange r = [s rangeOfString:m];
        if (r.location != NSNotFound)
            return [[[s substringFromIndex:NSMaxRange(r)] componentsSeparatedByCharactersInSet:
                     [NSCharacterSet characterSetWithCharactersInString:@"/?&#"]] firstObject];
    }
    for (NSURLQueryItem *q in [NSURLComponents componentsWithURL:(u ?: [NSURL new]) resolvingAgainstBaseURL:NO].queryItems)
        if ([q.name isEqualToString:@"v"] && q.value.length) return q.value;
    return nil;
}

// Extract the video id from the libreyt:// forms we accept.
static NSString *ytlVideoIDFromLibreURL(NSURL *url) {
    if (!url) return nil;
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *v = nil, *embedded = nil;
    for (NSURLQueryItem *q in c.queryItems) {
        if ([q.name isEqualToString:@"v"] && q.value.length) v = q.value;                    // libreyt://watch?v=ID
        else if ([q.name isEqualToString:@"url"] && q.value.length) embedded = q.value;      // libreyt://open?url=<enc>
    }
    if (v.length) return v;
    if (embedded.length) {
        NSString *dec = [embedded stringByRemovingPercentEncoding] ?: embedded;
        NSString *fromEmbedded = ytlVideoIDFromYouTubeURLString(dec);
        if (fromEmbedded.length) return fromEmbedded;
    }
    NSString *host = c.host.lowercaseString;
    if ([host isEqualToString:@"youtu.be"] || [host hasSuffix:@"youtube.com"])               // libreyt://youtu.be/ID
        return ytlVideoIDFromYouTubeURLString([url.absoluteString stringByReplacingOccurrencesOfString:@"libreyt://" withString:@"https://"]);
    if (c.host.length) return c.host;                                                        // libreyt://VIDEOID
    return nil;
}

// Static analysis (ipsw class-dump, 21.25.5) shows YTAppDelegate implements the LEGACY
// application:openURL:sourceApplication:annotation: — NOT the modern openURL:options: variant — so iOS
// delivers custom-scheme opens HERE. Hooking openURL:options: would silently never fire. The leading
// YTLDBG is a path-trace (debug only) so an on-device test proves this is the live entry point.
@interface YTAppDelegate : NSObject
- (BOOL)application:(UIApplication *)application continueUserActivity:(NSUserActivity *)activity restorationHandler:(void (^)(NSArray<id<UIUserActivityRestoring>> *))restorationHandler;
@end
%hook YTAppDelegate
- (BOOL)application:(UIApplication *)application openURL:(NSURL *)url sourceApplication:(NSString *)sourceApplication annotation:(id)annotation { YTLFIRE("YTAppDelegate", "application:openURL:sourceApplication:annotation:");
    YTLLogD(YTLCatCore, @"openURL(legacy): scheme=%@ url=%@", url.scheme, url.absoluteString);
    if ([url.scheme.lowercaseString isEqualToString:@"libreyt"]) {
        // libreyt://pip -- force-start PiP on the current player. Must be checked BEFORE
        // ytlVideoIDFromLibreURL, whose last resort is "treat the host as a video id" and would
        // happily try to play a video called "pip".
        if ([url.host.lowercaseString isEqualToString:@"pip"]) {
            ytlStartPiPNow();
            return YES;
        }
        NSString *vid = ytlVideoIDFromLibreURL(url);
        if (vid.length) {
            // Drive the app's UNIVERSAL-LINK path (the same handler a real youtube.com tap uses), which
            // navigates to the watch page. The vnd.youtube://<id> scheme only opened the app to Home on
            // the logged-in full build (static analysis: watch nav is a watchEndpoint command, not URL
            // re-parsing). Fall back to the scheme deeplink only if the activity path declines.
            NSString *watch = [@"https://www.youtube.com/watch?v=" stringByAppendingString:vid];
            NSUserActivity *act = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
            act.webpageURL = [NSURL URLWithString:watch];
            BOOL handled = [self application:application continueUserActivity:act restorationHandler:^(NSArray<id<UIUserActivityRestoring>> *r){}];
            YTLLogD(YTLCatCore, @"open-in-app: %@ -> continueUserActivity %@ handled=%d", url.absoluteString, watch, handled);
            if (handled) return YES;
            NSURL *native = [NSURL URLWithString:[@"vnd.youtube://" stringByAppendingString:vid]];
            YTLLogW(YTLCatCore, @"open-in-app: fallback -> %@", native.absoluteString);
            if (native) return %orig(application, native, sourceApplication, annotation);
        }
        YTLLogW(YTLCatCore, @"open-in-app: no video id in %@", url.absoluteString);
        return NO;
    }
    return %orig;
}
%end

// Remove Subbar
%hook YTMySubsFilterHeaderView
- (void)setChipFilterView:(id)arg1 { YTLFIRE("YTMySubsFilterHeaderView", "setChipFilterView:"); if (!ytlBool(@"noSubbar")) %orig; }
%end

%hook YTHeaderContentComboView
- (void)enableSubheaderBarWithView:(id)arg1 { YTLFIRE("YTHeaderContentComboView", "enableSubheaderBarWithView:"); if (!ytlBool(@"noSubbar")) %orig; }
- (void)setFeedHeaderScrollMode:(int)arg1 { YTLFIRE("YTHeaderContentComboView", "setFeedHeaderScrollMode:"); ytlBool(@"noSubbar") ? %orig(0) : %orig; }
%end

%hook YTChipCloudCell
- (void)layoutSubviews { YTLFIRE("YTChipCloudCell", "layoutSubviews");
    if (self.superview && ytlBool(@"noSubbar")) {
        [self removeFromSuperview];
    } %orig;
}
%end

// The live player (weak → auto-nils), latched in didActivateNewPlaybackWithContentVideo: below.
// Declared up here so the overlay hooks can reach the player WITHOUT walking to a
// -playerViewController that doesn't exist on YT 21.x (YTMainAppControlsOverlayView has no such
// selector → unrecognized-selector crash; see the queue-paddle + pauseOnOverlay hooks).
static __weak YTPlayerViewController *gYTLPlayer;

%hook YTMainAppControlsOverlayView
// Hide Autoplay Switch
- (void)setAutoplaySwitchButtonRenderer:(id)arg1 { YTLFIRE("YTMainAppControlsOverlayView", "setAutoplaySwitchButtonRenderer:"); if (!ytlBool(@"hideAutoplay")) %orig; }

// Hide Subs Button
- (void)setClosedCaptionsOrSubtitlesButtonAvailable:(BOOL)arg1 { YTLFIRE("YTMainAppControlsOverlayView", "setClosedCaptionsOrSubtitlesButtonAvailable:"); ytlBool(@"hideSubs") ? %orig(NO) : %orig; }

// Pause On Overlay
- (void)setOverlayVisible:(BOOL)visible { YTLFIRE("YTMainAppControlsOverlayView", "setOverlayVisible:");
    %orig;

    if (!ytlBool(@"pauseOnOverlay")) return;

    // gYTLPlayer, not self.playerViewController — this overlay class has no such selector on YT 21.x.
    visible ? [gYTLPlayer pause] : [gYTLPlayer play];
}
%end

// Remove HUD Messages
%hook YTHUDMessageView
- (id)initWithMessage:(id)arg1 dismissHandler:(id)arg2 { YTLFIRE("YTHUDMessageView", "initWithMessage:dismissHandler:"); return ytlBool(@"noHUDMsgs") ? nil : %orig; }
%end

%hook YTColdConfig
// ============================================================================
// PLAYER CONFIG FLAGS (YTColdConfig / YTHotConfig)
// ============================================================================

// Hide Next & Previous buttons
- (BOOL)removeNextPaddleForSingletonVideos { YTLFIRE("YTColdConfig", "removeNextPaddleForSingletonVideos"); return ytlBool(@"hidePrevNext") ? YES : %orig; }
- (BOOL)removePreviousPaddleForSingletonVideos { YTLFIRE("YTColdConfig", "removePreviousPaddleForSingletonVideos"); return ytlBool(@"hidePrevNext") ? YES : %orig; }
// Replace Next & Previous with Fast Forward & Rewind buttons
- (BOOL)replaceNextPaddleWithFastForwardButtonForSingletonVods { YTLFIRE("YTColdConfig", "replaceNextPaddleWithFastForwardButtonForSingletonVods"); return ytlBool(@"replacePrevNext") ? YES : %orig; }
- (BOOL)replacePreviousPaddleWithRewindButtonForSingletonVods { YTLFIRE("YTColdConfig", "replacePreviousPaddleWithRewindButtonForSingletonVods"); return ytlBool(@"replacePrevNext") ? YES : %orig; }
// Disable Free Zoom  (21.x renamed the flag: dropped the "GlobalConfig" suffix)
- (BOOL)videoZoomFreeZoomEnabled { YTLFIRE("YTColdConfig", "videoZoomFreeZoomEnabled"); return ytlBool(@"noFreeZoom") ? NO : %orig; }
// Stick Sort Buttons in Comments Section
- (BOOL)enableHideChipsInTheCommentsHeaderOnScrollIos { YTLFIRE("YTColdConfig", "enableHideChipsInTheCommentsHeaderOnScrollIos"); return ytlBool(@"stickSortComments") ? NO : %orig; }
// REMOVED (21.36.6, verified by ipsw class-dump): enableChipsInTheCommentsHeaderIos,
// shouldUseAppThemeSetting and isLandscapeEngagementPanelSwipeRightToDismissEnabled are not
// implemented by YTColdConfig any more, so those hooks could never fire. Their toggles
// (hideSortComments, useSystemTheme) went with them. Don't re-add without checking the dump.
// Remove Video in Playlist By Swiping To The Right
- (BOOL)enableSwipeToRemoveInPlaylistWatchEp { YTLFIRE("YTColdConfig", "enableSwipeToRemoveInPlaylistWatchEp"); return YES; }
// Enable Old-style Minibar For Playlist Panel
- (BOOL)queueClientGlobalConfigEnableFloatingPlaylistMinibar { YTLFIRE("YTColdConfig", "queueClientGlobalConfigEnableFloatingPlaylistMinibar"); return ytlBool(@"playlistOldMinibar") ? NO : %orig; }
%end

// ---- Feed rotation lock -------------------------------------------------------------------
// Stop the FEED rotating with the device. YouTube turned this on at some point; tilting the
// phone on the home feed now flips it to landscape where it used to stay put.
//
// TWO DEAD ENDS before this, both worth recording:
//  1. Hooked a bare -iosEnableRotationEverywhere on YTColdConfig. Compiled, installed, no effect:
//     cold-config getters are namespaced per sub-config, so that string lives in the binary but
//     on YTColdConfigUiSystemsClientGlobalConfig(Impl), not YTColdConfig. A `strings` hit proves a
//     selector exists SOMEWHERE, never that it is on the class you are hooking.
//  2. Re-pointed at both real owners (-[YTColdConfig uiSystemsClientGlobalConfigIos…] and the
//     Impl). Still no effect -- and the flag-read trace proved why: `noFeedRotation` was read ZERO
//     times across a whole session, i.e. YouTube never consults that flag on this path at all.
//     The name matched the symptom; the code path didn't.
//
// So drive the real UIKit surface instead. `ipsw class-dump` says the app's root VC implements it:
//   -[YTAppViewControllerImpl supportedInterfaceOrientations]
// Fullscreen playback is unaffected because iOS asks the TOPMOST view controller, and YouTube's
// fullscreen path has its own implementations (YTWatchFullscreenViewController,
// YTWatchLayerViewController, YTAppReelWatchRootViewController all implement it). If a future
// build ever regresses that, the fix is to gate this on a tracked fullscreen flag rather than to
// widen the mask here.
// Gate: never clamp while the watch page is fullscreen, or tilting during playback gives you a
// PORTRAIT fullscreen instead of landscape (observed on device -- the earlier assumption that iOS
// would ask the topmost VC and leave the player alone was simply wrong; this root-VC answer does
// reach the player). -isWatchPageFullScreen is a real selector on 21.36.6 per class-dump, but it
// is one WE declare, so it goes through ytlSafeResponds like every other hand-declared send.
static BOOL ytlRotationLockActive(YTAppViewControllerImpl *appVC) {
    if (!ytlBool(@"noFeedRotation")) return NO;
    if (ytlSafeResponds(appVC, @selector(isWatchPageFullScreen), @"noFeedRotation", YTL_SITE)
        && [appVC isWatchPageFullScreen])
        return NO;                      // fullscreen video: let it rotate
    return YES;
}

%hook YTAppViewControllerImpl
// -supportedInterfaceOrientations alone only corrects the orientation AFTER the rotation has
// begun, so the feed visibly flicks to landscape and snaps back. Refusing autorotation up front
// is what stops the flick. YTAppViewControllerImpl does not implement this itself (class-dump),
// so there is no %orig to chain -- UIViewController's default is YES, which is what we return.
- (BOOL)shouldAutorotate { YTLFIRE("YTAppViewControllerImpl", "shouldAutorotate");
    return ytlRotationLockActive(self) ? NO : YES;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { YTLFIRE("YTAppViewControllerImpl", "supportedInterfaceOrientations");
    if (!ytlRotationLockActive(self)) return %orig;
    return UIInterfaceOrientationMaskPortrait;
}
%end

// ============================================================================
// QUEUE — our own "watch queue" (Premium's is a lie, we built a real one)
// ============================================================================
// We chased YouTube's native mobile queue for a while. Dead end: it's gated on
// the SERVER. For a non-Premium account the "Add to queue" button ships with an
// upsell command baked in -- there's no client-side queue action to hook, no flag
// to flip. Verified the hard way (RE'd the binary, traced the commands on device).
// So forget theirs -- here's ours:
//   * an "Add to queue" / "View queue" row injected into YouTube's OWN ⋯ / long-press menu
//     (ytlInjectQueueActions), on every surface incl. the channel-Videos grid -- we RE'd the
//     menu-build choke point (-[YTMenuController actionsForRenderers:]) to get there; see
//     re/ELM_RE.md. (This replaced a per-cell long-press gesture that only reached home/search.)
//   * the video ID falls right out of the cell thumbnail URL, i.ytimg.com/vi/<ID>/ --
//     no need to parse protobufs or dig through the cell's guts
//   * when a video ends we just play the next one  (playbackControllerDidFinishPlayback:)
//     by opening vnd.youtube://<ID>, the same deep-link the app uses on itself.
// It's in-memory and deduped. So is theirs -- neither survives a relaunch.

// The list itself. @synchronized on everything because feed cells and the player
// poke it from different threads. Deduped: adding a video twice is a no-op.
// ONE metadata store for both queue UIs.
//
// The queue sheet already fetched titles from YouTube's oEmbed endpoint and cached them in the
// view controller. The native panel needs the same three strings, and a second private cache
// would mean the two lists could disagree about the same video -- so it lives here instead and
// both read it.
//
// Why oEmbed at all: the long-press gives us a videoID lifted from the cell's thumbnail URL and
// nothing else. The cell's own title is an ASDK node's text, which is exactly the kind of thing
// that moves between YouTube releases; a documented endpoint that takes a videoID does not.
static NSMutableDictionary<NSString *, NSString *> *gYTLMetaTitle;
static NSMutableDictionary<NSString *, NSString *> *gYTLMetaChannel;
// videoID -> the YTIPlaylistPanelVideoRenderer the panel is drawing for it.
//
// The rows are built at INSERT time, when oEmbed has not answered yet, so they go in showing the
// videoID. Rebuilding the panel later reuses the very same renderer objects off the queue items,
// so a rebuild alone changes nothing -- which is exactly the "some stay as video ID and not the
// title" report. Hold them here and edit them in place when the title arrives.
// PATH COVERAGE for the queue subsystem.
//
// The queue has roughly two dozen branch outcomes and a hand-walk reaches maybe six of them, so
// "it worked when I tried it" has repeatedly meant "the three paths I happened to take worked".
// Every bug in this feature so far lived on a path nobody had exercised: the flush-on-latch
// ordering, the frozen panel renderer, the stale-cache race, the feed auto-preview seed.
//
// Markers COUNT, they do not latch. The first draft latched on a static BOOL and that made it
// blind to the one bug it was built after: the frozen panel was a rebuild running once per
// session instead of once per add, and under a latch "ran once" and "ran once because it is
// stuck" print the identical line. A count separates them -- and the count is also the only way
// to see ordering, since a latched marker says nothing about the second time through.
//
// Markers also carry VALUES, because path coverage alone measures the wrong axis here. Six of the
// seven bugs this feature has produced were a correct path carrying a wrong value: play-next
// computing index 0, the verb being dropped, rows missing their title, the highlight reading a
// racing cache. "append.accepted" tells you none of that; "append.accepted vid=X at=2 np=1 of=4"
// tells you all of it. The first few hits print in full, then it is tally-only, so a hot path
// cannot flood the capture.
//
// Debug level, so the whole mechanism -- struct, counter, string literal -- compiles out of
// release. Gate on YTL_LOG_FLOOR in plain integers, never the enum (AGENTS.md section 9: the
// preprocessor reads an unknown identifier as 0 and the comparison silently inverts).
//
// Keep the names in tools/qpathcov.py in step with these. A marker with no entry there is
// reported as unknown rather than silently ignored, which is the failure mode that makes
// coverage tools lie.
#if YTL_LOG_FLOOR >= YTL_LVL_DEBUG

typedef struct YTLQPathSlot {
    const char *name;
    unsigned long count;          // times this branch was taken this launch
    unsigned long tallied;        // count as of the last tally line, so a flush prints only deltas
    struct YTLQPathSlot *next;
    BOOL linked;
} YTLQPathSlot;

static YTLQPathSlot *gYTLQPathHead = NULL;
static os_unfair_lock gYTLQPathLock = OS_UNFAIR_LOCK_INIT;

// Returns the 1-based occurrence number so the call site can decide whether to print a payload.
// Locked rather than atomic because the list link and the bump have to agree: the meta-fetch
// completion runs off the URLSession queue while everything else is on main.
static unsigned long ytlQPathBump(YTLQPathSlot *slot) {
    os_unfair_lock_lock(&gYTLQPathLock);
    if (!slot->linked) { slot->linked = YES; slot->next = gYTLQPathHead; gYTLQPathHead = slot; }
    unsigned long n = ++slot->count;
    os_unfair_lock_unlock(&gYTLQPathLock);
    return n;
}

// Build the line under the lock, emit it outside: the logger is re-entrant-guarded but there is
// no reason to hold our lock across a file write.
static void ytlQPathFlush(const char *why) {
    NSMutableString *tally = [NSMutableString string];
    os_unfair_lock_lock(&gYTLQPathLock);
    for (YTLQPathSlot *s = gYTLQPathHead; s; s = s->next) {
        if (s->count == s->tallied) continue;
        [tally appendFormat:@"%s=%lu ", s->name, s->count];
        s->tallied = s->count;
    }
    os_unfair_lock_unlock(&gYTLQPathLock);
    if (tally.length) YTLLogD(YTLCatQueue, @"QPATH TALLY (%s) %@", why, tally);
}

// A sweep pulls Documents/YTLite.log while the app is still running, and a force-quit from the
// app switcher does not deliver willTerminate -- so a tally that only fired at exit would usually
// never be written at all. Tick it instead, and flush on background as a bonus.
static void ytlQPathStartReporting(void) {
    static dispatch_source_t timer;
    if (timer) return;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC),
                              15 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ ytlQPathFlush("tick"); });
    dispatch_resume(timer);
    for (NSNotificationName n in @[UIApplicationDidEnterBackgroundNotification,
                                   UIApplicationWillTerminateNotification])
        [NSNotificationCenter.defaultCenter addObserverForName:n object:nil queue:nil
                                                    usingBlock:^(NSNotification *note) {
            ytlQPathFlush(note.name.UTF8String);
        }];
}

#define YTLQPATH_PAYLOAD_LIMIT 5

#define YTLQPATH(name) do { \
    static YTLQPathSlot _slot = { name, 0, 0, NULL, NO }; \
    unsigned long _n = ytlQPathBump(&_slot); \
    if (_n <= YTLQPATH_PAYLOAD_LIMIT) YTLLogD(YTLCatQueue, @"QPATH %s #%lu", name, _n); \
} while (0)

// Same marker, with the state that makes it falsifiable.
#define YTLQPATHV(name, fmt, ...) do { \
    static YTLQPathSlot _slot = { name, 0, 0, NULL, NO }; \
    unsigned long _n = ytlQPathBump(&_slot); \
    if (_n <= YTLQPATH_PAYLOAD_LIMIT) \
        YTLLogD(YTLCatQueue, @"QPATH %s #%lu " fmt, name, _n, ##__VA_ARGS__); \
} while (0)

#else
#define YTLQPATH(name) ((void)0)
#define YTLQPATHV(name, fmt, ...) ((void)0)
#define ytlQPathStartReporting() ((void)0)
#endif

static NSMapTable<NSString *, id> *gYTLRowRenderers;
static void ytlNativeQueueEnsurePanelVisible(void);
static id ytlFormattedString(NSString *s);
static void ytlNativeQueueInstallEngagementPanel(const char *why);   // defined below

// Thumbnails need no fetch: the URL is derivable from the videoID. mqdefault is a clean 16:9
// crop (320x180); hqdefault is 4:3 with black bars.
static NSString *ytlThumbURLForVideoID(NSString *videoID) {
    return videoID.length ? [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID] : nil;
}

// Fetch once per video, then tell anyone who cares. `done` runs on the main thread.
static void ytlQueueMetaFetch(NSString *videoID, void (^done)(void)) {
    if (!videoID.length) return;
    if (!gYTLMetaTitle) { gYTLMetaTitle = [NSMutableDictionary dictionary]; gYTLMetaChannel = [NSMutableDictionary dictionary]; }
    if (gYTLMetaTitle[videoID]) { if (done) done(); return; }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"https://www.youtube.com/oembed?url=https://youtu.be/%@&format=json", videoID]];
    if (!url) return;
    [[NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, __unused NSURLResponse *r, __unused NSError *e) {
        if (!data) return;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:NSDictionary.class]) return;
        NSString *title = json[@"title"], *channel = json[@"author_name"];
        if (![title isKindOfClass:NSString.class] || !title.length) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            gYTLMetaTitle[videoID] = title;
            if ([channel isKindOfClass:NSString.class] && channel.length) gYTLMetaChannel[videoID] = channel;
            YTLLogD(YTLCatQueue, @"meta: %@ -> %@", videoID, title);
            // Edit the row that is already on screen. Re-running the panel build is not enough on
            // its own: it reads the renderers back off the queue items, which are these same
            // objects, so without this the row keeps its videoID forever.
            id live = [gYTLRowRenderers objectForKey:videoID];
            if (live) {
                YTLQPATHV("meta.row-updated-in-place", @"vid=%@", videoID);
                id ts = ytlFormattedString(title);
                if (ts) [live setValue:ts forKey:@"title"];
                if (gYTLMetaChannel[videoID]) {
                    id bs = ytlFormattedString(gYTLMetaChannel[videoID]);
                    if (bs) [live setValue:bs forKey:@"shortBylineText"];
                }
            }
            ytlNativeQueueEnsurePanelVisible();
            ytlNativeQueueInstallEngagementPanel("metadata arrived");
            if (done) done();
        });
    }] resume];
}

@interface YTLQueueManager : NSObject
+ (instancetype)shared;
- (BOOL)enqueue:(NSString *)videoID;       // append ("play last"); NO if already present
- (BOOL)enqueueNext:(NSString *)videoID;  // jump the line ("play next"); promotes if already queued
- (BOOL)contains:(NSString *)videoID;
- (void)remove:(NSString *)videoID;
- (NSString *)dequeue;                 // next video ID (removed), or nil if empty
- (NSUInteger)count;
- (void)clear;
- (NSArray<NSString *> *)allVideoIDs;  // ordered snapshot (for the viewer)
- (void)removeThroughIndex:(NSUInteger)idx;   // drop items 0…idx inclusive
- (void)moveFrom:(NSUInteger)from to:(NSUInteger)to;   // reorder (drag in the viewer)
@end

@implementation YTLQueueManager {
    NSMutableArray<NSString *> *_ids;
}
+ (instancetype)shared {
    static YTLQueueManager *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [YTLQueueManager new]; });
    return inst;
}
- (instancetype)init { if ((self = [super init])) _ids = [NSMutableArray array]; return self; }
- (BOOL)enqueue:(NSString *)videoID {
    if (!videoID.length) return NO;
    @synchronized (self) {
        if ([_ids containsObject:videoID]) return NO;
        [_ids addObject:videoID];
    }
    return YES;
}
- (BOOL)enqueueNext:(NSString *)videoID {
    if (!videoID.length) return NO;
    @synchronized (self) {
        // Already queued? PROMOTE it instead of refusing. "Play next" on something sitting at
        // position 7 is a reorder request, not a duplicate add -- returning NO there (the way
        // -enqueue: does) would look like the row simply did nothing.
        [_ids removeObject:videoID];
        [_ids insertObject:videoID atIndex:0];
    }
    return YES;
}
- (BOOL)contains:(NSString *)videoID { @synchronized (self) { return videoID.length && [_ids containsObject:videoID]; } }
- (void)remove:(NSString *)videoID { @synchronized (self) { if (videoID) [_ids removeObject:videoID]; } }
- (NSString *)dequeue {
    @synchronized (self) {
        if (!_ids.count) return nil;
        NSString *next = _ids.firstObject;
        [_ids removeObjectAtIndex:0];
        return next;
    }
}
- (NSUInteger)count { @synchronized (self) { return _ids.count; } }
- (void)clear { @synchronized (self) { [_ids removeAllObjects]; } }
- (NSArray<NSString *> *)allVideoIDs { @synchronized (self) { return [_ids copy]; } }
- (void)removeThroughIndex:(NSUInteger)idx {
    @synchronized (self) {
        if (idx >= _ids.count) { [_ids removeAllObjects]; return; }
        [_ids removeObjectsInRange:NSMakeRange(0, idx + 1)];
    }
}
- (void)moveFrom:(NSUInteger)from to:(NSUInteger)to {
    @synchronized (self) {
        if (from >= _ids.count || to >= _ids.count || from == to) return;
        NSString *v = _ids[from];
        [_ids removeObjectAtIndex:from];
        [_ids insertObject:v atIndex:to];
    }
}
@end

// The responder-event that fires a navigation command (not in our imported headers).
@interface YTCommandResponderEvent : NSObject
+ (instancetype)eventWithCommand:(id)command entry:(id)entry sendClick:(BOOL)sendClick firstResponder:(id)firstResponder;
- (void)send;
@end

// The duration: variant of the toast (our header only has the no-duration one). Lets us
// make "Added to queue" flash by instead of lingering for the default ~4s.
@interface YTToastResponderEvent (YTLQueue)
+ (instancetype)eventWithMessage:(NSString *)message infoType:(NSInteger)infoType duration:(double)duration firstResponder:(id)firstResponder;
@end

// Queue session state. (gYTLPlayer — the live player — is declared up near the overlay hooks.)
// gYTLQueueEngaged: is the current playback session following our queue? (Only then do we
// auto-advance -- so exiting and later watching something unrelated won't get hijacked by a stale
// queue.) gYTLExpectingQueueLoad: set right before WE navigate to a queued video, so the upcoming
// load is recognized as queue-driven (vs. the user opening something else).
static BOOL gYTLQueueEngaged;
static BOOL gYTLExpectingQueueLoad;
// A video is "active" (open, full-screen or in the miniplayer) when we hold a live player whose
// content video is set. gYTLPlayer is latched in didActivateNewPlaybackWithContentVideo: below --
// the OLD latch point, loadWithPlayerTransition:playbackConfig:, was removed from this class in
// YT 21.x, so it never fired and gYTLPlayer stayed nil (which is why adds always "hijacked").
static NSString *gYTLLastActiveVID;   // de-dupes repeat activate callbacks for the same video
static BOOL ytlVideoIsActive(void) {
    YTPlayerViewController *p = gYTLPlayer;
    return p != nil && p.contentVideoID.length > 0;
}

// Persistent PiP event log (the MLPIPController hooks + %ctor lifecycle observers route here).
// Play a video by ID. This used to just open vnd.youtube://ID -- clean, but it DIED in
// the background: iOS won't let a backgrounded app open a URL, so with the screen off the
// queue just stopped. So now we fire YouTube's OWN watch-navigation command up the responder
// chain (exactly what a related-video tap sends). The watch controller catches it and
// reloads the current player IN PLACE -- no URL, no new screen -- which keeps working with
// the app backgrounded, same as its autoplay does. `responder` should be something live in
// the chain (hand it the player VC when you have one). openURL stays as a last-ditch fallback.
static void ytlPlayVideoID(NSString *videoID, id responder) {
    if (!videoID.length) { YTLLogW(YTLCatQueue, @"play: bail -- empty id"); return; }
    gYTLExpectingQueueLoad = YES; // this navigation is queue-driven; keep the session engaged
    YTICommand *cmd = [%c(YTICommand) watchNavigationEndpointWithVideoID:videoID];
    // YouTube dispatches the command by walking the responder chain with -parentResponder, so the
    // responder we hand it MUST implement that selector. A plain UIViewController does not: passing
    // the top VC blind crashed (unrecognized selector -> NSInvalidArgumentException) when it was our
    // own queue viewer / its UINavigationController, which is exactly what topViewControllerForPresenting
    // returns while that sheet is still finishing its dismiss transition. So: prefer the live player
    // (YTPlayerViewController does implement it), then a top VC only if it actually responds, else
    // fall through to the openURL path below rather than sending into a bad chain.
    if (![responder respondsToSelector:@selector(parentResponder)]) responder = gYTLPlayer;
    if (![responder respondsToSelector:@selector(parentResponder)]) {
        id top = [%c(YTUIUtils) topViewControllerForPresenting];
        responder = [top respondsToSelector:@selector(parentResponder)] ? top : nil;
    }
    YTLLogD(YTLCatQueue, @"play: vid=%@ cmd=%d responder=%@ activePlayer=%d", videoID, cmd != nil, [responder class], gYTLPlayer != nil);
    if (cmd && responder) {
        [[%c(YTCommandResponderEvent) eventWithCommand:cmd entry:nil sendClick:YES firstResponder:responder] send];
        YTLLogI(YTLCatQueue, @"play: sent watch-nav command");
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"vnd.youtube://%@", videoID]];
    YTLLogW(YTLCatQueue, @"play: no cmd/responder -> openURL %@ canOpen=%d", url, url ? [[UIApplication sharedApplication] canOpenURL:url] : 0);
    if (url && [[UIApplication sharedApplication] canOpenURL:url])
        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

// The whole reason the queue works: a video thumbnail's URL literally spells out
// its ID -- i.ytimg.com/vi/<VIDEOID>/hq720.jpg. So we don't parse protobufs or walk
// the cell tree, we just yank the path segment between /vi/ (or /vi_webp/) and the
// next slash. IDs are always 11 chars of [A-Za-z0-9_-]; anything else isn't one.
//
// DRIFT: this is the single point of failure for the whole queue feature -- no ID, no enqueue, no
// "play next", nothing. And it rests entirely on a URL format we do not control. If YouTube moves
// feed thumbnails off i.ytimg.com/vi/<ID>/ (a webp/AVIF path change, a signed-URL scheme, a CDN
// swap), every long-press stops producing an ID and the queue silently does nothing on every tap.
//
// The two ways it can fail are worth telling apart, because they need different fixes: no marker
// at all means the path shape changed; a marker whose segment is not an 11-char ID means the
// segment moved or got decorated. Warn is deliberate -- a shipped build can be asked.
// Ask the cell for its video ID instead of parsing one out of a CDN URL.
//
// AUDIT NOTE. ytlVideoIDFromThumbnailURL below scrapes the 11 chars between /vi/ and the next
// slash in a thumbnail URL. That is reading the data model through a keyhole: it works, but it
// depends on a URL shape Google can change for reasons that have nothing to do with us, which is
// exactly why it needed a drift watch. The node carries its own entry -- so ask it.
//
// Probe first, fall back always. The entry's type and whether it exposes a videoId are not
// things to assume: this reports which source answered, so one session on device says whether the
// URL scrape can be retired or has to stay as the backstop.
@protocol YTLNodeEntry <NSObject>
- (id)entry;
@end

static NSString *ytlVideoIDFromNodeEntry(id node) {
    if (![node respondsToSelector:@selector(entry)]) return nil;
    id entry = [(id<YTLNodeEntry>)node entry];
    if (!entry) return nil;
    for (NSString *key in @[@"videoId", @"videoID"]) {
        if (![entry respondsToSelector:NSSelectorFromString(key)]) continue;
        id v = ytlSafeValueForKey(entry, key, @"enableQueue", YTL_SITE);
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] == 11) {
            YTLLogD(YTLCatQueue, @"videoID from node entry (%@.%@) -- the URL scrape was not needed",
                    NSStringFromClass([entry class]), key);
            return v;
        }
    }
    YTLLogD(YTLCatQueue, @"node entry %@ has no usable videoId; falling back to the URL scrape",
            NSStringFromClass([entry class]));
    return nil;
}

static NSString *ytlVideoIDFromThumbnailURL(NSURL *url) {
    static NSUInteger window, hits, noMarker, badShape;
    NSString *s = url.absoluteString;
    if (!s.length) return nil;
    NSString *found = nil;
    BOOL sawMarker = NO;
    for (NSString *marker in @[@"/vi/", @"/vi_webp/"]) {
        NSRange m = [s rangeOfString:marker];
        if (m.location == NSNotFound) continue;
        sawMarker = YES;
        NSUInteger start = m.location + m.length;
        NSRange slash = [s rangeOfString:@"/" options:0 range:NSMakeRange(start, s.length - start)];
        if (slash.location == NSNotFound) continue;
        NSString *vid = [s substringWithRange:NSMakeRange(start, slash.location - start)];
        // YouTube video IDs are 11 chars of [A-Za-z0-9_-].
        if (vid.length == 11 &&
            [vid rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:
                @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"] invertedSet]].location == NSNotFound) {
            found = vid;
            break;
        }
    }
    window++;
    if (found) hits++;
    else if (!sawMarker) noMarker++;
    else badShape++;
    if (window >= 50) {
        if (hits == 0)
            YTLLogW(YTLCatQueue, @"thumbnail videoID: 0/%lu extracted (noMarker=%lu badShape=%lu) "
                                 @"-- the queue cannot see any IDs; last URL %@",
                    (unsigned long)window, (unsigned long)noMarker, (unsigned long)badShape, s);
        else
            YTLLogD(YTLCatQueue, @"thumbnail videoID: %lu/%lu extracted (noMarker=%lu badShape=%lu)",
                    (unsigned long)hits, (unsigned long)window,
                    (unsigned long)noMarker, (unsigned long)badShape);
        window = hits = noMarker = badShape = 0;
    }
    return found;
}

// A YT-style compact-video row for the queue: 16:9 rounded thumbnail on the left, 2-line
// title + channel name on the right. We can't reuse YouTube's real cell (its YTICompact-
// VideoRenderer only builds from a full video model, never a bare videoID -- see the RE
// notes), so we mimic the look with plain UIKit. Semantic colors so it tracks light/dark.
@interface YTLQueueCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *channelLabel;
@end
@implementation YTLQueueCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if ((self = [super initWithStyle:style reuseIdentifier:rid])) {
        self.selectionStyle = UITableViewCellSelectionStyleDefault;
        _thumb = [UIImageView new];
        _thumb.contentMode = UIViewContentModeScaleAspectFill;
        _thumb.clipsToBounds = YES;
        _thumb.layer.cornerRadius = 8;
        _thumb.backgroundColor = [UIColor secondarySystemFillColor];
        [self.contentView addSubview:_thumb];
        _titleLabel = [UILabel new];
        _titleLabel.numberOfLines = 2;
        _titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        _titleLabel.textColor = [UIColor labelColor];
        [self.contentView addSubview:_titleLabel];
        _channelLabel = [UILabel new];
        _channelLabel.font = [UIFont systemFontOfSize:13];
        _channelLabel.textColor = [UIColor secondaryLabelColor];
        [self.contentView addSubview:_channelLabel];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat pad = 16, vpad = 8, thumbW = 128, thumbH = 72, gap = 12;
    _thumb.frame = CGRectMake(pad, vpad, thumbW, thumbH);
    CGFloat tx = pad + thumbW + gap;
    CGFloat tw = self.contentView.bounds.size.width - tx - pad;
    CGSize titleSize = [_titleLabel sizeThatFits:CGSizeMake(tw, thumbH)];
    CGFloat titleH = MIN(titleSize.height, 40);
    CGFloat chH = _channelLabel.text.length ? 16 : 0;
    CGFloat blockH = titleH + (chH ? chH + 2 : 0);
    CGFloat ty = MAX(vpad, vpad + (thumbH - blockH) / 2.0);
    _titleLabel.frame = CGRectMake(tx, ty, tw, titleH);
    _channelLabel.frame = CGRectMake(tx, CGRectGetMaxY(_titleLabel.frame) + 2, tw, chH);
}
- (void)prepareForReuse {
    [super prepareForReuse];
    _thumb.image = nil; _titleLabel.text = nil; _channelLabel.text = nil;
}
@end

// Queue viewer -- our stand-in for the native "Up next" panel (which we can't populate;
// it's server-built, see the RE notes). Presented as a bottom sheet so it feels like YT's
// own panels. Tap a row to play it (dropping the ones before it), long-press-drag to
// reorder (instant + local -- no server round-trip, unlike a real playlist), swipe to
// remove, Clear to empty. Titles + channel via YT's public oEmbed; thumbnails from i.ytimg.com.
@interface YTLQueueViewController : UIViewController <UITableViewDataSource, UITableViewDelegate, UITableViewDragDelegate, UITableViewDropDelegate>
@end

@implementation YTLQueueViewController {
    UITableView *_table;
    NSMutableArray<NSString *> *_items;
    NSMutableDictionary<NSString *, NSString *> *_titles;   // videoID → title
    NSMutableDictionary<NSString *, NSString *> *_channels; // videoID → channel (oEmbed author)
    NSMutableDictionary<NSString *, UIImage *> *_thumbs;    // videoID → thumbnail
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _items = [[[YTLQueueManager shared] allVideoIDs] mutableCopy];
    _titles = [NSMutableDictionary dictionary];
    _channels = [NSMutableDictionary dictionary];
    _thumbs = [NSMutableDictionary dictionary];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    [self updateTitle];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(ytlDone)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:LOC(@"ClearQueue") style:UIBarButtonItemStylePlain target:self action:@selector(ytlClearAll)];

    _table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    _table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _table.dataSource = self;
    _table.delegate = self;
    _table.rowHeight = 88;
    _table.separatorStyle = UITableViewCellSeparatorStyleNone;   // YT list panels have no separators
    [_table registerClass:[YTLQueueCell class] forCellReuseIdentifier:@"q"];
    // Long-press-drag reorder, native style. Keeps tap-to-play and swipe-remove working
    // (unlike edit-mode), which is how YT's own list panels behave.
    _table.dragInteractionEnabled = YES;
    _table.dragDelegate = self;
    _table.dropDelegate = self;
    [self.view addSubview:_table];

    for (NSString *vid in _items) [self fetchTitleFor:vid];
}

- (void)updateTitle { self.title = [NSString stringWithFormat:@"%@ (%lu)", LOC(@"UpNext"), (unsigned long)_items.count]; }
- (void)ytlDone { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)ytlClearAll {
    [[YTLQueueManager shared] clear];
    [_items removeAllObjects];
    [_table reloadData];
    [self updateTitle];
}

- (void)fetchTitleFor:(NSString *)videoID {
    // Delegates to the shared store so the sheet and the native panel cannot disagree about the
    // same video. The local dictionaries stay as the table's read path.
    __weak typeof(self) ws = self;
    ytlQueueMetaFetch(videoID, ^{
        __strong typeof(ws) ss = ws; if (!ss) return;
        if (gYTLMetaTitle[videoID])   ss->_titles[videoID]   = gYTLMetaTitle[videoID];
        if (gYTLMetaChannel[videoID]) ss->_channels[videoID] = gYTLMetaChannel[videoID];
        [ss->_table reloadData];
    });
}

- (void)loadThumbFor:(NSString *)videoID atIndexPath:(NSIndexPath *)ip {
    __weak typeof(self) ws = self;
    // mqdefault is a clean 16:9 crop (320x180) -- hqdefault is 4:3 with black bars. aspectFill
    // into the rounded 16:9 thumb needs no manual downscale.
    NSURL *thumb = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", videoID]];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSData *d = thumb ? [NSData dataWithContentsOfURL:thumb] : nil;
        UIImage *img = d ? [UIImage imageWithData:d] : nil;
        if (!img) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) ss = ws; if (!ss) return;
            ss->_thumbs[videoID] = img;
            YTLQueueCell *c = (YTLQueueCell *)[ss->_table cellForRowAtIndexPath:ip];
            if ([c isKindOfClass:[YTLQueueCell class]]) c.thumb.image = img;
        });
    });
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)s { return _items.count; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    YTLQueueCell *cell = [tv dequeueReusableCellWithIdentifier:@"q" forIndexPath:ip];
    NSString *vid = _items[ip.row];
    cell.titleLabel.text = _titles[vid] ?: vid;
    cell.channelLabel.text = _channels[vid] ?: @"";
    UIImage *cached = _thumbs[vid];
    cell.thumb.image = cached;
    if (!cached) [self loadThumbFor:vid atIndexPath:ip];
    [cell setNeedsLayout];
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    NSString *vid = _items[ip.row];
    [[YTLQueueManager shared] removeThroughIndex:ip.row]; // playing this one skips the ones before it
    [self dismissViewControllerAnimated:YES completion:^{ ytlPlayVideoID(vid, nil); }];
}

- (void)tableView:(UITableView *)tv commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)ip {
    if (style != UITableViewCellEditingStyleDelete) return;
    [[YTLQueueManager shared] remove:_items[ip.row]];
    [_items removeObjectAtIndex:ip.row];
    [tv deleteRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationAutomatic];
    [self updateTitle];
}

// --- drag-to-reorder (local only; a real playlist would POST an edit here) ---
- (NSArray<UIDragItem *> *)tableView:(UITableView *)tv itemsForBeginningDragSession:(id<UIDragSession>)session atIndexPath:(NSIndexPath *)ip {
    // Local reorder only -- the provider payload is unused, but drag needs an item.
    UIDragItem *item = [[UIDragItem alloc] initWithItemProvider:[[NSItemProvider alloc] initWithObject:_items[ip.row]]];
    item.localObject = _items[ip.row];
    return @[item];
}

- (BOOL)tableView:(UITableView *)tv canHandleDropSession:(id<UIDropSession>)session { return YES; }

- (UITableViewDropProposal *)tableView:(UITableView *)tv dropSessionDidUpdate:(id<UIDropSession>)session withDestinationIndexPath:(NSIndexPath *)dst {
    return [[UITableViewDropProposal alloc] initWithDropOperation:UIDropOperationMove intent:UITableViewDropIntentInsertAtDestinationIndexPath];
}

- (void)tableView:(UITableView *)tv performDropWithCoordinator:(id<UITableViewDropCoordinator>)coordinator {
    NSIndexPath *dst = coordinator.destinationIndexPath ?: [NSIndexPath indexPathForRow:(_items.count ? _items.count - 1 : 0) inSection:0];
    for (id<UITableViewDropItem> dropItem in coordinator.items) {
        NSIndexPath *src = dropItem.sourceIndexPath;
        if (!src || src.row >= _items.count) continue;
        NSString *vid = _items[src.row];
        [_items removeObjectAtIndex:src.row];
        [_items insertObject:vid atIndex:dst.row];
        [[YTLQueueManager shared] moveFrom:src.row to:dst.row];
        [tv performBatchUpdates:^{
            [tv deleteRowsAtIndexPaths:@[src] withRowAnimation:UITableViewRowAnimationAutomatic];
            [tv insertRowsAtIndexPaths:@[dst] withRowAnimation:UITableViewRowAnimationAutomatic];
        } completion:nil];
        [coordinator dropItem:dropItem.dragItem toRowAtIndexPath:dst];
    }
}
@end

// Pop the queue viewer as a bottom sheet. Shared by the long-press "View queue" action and
// the player-overlay queue button.
// ===========================================================================
// NATIVE QUEUE SPIKE  (setting: nativeQueue, default OFF)
// ===========================================================================
// We reimplemented the queue because "Add to queue" is Premium-gated -- but the gate is on the
// MENU COMMAND, not on the queue. The server hands a non-Premium account an upsell command where
// the real queue-add command would be, so no handler ever fires. The machinery behind it is
// ordinary playback infrastructure that every playlist and mix already uses for free:
//
//   YTWatchController.playlistPanelController      YTPlaylistPanelController
//     .queueController                             YTQueueController
//       ._queueItemsController                     YTQueueItemsController
//           -appendQueueItem:  -insertQueueItem:atIndex:  -count
//     -playlistPanelCollectionViewControllerWithParentResponder:   <- the real "Up next" panel
//
// Checked for entitlement references across YTQueueController / YTQueueItemsController /
// YTQueueItem / YTWatchNextQueueAddController / YTDefaultQueueConfig: none. The only Premium
// strings anywhere near this are two cold-config booleans on the panel controller
// (_enablePremiumQueueAutoplay, _enablePremiumQueueRecs) and both are about autoplay and
// recommendations WITHIN a queue, not whether one may exist.
//
// A class dump shows structure, not logic, so none of that proves an append succeeds. Hence a
// spike rather than a rewrite: when the flag is on we append to the native queue IN ADDITION to
// our own, and log every step. Our queue keeps working either way, so a failed experiment costs
// nothing, and the log says exactly which link in the chain broke.
//
// If it does work: our YTLQueueManager, YTLQueueViewController and the prev/next paddle hijack
// all go away, and the native panel (with its drag-reorder) comes back for free. The injected
// menu rows stay -- that is the part that really is Premium-gated.
@protocol YTLNativeQueueChain <NSObject>
- (id)playlistPanelController;
- (id)queueController;
- (BOOL)appendQueueItem:(id)item;
- (BOOL)insertQueueItem:(id)item atIndex:(NSUInteger)index;
- (NSUInteger)count;
- (BOOL)shouldShowPlaylist;
- (void)refreshPlaylistCollectionViewController;
// Panel state, read only to find out WHICH input makes shouldShowPlaylist say no.
- (id)playlistPanelRenderer;
- (void)setPlaylistPanelRenderer:(id)renderer;
// YTQueueController's OWN insert. It owns the observers, so going through it notifies them.
- (void)insertQueueItems:(NSArray *)items atIndex:(unsigned long long)index;
// The observer fan-out. -[YTQueueController replacePlaylistFromPlaylistPanel:] ends by calling
// [[_observerManager dispatcher] queueController:self didReplacePlaylistWithPlaylistPanel:panel],
// and YTPlaylistPanelController is one of those observers -- that callback is how the panel
// controller learns a playlist exists at all.
- (id)dispatcher;
- (void)queueController:(id)qc didReplacePlaylistWithPlaylistPanel:(id)panel;
// The panel's REAL data source. -[YTPlaylistPanelController playlistPanelRenderer] ignores its own
// _playlistPanelRenderer ivar and reads this instead; replacePlaylistFromPlaylistPanel: is the one
// and only writer of it in the whole binary. See re/QUEUE_PANEL_RE.md.
- (id)playlistPanel;
- (void)replacePlaylistFromPlaylistPanel:(id)panel;
// Gate 4/5 observation points. fullPlaylistPanelRenderer is what actually builds the panel's
// contents from the queue; ATN is where a nil panel silently diverts playback to autoplay.
- (id)fullPlaylistPanelRenderer;
- (id)contentsArray;
- (NSUInteger)nextNavigableVideoIndexWithAutoplay:(BOOL)autoplay;
// The paddle's index math, straight out of the decompile (re/QUEUE_PANEL_RE.md):
//   nextNavigableVideoIndexWithAutoplay: -> nextVideoIndexAfterIndex:(nowPlayingIndex +
//   offsetForHeaderItem) withAutoplay: -> that + 1 when loop is off.
// So "play next" has exactly one correct destination and these are how we compute it.
// setNowPlayingIndex: is bounds-checked inside YouTube (it no-ops when index >= count) and only
// does bookkeeping -- it notifies observers and updates the lock screen, it does NOT start
// playback. That is why it is safe to call to tell YouTube where the seed went.
- (NSUInteger)nowPlayingIndex;
- (void)setNowPlayingIndex:(NSUInteger)index;
- (NSUInteger)offsetForHeaderItem;
// YTWatchViewController's own "reveal the Up-next bar" call. Its whole body is
//   if (![_playlistPanelController shouldShowPlaylist]) return; [self showPlaylistMiniBar];
// (0x10150f664), and updateWithWatchNextResponse: reveals the bar with exactly that pair after
// refreshing the panel -- so calling it after an insert is YouTube's own idiom, not a poke.
- (void)showPlaylistMiniBarIfNeeded;
// Re-registration. The container takes a SNAPSHOT: -[YTEngagementPanelContainerViewController
// replaceContentsWithEngagementPanelRenderers:trackingParams:] (0x100576…) reads
// playlistEngagementPanelSupportedRenderers off the responder chain ONCE, registers the list,
// then calls removeEngagementPanelsNotPresentInRenderers:. Installing our panel after that has
// happened changes an ivar nobody reads again. This is the method that makes it re-read
// (0x10150cac8), and it touches only engagement panels -- no clearQueue on this path.
- (void)refreshEngagementPanelRenderersWithWatchNextResponse:(id)response;
// The engagement panel the FAB asks for by name. See re/QUEUE_PANEL_RE.md:
// +playlistEngagementPanelSupportedRenderersWithWatchNextResponse: (0x1016cda18) returns nil
// unless the response carries singleColumnPlaylistPanelRenderer, and
// YTEngagementPanelContainerViewController reads the result back through
// -playlistEngagementPanelSupportedRenderers (YTWatchController forwards it from its own panel
// controller). Those two facts are the whole feature.
- (id)playlistEngagementPanelSupportedRenderers;
- (id)singleColumnPlaylistPanelRenderer;
// NOT a protobuf field, despite reading like one. Both are hand-written read-only convenience
// getters over a nested path (YTIWatchNextResponse.m, 0x10438ea88 / 0x10438f67c):
//     singleColumnPlaylistPanelRenderer  = contents.singleColumnWatchNextResults.playlist.playlist
//     hasSingleColumnPlaylistPanelRenderer = …playlist.rendererOneOfCase == 0x3049158
// There is no field by that name, so there is no setter and nothing for KVC to find either.
// To write it, walk the real path and set the oneof member at the end.
- (BOOL)hasSingleColumnPlaylistPanelRenderer;
- (id)contents;
- (id)singleColumnWatchNextResults;
- (id)playlist;                     // on two different classes in the chain; same selector
- (void)setPlaylist:(id)playlist;   // the oneof member; setting it sets rendererOneOfCase
- (void)updateWithWatchNextResponse:(id)response;
- (id)queueItemsController;
// YTQueueControllerObserver -- the callbacks YouTube itself sends when a queue changes.
- (void)queueController:(id)qc didInsertVideoCount:(NSUInteger)count atIndex:(NSUInteger)index;
- (id)objectAtIndexedSubscript:(NSUInteger)idx;
- (id)videoRenderer;
- (NSString *)videoId;      // YTIPlaylistPanelVideoRenderer's own spelling (lower d)
// YES while the FEED's inline auto-preview is what is playing, rather than a watch page.
- (BOOL)isInlinePlaybackActive;
- (id)watchNextResponse;
- (id)playlistEngagementPanelSupportedRenderers;
- (id)playlistPanelUpdateDelegate;
- (void)updatePlaylistPanelContents:(NSArray *)contentsArray;  // the ARRAY, not the renderer
- (NSUInteger)videoIndex;
- (BOOL)isEndOfPlaylist;
- (BOOL)isPlaylistEngagementPanelVisible;   // BOOL property: the GETTER carries the is- prefix
@end

// Minimal declarations for the two private classes we construct. Not in PoomSmart's headers, so
// without these the selectors are unknown to the compiler and -Werror stops the build.
@interface YTQueueItem : NSObject
+ (id)queueItemWithPlaylistPanelVideoRenderer:(id)renderer;
@end

@interface YTIPlaylistPanelVideoRenderer : NSObject
- (void)setVideoId:(NSString *)videoId;
- (void)setNavigationEndpoint:(id)endpoint;
@end

@interface YTIWatchNextResponse : NSObject
@end

@interface YTIEngagementPanelSupportedRenderers : NSObject
@end

@interface YTPlaylistPanelController : NSObject
+ (id)playlistEngagementPanelSupportedRenderersWithWatchNextResponse:(id)response;
@end

@interface YTIPlaylistPanelRenderer : NSObject
- (void)setTitle:(NSString *)title;
- (void)setContentsArray:(NSMutableArray *)contents;
@end

@interface YTIPlaylistPanelRenderer_PlaylistPanelVideoSupportedRenderers : NSObject
- (void)setPlaylistPanelVideoRenderer:(id)renderer;
@end

// The panel controller, latched when YouTube hands one to the watch controller. The first
// attempt walked gYTLPlayer._UIDelegate to find it and the on-device log said, flatly,
// "player has no _UIDelegate" -- because queuing happens from a FEED long-press, where there is
// no watch page and so no watch controller to walk. Latching is both cheaper and honest about
// lifetime: when this is nil there genuinely is no queue to append to yet.
static __weak id gYTLPanelController;

// Videos queued while no panel existed. Flushed when one appears -- queuing from the feed with
// nothing playing is the NORMAL case, not an error, and dropping those would make the whole
// experiment look broken for the most common path.
// Held videos, each WITH the verb the user picked. It used to be a bare array of ids and the
// flush passed NO for all of them, so queueing from the feed with nothing playing silently
// turned "Play next in queue" into "Play last in queue" -- the user's choice was taken, then
// thrown away a few seconds later with no line saying so. Caught by the WDA sweep: the journey
// tapped "Play next" and the ACCEPTED line read `append`.
// Entries are @{ @"id": NSString, @"next": NSNumber(BOOL) }, order-preserving.
static NSMutableArray<NSDictionary<NSString *, id> *> *gYTLNativeQueuePending;
static BOOL ytlPendingContains(NSString *videoID) {
    for (NSDictionary *e in gYTLNativeQueuePending)
        if ([e[@"id"] isEqualToString:videoID]) return YES;
    return NO;
}

// The items controller itself, latched at its own construction.
//
// Everything below used to walk YTWatchController -> panel -> queueController ->
// _queueItemsController to find this object. That was the long way round, and every link was a
// chance to be nil. -appendQueueItem: is just an instance method: there is no permission to
// obtain, only an instance. So hold the instance.
static __weak id gYTLQueueItemsController;
static __weak id gYTLQueueController;   // owns the observer list and the public insert
static __weak id gYTLWatchNextVC;   // the presenter (YTWatchNextResponseViewController)
static __weak id gYTLWatchVC;       // YTWatchViewController -- owns the playlist mini bar

// Walk to the live YTQueueItemsController, naming the first link that breaks. Typed through a
// protocol rather than -performSelector: so ARC does not warn about unknown return ownership.
static id<YTLNativeQueueChain> ytlNativeQueueItems(NSString **why, id *panelOut) {
    // Direct hit: skip the chain entirely when we already hold the object.
    id direct = gYTLQueueItemsController;
    if (direct && [direct respondsToSelector:@selector(appendQueueItem:)]) {
        if (panelOut) *panelOut = gYTLPanelController;      // may be nil; only used for the panel refresh
        *why = nil;
        return (id<YTLNativeQueueChain>)direct;
    }
    id panel = gYTLPanelController;
    if (!panel) {
        // Fall back to the old route: a panel can exist before our hook ever saw it set (we
        // attach mid-session, YouTube does not re-set it for us).
        YTPlayerViewController *pvc = gYTLPlayer;
        id wc = pvc ? ytlSafeValueForKey(pvc, @"_UIDelegate", @"nativeQueue", YTL_SITE) : nil;
        if (wc && [wc respondsToSelector:@selector(playlistPanelController)])
            panel = [(id<YTLNativeQueueChain>)wc playlistPanelController];
    }
    if (!panel) { *why = @"no playlist panel yet (nothing is playing)"; return nil; }
    if (panelOut) *panelOut = panel;
    if (![panel respondsToSelector:@selector(queueController)]) {
        *why = [NSString stringWithFormat:@"%@ has no -queueController", NSStringFromClass([panel class])];
        return nil;
    }
    id qc = [(id<YTLNativeQueueChain>)panel queueController];
    if (!qc) { *why = @"queueController is nil"; return nil; }
    id items = ytlSafeValueForKey(qc, @"_queueItemsController", @"nativeQueue", YTL_SITE);
    if (!items) { *why = @"queueController has no _queueItemsController ivar"; return nil; }
    if (![items respondsToSelector:@selector(appendQueueItem:)]) {
        *why = [NSString stringWithFormat:@"%@ has no -appendQueueItem:", NSStringFromClass([items class])];
        return nil;
    }
    *why = nil;
    return (id<YTLNativeQueueChain>)items;
}

// ---- QUEUE STATE DUMP ------------------------------------------------------------------------
// Four separate objects have to agree for the panel to be right: our own list, YouTube's item
// storage, the index bookkeeping, and the renderer actually on screen. EVERY bug this feature has
// produced was two of them disagreeing -- a list that was populated while the panel showed a
// stale one, a highlight index pointing into a set that no longer matched. Reading one tier at a
// time and inferring the rest is how those were missed for days.
//
// So: one line holding all four, emitted at each mutation point, in a FIXED schema -- every key
// always present, placeholders when a tier is unreachable. The fixed schema is what lets the
// delta be computed positionally instead of by eyeballing two lines next to each other, and the
// delta is the thing that actually reads "at a glance".
//
// Debug level and compiled out of release entirely: this walks every row of every tier and that
// is far too much work to leave in a shipped build.
#if YTL_LOG_FLOOR >= YTL_LVL_DEBUG

// Never put a space inside a value -- the delta tokenises on spaces.
static NSString *ytlQJoin(NSArray<NSString *> *ids) {
    if (!ids) return @"?";
    NSUInteger cap = MIN(ids.count, (NSUInteger)12);
    NSString *head = [[ids subarrayWithRange:NSMakeRange(0, cap)] componentsJoinedByString:@","];
    return ids.count > cap ? [NSString stringWithFormat:@"%lu[%@,+%lu]", (unsigned long)ids.count,
                              head, (unsigned long)(ids.count - cap)]
                           : [NSString stringWithFormat:@"%lu[%@]", (unsigned long)ids.count, head];
}

// Pull the ordered ids out of a queue-items controller or a renderer contents array.
static NSArray<NSString *> *ytlQIDsOfItems(id<YTLNativeQueueChain> items) {
    if (![items respondsToSelector:@selector(count)]) return nil;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSUInteger n = [items count];
    for (NSUInteger i = 0; i < n; i++) {
        id it = [items respondsToSelector:@selector(objectAtIndexedSubscript:)]
              ? [items objectAtIndexedSubscript:i] : nil;
        id vr = [it respondsToSelector:@selector(videoRenderer)]
              ? [(id<YTLNativeQueueChain>)it videoRenderer] : nil;
        NSString *vid = [vr respondsToSelector:@selector(videoId)]
                      ? [(id<YTLNativeQueueChain>)vr videoId] : nil;
        [out addObject:vid.length ? vid : @"?"];
    }
    return out;
}

static NSString *ytlQueueSnapshot(void) {
    NSString *ours = ytlQJoin([[YTLQueueManager shared] allVideoIDs]);

    NSString *why = nil; id panelOut = nil;
    id<YTLNativeQueueChain> items = ytlNativeQueueItems(&why, &panelOut);
    NSString *itemsDesc = items ? ytlQJoin(ytlQIDsOfItems(items))
                                : [NSString stringWithFormat:@"none(%@)",
                                   [(why ?: @"?") stringByReplacingOccurrencesOfString:@" "
                                                                            withString:@"_"]];

    id<YTLNativeQueueChain> qc = gYTLQueueController;
    NSString *np  = (qc && [qc respondsToSelector:@selector(nowPlayingIndex)])
                  ? [NSString stringWithFormat:@"%lu", (unsigned long)[qc nowPlayingIndex]] : @"?";
    NSString *hdr = (qc && [qc respondsToSelector:@selector(offsetForHeaderItem)])
                  ? [NSString stringWithFormat:@"%lu", (unsigned long)[qc offsetForHeaderItem]] : @"?";

    id p = panelOut ?: gYTLPanelController;
    id rend = [p respondsToSelector:@selector(playlistPanelRenderer)]
            ? [(id<YTLNativeQueueChain>)p playlistPanelRenderer] : nil;
    NSArray *carr = [rend respondsToSelector:@selector(contentsArray)]
                  ? [(id<YTLNativeQueueChain>)rend contentsArray] : nil;
    NSMutableArray<NSString *> *prows = carr ? [NSMutableArray array] : nil;
    for (id wrap in carr) {
        // Read it the way it is written -- by key. The wrapper is a GPBMessage whose accessors
        // are @dynamic, so the selector is not declarable and -respondsToSelector: would lie;
        // KVC is what the install path already uses to set this exact field. Guarded because an
        // unknown key throws rather than returning nil.
        id vr = nil;
        @try { vr = [wrap valueForKey:@"playlistPanelVideoRenderer"]; } @catch (NSException *e) { }
        NSString *vid = [vr respondsToSelector:@selector(videoId)]
                      ? [(id<YTLNativeQueueChain>)vr videoId] : nil;
        [prows addObject:vid.length ? vid : @"?"];
    }
    NSString *show = [p respondsToSelector:@selector(shouldShowPlaylist)]
                   ? [NSString stringWithFormat:@"%d", [(id<YTLNativeQueueChain>)p shouldShowPlaylist]]
                   : @"?";

    NSString *live = (gYTLPlayer && [gYTLPlayer respondsToSelector:@selector(contentVideoID)])
                   ? [gYTLPlayer contentVideoID] : nil;
    if (!live.length) live = gYTLLastActiveVID;

    return [NSString stringWithFormat:
            @"ours=%@ items=%@ np=%@ hdr=%@ panel=%@ show=%@ live=%@ held=%lu",
            ours, itemsDesc, np, hdr, prows ? ytlQJoin(prows) : @"none", show,
            live.length ? live : @"none", (unsigned long)gYTLNativeQueuePending.count];
}

static void ytlQueueDumpState(const char *why) {
    static NSArray<NSString *> *prev;
    NSArray<NSString *> *cur = [ytlQueueSnapshot() componentsSeparatedByString:@" "];
    YTLLogD(YTLCatQueue, @"QSTATE (%s) %@", why, [cur componentsJoinedByString:@" "]);
    if (prev.count == cur.count) {
        NSMutableString *d = [NSMutableString string];
        for (NSUInteger i = 0; i < cur.count; i++)
            if (![prev[i] isEqualToString:cur[i]])
                [d appendFormat:@"%@ -> %@   ", prev[i], cur[i]];
        if (d.length) YTLLogD(YTLCatQueue, @"QDELTA (%s) %@", why, d);
    }
    prev = cur;
}

#else
#define ytlQueueDumpState(why) ((void)0)
#endif


// Build the protobuf a YTQueueItem is made of. videoId and navigationEndpoint are the two fields
// that decide playback; title/byline only decide what the panel row reads. The readonly videoId
// and navigationEndpoint in a class dump are the YTClientBindingData PROTOCOL's declarations --
// the class's own are readwrite, which is what makes this constructible at all.
// A YTIFormattedString carrying one plain string. Every text field on the row renderer is one of
// these -- a bare NSString will not do, and assigning one draws nothing rather than failing.
static id ytlFormattedString(NSString *s) {
    Class cls = %c(YTIFormattedString);
    if (!cls || !s.length) return nil;
    id f = [[cls alloc] init];
    if (![f respondsToSelector:@selector(setSimpleText:)]) return nil;
    [f setValue:s forKey:@"simpleText"];
    return f;
}

static id ytlThumbnailDetails(NSString *videoID) {
    Class dCls = %c(YTIThumbnailDetails), tCls = %c(YTIThumbnailDetails_Thumbnail);
    NSString *u = ytlThumbURLForVideoID(videoID);
    if (!dCls || !tCls || !u) return nil;
    id thumb = [[tCls alloc] init];
    // The field is `URL`, not `url` -- GPB keeps the upper-case spelling here, and the lower-case
    // guess silently sets nothing.
    [thumb setValue:u forKey:@"URL"];
    [thumb setValue:@320 forKey:@"width"];
    [thumb setValue:@180 forKey:@"height"];
    id details = [[dCls alloc] init];
    id arr = [details valueForKey:@"thumbnailsArray"];
    if ([arr respondsToSelector:@selector(addObject:)]) [(NSMutableArray *)arr addObject:thumb];
    return details;
}

// Build a row the panel can actually DRAW.
//
// The first version set only videoId and navigationEndpoint. That is enough for the queue to
// hold the video and for the panel to show the right NUMBER of rows -- which is exactly what the
// device showed: two rows, correct count, correct now-playing dot, and both of them blank grey
// placeholders with no title, channel or duration. A row renderer with no text fields renders as
// an empty row rather than refusing to render, so nothing anywhere reports a problem.
//
// Title falls back to the videoID rather than staying nil: a row reading "fx2dqfTjTRQ" is ugly
// but it is visibly OUR row, and it tells the next person the wiring works and only the metadata
// is late. A blank row cannot distinguish those two.
static id ytlBuildPanelVideoRenderer(NSString *videoID) {
    Class cls = %c(YTIPlaylistPanelVideoRenderer);
    if (!cls) return nil;
    id r = [[cls alloc] init];
    if ([r respondsToSelector:@selector(setVideoId:)]) [r setValue:videoID forKey:@"videoId"];
    YTICommand *endpoint = [%c(YTICommand) watchNavigationEndpointWithVideoID:videoID];
    if (endpoint && [r respondsToSelector:@selector(setNavigationEndpoint:)])
        [r setValue:endpoint forKey:@"navigationEndpoint"];

    id title = ytlFormattedString(gYTLMetaTitle[videoID] ?: videoID);
    if (title && [r respondsToSelector:@selector(setTitle:)]) [r setValue:title forKey:@"title"];
    NSString *chan = gYTLMetaChannel[videoID];
    if (chan.length) {
        id by = ytlFormattedString(chan);
        if (by && [r respondsToSelector:@selector(setShortBylineText:)]) [r setValue:by forKey:@"shortBylineText"];
        id by2 = ytlFormattedString(chan);
        if (by2 && [r respondsToSelector:@selector(setLongBylineText:)]) [r setValue:by2 forKey:@"longBylineText"];
    }
    id thumb = ytlThumbnailDetails(videoID);
    if (thumb && [r respondsToSelector:@selector(setThumbnail:)]) [r setValue:thumb forKey:@"thumbnail"];

    // ASK WHETHER THE WRITES LANDED. Do not assume them.
    //
    // Every blank-row dead end in this feature has had the same shape: a setter that quietly did
    // nothing, and a renderer that drew an empty row rather than complaining. We have already
    // spent two device round-trips on one of those. The has… companions are free and turn the
    // next run into an answer whoever runs it: if title/thumbnail report NO here, the problem is
    // the WRITE, and nothing downstream is worth looking at.
    BOOL okTitle = ![r respondsToSelector:@selector(hasTitle)] || [[r valueForKey:@"hasTitle"] boolValue];
    BOOL okThumb = ![r respondsToSelector:@selector(hasThumbnail)] || [[r valueForKey:@"hasThumbnail"] boolValue];
    if (!okTitle || !okThumb)
        YTLLogW(YTLCatQueue, @"row: %@ built but fields did not take (title=%d thumb=%d) -- the "
                             @"row will draw blank; the setter is the problem, not the panel",
                videoID, okTitle, okThumb);
    else
        YTLLogD(YTLCatQueue, @"row: %@ title='%@' byline='%@' thumb=yes", videoID,
                gYTLMetaTitle[videoID] ?: videoID, gYTLMetaChannel[videoID] ?: @"-");

    if (!gYTLRowRenderers)
        gYTLRowRenderers = [NSMapTable strongToWeakObjectsMapTable];   // weak: the queue owns them
    [gYTLRowRenderers setObject:r forKey:videoID];

    // Kick the fetch if we are showing the placeholder. It re-installs the panel when it lands.
    if (!gYTLMetaTitle[videoID]) ytlQueueMetaFetch(videoID, nil);
    return r;
}

// Make the native panel willing to draw what we put in the queue.
//
// Split out of the append path because of an ordering only the log could teach me: the items
// controller is constructed BEFORE the playlist panel controller. Our append therefore runs while
// gYTLPanelController is still nil, every panel branch was skipped on its `panel` guard, and the
// run produced none of the lines that were supposed to answer the question.
//
// So it runs from BOTH orderings -- after an append (panel already up) and on panel latch (panel
// arrives late, which is the common one) -- and is safe to call repeatedly.
static void ytlNativeQueueEnsurePanelVisible(void) {
    id panel = gYTLPanelController;
    id<YTLNativeQueueChain> items = gYTLQueueItemsController;
    if (!panel || !items || ![items respondsToSelector:@selector(count)]) return;
    NSUInteger after = [items count];
    if (after == 0) return;
    BOOL shows = [panel respondsToSelector:@selector(shouldShowPlaylist)]
               ? [(id<YTLNativeQueueChain>)panel shouldShowPlaylist] : NO;
    // Deliberately NOT `if (shows) return;` any more. That early-out is why the push below had
    // never actually run: on the one build where the gate was forced, `shows` was already YES
    // here and we left before building anything to push. I then called the panel a dead end on
    // the strength of an experiment that never executed. Build the contents and push them every
    // time the queue has something; the work is idempotent and cheap.

    // THE PANEL HAS NO RENDERER TO DRAW.
    //
    // -shouldShowPlaylist is almost certainly gated on playlistPanelRenderer, which normally
    // arrives inside the server's watchNext response. A singleton video has no playlist, so
    // the server sends no panel, so the property is nil -- and no amount of queue appending
    // changes that, because the queue and the thing that DRAWS the queue are different
    // objects fed from different places.
    //
    // The renderer is a GPBMessage with readwrite fields, so build one: a title plus a
    // contentsArray of wrappers, each holding the same YTIPlaylistPanelVideoRenderer the
    // queue items already carry. Read those back off the live queue rather than keeping a
    // parallel copy -- one source of truth, and it stays right if YouTube mutates the queue.
    // REBUILD EVERY TIME, not only when there is no renderer yet.
    //
    // This used to bail on `if (!existing)`, so the very first build froze the list forever. Three
    // symptoms from one guard, all reported from the device at once: rows that kept their videoID
    // after the title arrived, a highlighted row that was neither playing nor ever queued (it was
    // a leftover from an earlier watch), and tapping a row playing the video without the list
    // changing. None of those are three bugs; they are one stale object.
    //
    // Rebuilding is cheap -- a handful of wrappers around renderers the queue already owns -- and
    // idempotent, so the right rule is simply "whenever the queue has something, say what it is".
    if (panel && [panel respondsToSelector:@selector(setPlaylistPanelRenderer:)]) {
        id<YTLNativeQueueChain> p = (id<YTLNativeQueueChain>)panel;
        id pr = [[%c(YTIPlaylistPanelRenderer) alloc] init];
        NSMutableArray *contents = [NSMutableArray array];
        // The ids in row order. Needed to ASSERT the panel rather than assume it: "it displayed"
        // and "it displayed the right thing" are different claims and only one of them was ever
        // being checked -- the device report was a panel that showed up with a highlight on a
        // video that was neither playing nor ever queued.
        NSMutableArray<NSString *> *ids = [NSMutableArray array];
        NSUInteger playingAt = NSUIntegerMax;
        // The player's own answer, with the cached global only as a fallback for when no player
        // is up yet (queueing from a cold feed).
        NSString *live = (gYTLPlayer && [gYTLPlayer respondsToSelector:@selector(contentVideoID)])
                       ? [gYTLPlayer contentVideoID] : nil;
        if (!live.length) live = gYTLLastActiveVID;
        for (NSUInteger i = 0; i < after; i++) {
            id qItem = [items respondsToSelector:@selector(objectAtIndexedSubscript:)]
                     ? [items objectAtIndexedSubscript:i] : nil;
            id vr = [qItem respondsToSelector:@selector(videoRenderer)]
                  ? [(id<YTLNativeQueueChain>)qItem videoRenderer] : nil;
            if (!vr) continue;
            // Note which row is the one actually on screen, so the highlight can be told the
            // truth below instead of keeping whatever index it had from a previous watch.
            //
            // ASK THE PLAYER, do not trust gYTLLastActiveVID. That global is updated by
            // -didActivateNewPlaybackWithContentVideo:, and NOTHING orders that callback against
            // the watch-setup rebuild that runs this loop. When the rebuild won the race it read
            // the PREVIOUS video, pointed nowPlayingIndex at its slot, and the paddle then played
            // that slot + 1 -- the video you had just finished. Reported from the device as
            // "pressing next repeated a video", and it was this, not YouTube.
            NSString *rid = [vr respondsToSelector:@selector(videoId)]
                          ? [(id<YTLNativeQueueChain>)vr videoId] : nil;
            if (live.length && rid.length && [rid isEqualToString:live])
                playingAt = contents.count;
            [ids addObject:rid.length ? rid : @"?"];
            id wrap = [[%c(YTIPlaylistPanelRenderer_PlaylistPanelVideoSupportedRenderers) alloc] init];
            [wrap setValue:vr forKey:@"playlistPanelVideoRenderer"];
            [contents addObject:wrap];
        }
        if (contents.count) {
            YTLQPATHV("panel.renderer-rebuilt", @"rows=%lu", (unsigned long)contents.count);
            [pr setValue:LOC(@"ViewQueue") forKey:@"title"];
            [pr setValue:contents forKey:@"contentsArray"];
            [p setPlaylistPanelRenderer:pr];
            BOOL nowShows = [p shouldShowPlaylist];
            // Point the highlight at whatever is really playing. setNowPlayingIndex: is
            // bounds-checked and bookkeeping-only (0x1016e08e8), so a wrong guess is a no-op
            // rather than a jump in playback.
            id<YTLNativeQueueChain> qc = gYTLQueueController;
            if (playingAt != NSUIntegerMax && qc
                && [qc respondsToSelector:@selector(setNowPlayingIndex:)]) {
                YTLQPATHV("panel.nowplaying-index-set", @"idx=%lu", (unsigned long)playingAt);
                [qc setNowPlayingIndex:playingAt];
            } else YTLQPATHV("panel.nowplaying-unmatched", @"rows=%lu qc=%d",
                             (unsigned long)contents.count, qc != nil);

            // Something IS playing and it is not in the panel. Warn, not Debug: by section 9 this
            // is drift -- the rows we built disagree with what the player says it is playing, and
            // the highlight is then guaranteed to point somewhere wrong. Release-visible on
            // purpose, because this is the shape the user reported from the device.
            if (live.length && playingAt == NSUIntegerMax)
                YTLLogW(YTLCatQueue, @"native-queue: %@ is playing but is not one of the %lu panel "
                                     @"row(s) [%@] -- the highlight cannot be right",
                        live, (unsigned long)ids.count, [ids componentsJoinedByString:@","]);

            // Read the highlight BACK rather than trusting the write. Note the index may carry
            // YouTube's header offset, so a small constant disagreement is the offset, not a bug;
            // a row id that was never queued is a bug.
            NSUInteger back = (qc && [qc respondsToSelector:@selector(nowPlayingIndex)])
                            ? [qc nowPlayingIndex] : NSUIntegerMax;
            // Compare the readback against what we WROTE, not against a row id: the index may
            // carry YouTube's header offset, so "readback != the row I expected" would cry wolf
            // on every single rebuild, while "I wrote N and it reads back M" is specific. If this
            // turns out to fire constantly with a fixed delta, that delta IS the header offset
            // and belongs in the write, not in a Warn.
            if (playingAt != NSUIntegerMax && back != NSUIntegerMax && back != playingAt)
                YTLLogW(YTLCatQueue, @"native-queue: wrote nowPlayingIndex %lu, reads back %lu "
                                     @"(delta %ld) -- header offset, or the write did not land",
                        (unsigned long)playingAt, (unsigned long)back,
                        (long)back - (long)playingAt);
            YTLQPATHV("panel.verify", @"rows=%lu live=%@ at=%@ readback=%@ rowAtReadback=%@",
                      (unsigned long)ids.count, live.length ? live : @"none",
                      playingAt == NSUIntegerMax ? @"none" : @(playingAt),
                      back == NSUIntegerMax ? @"none" : @(back),
                      back < ids.count ? ids[back] : @"out-of-range");
            YTLLogD(YTLCatQueue, @"native-queue: panel renderer rebuilt, %lu row(s), playing at %@"
                                 @" -> shouldShowPlaylist %d -> %d",
                    (unsigned long)contents.count,
                    playingAt == NSUIntegerMax ? @"unknown" : @(playingAt), shows, nowShows);
            shows = nowShows;
        } else {
            YTLQPATH("panel.no-renderers");
            YTLLogW(YTLCatQueue, @"native-queue: no video renderers readable off the queue");
        }
        // Register from here too, not only after an insert. Playing a queued video from our own
        // sheet starts a FRESH watch: the queue survives, the panel is rebuilt above, but no
        // insert happens -- so the install that used to live only on the insert path never ran
        // and the FAB had nothing to open. That is the reported "selected the first video from
        // view queue -> hit the fab -> fab disappeared".
        ytlNativeQueueInstallEngagementPanel("panel refreshed");
    }

    // (The delegate probe that used to sit here is gone: the question it asked is answered.
    // The panel controller DOES get a YTWatchNextResponseViewController as its update delegate,
    // just later than our append -- two earlier readings of "NIL" were both taken too early.
    // The missing piece was never the delegate; it is the collection view controller behind it.)

    // Whatever the state ended up, say which input is still wrong.
    if (!shows && panel) {
        id<YTLNativeQueueChain> p = (id<YTLNativeQueueChain>)panel;
        id renderer = [p respondsToSelector:@selector(playlistPanelRenderer)] ? [p playlistPanelRenderer] : nil;
        id wnext    = [p respondsToSelector:@selector(watchNextResponse)]     ? [p watchNextResponse]     : nil;
        YTLLogW(YTLCatQueue, @"native-queue: panel hidden -- renderer=%@ watchNext=%@ "
                             @"videoIndex=%@ endOfPlaylist=%@ engagementVisible=%@ queueCount=%lu",
                renderer ? NSStringFromClass([renderer class]) : @"nil",
                wnext ? NSStringFromClass([wnext class]) : @"nil",
                [p respondsToSelector:@selector(videoIndex)] ? @([p videoIndex]) : @"n/a",
                [p respondsToSelector:@selector(isEndOfPlaylist)] ? @([p isEndOfPlaylist]) : @"n/a",
                [p respondsToSelector:@selector(isPlaylistEngagementPanelVisible)] ? @([p isPlaylistEngagementPanelVisible]) : @"n/a",
                (unsigned long)after);
    }
    // NOW PUSH IT. Setting playlistPanelRenderer only updates the controller's own state; the
    // thing that draws lives behind YTPlaylistPanelUpdateDelegate
    // (-updatePlaylistPanelContents:, implemented by YTWatchNextResponseViewController, which
    // owns `id.watch_next.view`). That delegate IS set -- the two earlier readings of nil were
    // taken before it was assigned -- so there is a real presenter here to talk to.
    id<YTLNativeQueueChain> p2 = (id<YTLNativeQueueChain>)panel;
    // -updatePlaylistPanelContents: takes the contentsARRAY, not the renderer that holds it.
    // This cost a crash loop and three .ips files to learn. YouTube's own call is
    // -[YTPlaylistPanelController updateSelectedVideoIndex] (0x1016d0b7c):
    //
    //     IVar1 = fullPlaylistPanelRenderer(self);
    //     IVar1 = contentsArray(IVar1);              <-- unwraps it
    //     updatePlaylistPanelContents_(ivar 0xb0, IVar1);
    //
    // We handed over the whole YTIPlaylistPanelRenderer. The receiver stores it as a collection
    // and something downstream sends it -count, which a GPBMessage does not answer: SIGABRT with
    // "-[YTIPlaylistPanelRenderer count]: unrecognized selector". The .ips redacts the class
    // (`-[%s %s]`), so this was only ever nameable because YTLFlagDiag's doesNotRecognizeSelector:
    // swizzle writes it down before the abort -- that hook earned its keep here.
    //
    // Guard the unwrap: a renderer with no contents yields nil and we push nothing, which is the
    // right outcome. Never pass the renderer through "just in case" -- that is the bug.
    id renderer = [p2 respondsToSelector:@selector(playlistPanelRenderer)] ? [p2 playlistPanelRenderer] : nil;
    id contents = [renderer respondsToSelector:@selector(contentsArray)]
                ? [(id<YTLNativeQueueChain>)renderer contentsArray] : nil;
    id upd = [p2 respondsToSelector:@selector(playlistPanelUpdateDelegate)] ? [p2 playlistPanelUpdateDelegate] : nil;
    if (upd && contents && [upd respondsToSelector:@selector(updatePlaylistPanelContents:)]) {
        @try {
            [(id<YTLNativeQueueChain>)upd updatePlaylistPanelContents:contents];
            // Debug, not Warn. This fires on every rebuild -- six times in forty seconds in the
            // 4.9.43 capture -- and nothing about it is drift or a failed feature. It was Warn
            // back when a successful push was the question; now that the panel works it is just
            // the routine path, and leaving it at Warn drowns the real signals in a release
            // capture, which is the exact mistake §9 warns about.
            YTLQPATHV("panel.pushed", @"rows=%lu", (unsigned long)after);
            ytlQueueDumpState("after push");
            YTLLogD(YTLCatQueue, @"native-queue: PUSHED %lu row(s) to %@ -- shouldShow now %d",
                    (unsigned long)after, NSStringFromClass([upd class]), [p2 shouldShowPlaylist]);
        } @catch (NSException *e) {
            YTLLogE(YTLCatQueue, @"native-queue: updatePlaylistPanelContents: threw %@ -- %@", e.name, e.reason);
        }
    } else {
        YTLLogW(YTLCatQueue, @"native-queue: nothing pushed -- delegate=%@ contents=%@ "
                             @"(queue=%lu, panel=%@) -- too early, or nothing to send",
                upd ? NSStringFromClass([upd class]) : @"nil",
                contents ? NSStringFromClass([contents class]) : @"nil",   // the array, not the renderer
                (unsigned long)after, NSStringFromClass([panel class]));
    }

    if ([panel respondsToSelector:@selector(refreshPlaylistCollectionViewController)])
        [(id<YTLNativeQueueChain>)panel refreshPlaylistCollectionViewController];
}

// Tell the queue's observers what we just did, the way YouTube tells them.
//
// This is the answer to a question I kept answering badly. YTPlaylistPanelController declares
// <YTQueueControllerObserver> right there in its @interface -- it has observed the queue all
// along. Appending straight into _queueItemsController skips YTQueueController's notification of
// its observers, so the panel was never told anything had changed, and I kept trying to
// compensate by shoving state into it by hand and then hunting for the right millisecond to do
// it in.
//
// With a notification there is no millisecond to find. We say what happened; the panel reacts
// when it is ready, by its own code path, building whatever it needs from the queue it already
// has a pointer to. That is also why the protocols were worth reading and the signatures were
// not enough: a signature says what you CAN call, a protocol says WHEN things happen.
static void ytlNotifyQueueObservers(NSUInteger before, NSUInteger after, NSUInteger insertedAt);
static void ytlNativeQueueEnsurePanelVisible(void);

// How many items WE put into the queue by the private path and have not yet reported, and
// whether we have reported them. Reset when a fresh YTQueueItemsController is built.
//
// This used to be a BASELINE -- the queue's length before we touched it -- and delivery fired
// whenever the live count exceeded it. That inference is only sound when we are the sole author
// of the queue, which is true for exactly one case: a singleton video, where the server sends no
// playlist and nothing but our appends ever land. It is false for every real playlist. Open
// Watch Later and the server fills this same queue with a hundred videos; the delta is entirely
// YouTube's work, and we claimed it, so the observer callback fired on every playlist, mix and
// radio -- including with nativeQueue switched OFF, because nothing on this path was gated.
// That is the "playing Watch Later crashes the app" report.
//
// WHAT THE CALLBACK ACTUALLY DOES, because I guessed this wrong first and the decompile said
// otherwise. -[YTPlaylistPanelController queueController:didInsertVideoCount:atIndex:]
// (0x1016d0b64) DISCARDS both arguments and tail-jumps straight into -updateSelectedVideoIndex
// (0x1016d0b7c), which is a whole-panel refresh: re-read fullPlaylistPanelRenderer, push
// totalVideos into the shared counter, -updateSelectedIndex:, -updateLocalPlaybackSequence,
// -updatePlaylistPanelContents:. It is NOT an incremental row insert, so this was never a
// collection-view count mismatch and passing honest numbers would NOT have fixed it. The damage
// is the refresh itself: we drive it from inside -[YTPlaylistPanelController
// initWithAccountID:parentResponder:] (ytlLatchPanel runs on the return of %orig) and again at
// watch-setup, i.e. against a panel whose index ivars YouTube has not finished setting. The cure
// is to not make the call, not to make it more accurate.
//
// So: count what we actually inserted instead of inferring it from a length that someone else is
// also allowed to change. Nobody else increments this, so "the server filled the queue" now
// reads as zero and we stay quiet, which is the correct thing to say.
static NSUInteger gYTLNativeQueueInserted;
static BOOL gYTLNativeQueueNotified;

// Deliver the observer callbacks, from the one place that has a recipient.
//
// The first version of this fired straight after the append and opened with `if (!panel) return`
// -- which is nil at that moment, because the items controller is built BEFORE the panel. It
// would have returned silently, without even a log, and I would have read the absence as the
// notification not working rather than not being sent. Having a notification does not help if
// the thing being notified does not exist yet.
//
// So: record what we inserted, and deliver when there is someone to deliver to. The baseline is
// the count before OUR first insertion -- including the seed -- so the panel is told about the
// whole change, not just the part after the seed.
static void ytlNativeQueueDeliverNotification(NSString *trigger) {
    // GATE 0, and it is not a formality. Every other entry point in this subsystem checks the
    // flag; this one never did, so a user who had never enabled the spike still got the observer
    // callback -- and the crash that came with it. An unfinished feature must be inert when it is
    // off, or "off" means nothing.
    if (!ytlBool(@"nativeQueue")) return;
    id panel = gYTLPanelController;
    id<YTLNativeQueueChain> items = gYTLQueueItemsController;
    if (!panel || !items || gYTLNativeQueueNotified) return;
    if (gYTLNativeQueueInserted == 0) return;      // the server filled it, not us -- say nothing
    if (![items respondsToSelector:@selector(count)]) return;
    NSUInteger after = [items count];
    // Clamp to the live length. Our tally can only outrun the queue if something removed items
    // behind us, and reporting more insertions than the queue can hold is the exact assertion
    // this whole change exists to stop firing.
    NSUInteger ours = MIN(gYTLNativeQueueInserted, after);
    if (ours == 0) return;
    gYTLNativeQueueNotified = YES;
    ytlNotifyQueueObservers(after - ours, after, after - ours);
    YTLLogD(YTLCatQueue, @"native-queue: delivered %lu of our own insertion(s) on %@",
            (unsigned long)ours, trigger);
    ytlNativeQueueEnsurePanelVisible();
}

static void ytlNotifyQueueObservers(NSUInteger before, NSUInteger after, NSUInteger insertedAt) {
    id panel = gYTLPanelController;
    if (!panel || after <= before) return;
    id qc = [panel respondsToSelector:@selector(queueController)]
          ? [(id<YTLNativeQueueChain>)panel queueController] : nil;
    if (!qc) { YTLLogD(YTLCatQueue, @"notify: no queueController to attribute the change to"); return; }
    NSUInteger count = after - before;
    @try {
        id<YTLNativeQueueChain> p = (id<YTLNativeQueueChain>)panel;
        // This used to send a four-call "same order YouTube uses" sequence. Three of those four
        // selectors do not exist anywhere in the binary -- videosWillBeInsertedInQueueController:,
        // numberOfItemsWillChangeInQueueController: and
        // queueController:numberOfItemsDidChangeFrom:to:nowPlayingIndexChanged: -- so their
        // respondsToSelector: guards always returned NO and the sequence never happened. The
        // guards made dead calls look like careful defensive code, and the comment asserted an
        // ordering that no run has ever performed.
        //
        // The panel's real observer protocol is queueController:did*: (didInsertVideoCount:atIndex:,
        // didRemoveVideoAtIndexPath:, nowPlayingItemAtIndex:, didReplacePlaylistWithPlaylistPanel:,
        // ...). Of the original four only didInsertVideoCount:atIndex: was ever real, so that is
        // all that is left here.
        if ([panel respondsToSelector:@selector(queueController:didInsertVideoCount:atIndex:)]) {
            [p queueController:qc didInsertVideoCount:count atIndex:insertedAt];
        } else {
            YTLLogW(YTLCatQueue, @"notify: panel %@ has no queueController:didInsertVideoCount:atIndex: "
                                 @"-- the observer protocol moved; the panel will not refresh",
                    NSStringFromClass([panel class]));
        }
        YTLLogW(YTLCatQueue, @"notify: told the panel %lu item(s) went in at %lu (%lu -> %lu)",
                (unsigned long)count, (unsigned long)insertedAt,
                (unsigned long)before, (unsigned long)after);
    } @catch (NSException *e) {
        YTLLogE(YTLCatQueue, @"notify: observer callback threw %@ -- %@", e.name, e.reason);
    }
}

// REVEAL THE NATIVE LIST ON THE FIRST ADD.
//
// Queueing something used to change nothing you could see: the item went in, the panel stayed
// collapsed, and the only feedback was our toast. YouTube's own reveal is a two-liner it runs
// itself at the end of -[YTWatchViewController updateWithWatchNextResponse:] --
//   if ([_playlistPanelController shouldShowPlaylist]) [self showPlaylistMiniBar];
// -- and -showPlaylistMiniBarIfNeeded (0x10150f664) is precisely that pair behind one selector.
// shouldShowPlaylist (0x1016cebdc) already returns YES whenever the panel exists and we are not
// casting, which the device log confirms, so the gate is not the thing standing in our way: the
// call simply was never made outside a watch-next response.
//
// Cheap and idempotent -- "IfNeeded" is YouTube's own word, and the bar being up already is the
// no-op case. Main thread only, which every caller here is (menu handlers and the pending flush).
static void ytlNativeQueueRevealMiniBar(void) {
    id wvc = gYTLWatchVC;
    if (!wvc) { YTLLogD(YTLCatQueue, @"minibar: no watch controller latched yet"); return; }
    if (![wvc respondsToSelector:@selector(showPlaylistMiniBarIfNeeded)]) {
        YTLLogW(YTLCatQueue, @"minibar: %@ has no showPlaylistMiniBarIfNeeded -- the reveal "
                             @"selector moved; the queue will fill but stay hidden",
                NSStringFromClass([wvc class]));
        return;
    }
    @try {
        [(id<YTLNativeQueueChain>)wvc showPlaylistMiniBarIfNeeded];
        YTLLogD(YTLCatQueue, @"minibar: asked %@ to reveal", NSStringFromClass([wvc class]));
    } @catch (NSException *e) {
        YTLLogE(YTLCatQueue, @"minibar: reveal threw %@ -- %@", e.name, e.reason);
    }
}

// GIVE THE FAB SOMETHING TO OPEN.
//
// The mini bar does not draw a list. -[YTPlaylistMiniBarViewController
// playlistMiniBarViewDidTapExpand:] (0x1015fd414) sends a YTIShowEngagementPanelEndpoint with
// panelIdentifier "engagement-panel-playlist" and nothing else -- so with no panel registered
// under that name the command resolves to nothing, the bar hides, and you get the reported
// "tapping the fab just makes the fab disappear".
//
// The panel is built by +playlistEngagementPanelSupportedRenderersWithWatchNextResponse:
// (0x1016cda18), whose FIRST line is `if (!hasSingleColumnPlaylistPanelRenderer(response))
// return 0`. A video with no server playlist has no such field, so the builder bails and every
// stage below it behaves correctly on nil -- which is why nothing ever logged an error.
//
// We are hooking, not calling an API, so we do not have to arrange for YouTube to WANT to build
// this. We hand the builder the one field it refuses to proceed without -- our own queue's
// renderer, the same object the panel already draws from -- and let YouTube construct the whole
// panel: header, contextual counts, menu, VE types, action buttons. Reimplementing those sixty
// lines of protobuf would be a worse copy of code that is already right there.
//
// Deliberately NOT routed through -updateWithWatchNextResponse:, which is the obvious way and a
// trap: that method opens with `if (shouldClearQueueContextParamsForAutonav(...)) clearQueue()`
// and can wipe the queue we just built. The class builder is a pure function of the response, so
// calling it directly touches nothing else.
static void ytlNativeQueueInstallEngagementPanel(const char *why) {
    id<YTLNativeQueueChain> panel = gYTLPanelController;
    if (!panel || !ytlBool(@"nativeQueue")) return;
    Class cls = %c(YTPlaylistPanelController);
    if (![cls respondsToSelector:@selector(playlistEngagementPanelSupportedRenderersWithWatchNextResponse:)]) {
        YTLLogW(YTLCatQueue, @"panel: +playlistEngagementPanelSupportedRenderersWithWatchNextResponse: "
                             @"is gone -- the FAB has nothing to open and cannot be given anything");
        return;
    }
    @try {
        if (![panel respondsToSelector:@selector(watchNextResponse)]
         || ![panel respondsToSelector:@selector(fullPlaylistPanelRenderer)]) return;
        id resp = [panel watchNextResponse];
        id renderer = [panel fullPlaylistPanelRenderer];
        if (!resp || !renderer) {
            YTLLogD(YTLCatQueue, @"panel: nothing to install yet (resp=%d renderer=%d) [%s]",
                    resp != nil, renderer != nil, why);
            return;
        }
        // WRITE THE REAL PATH. There is no field called singleColumnPlaylistPanelRenderer.
        //
        // Two wrong attempts before this one, both failing for the SAME reason and neither
        // saying so:
        //   setValue:forKey:  -> NSUnknownKeyException (not KVC-compliant)
        //   setSingleColumn…: -> NSInvalidArgumentException (unrecognized selector)
        // I read the first as "GPB fields need a message send, not KVC" and wrote that into
        // AGENTS.md. Wrong: the accessor is not a protobuf field at all. It is a hand-written
        // read-only convenience getter over a nested path (0x10438ea88):
        //     contents.singleColumnWatchNextResults.playlist.playlist
        // with its has… twin (0x10438f67c) testing …playlist.rendererOneOfCase == 0x3049158.
        // No field, so no generated setter and nothing for KVC to find. A plausible mechanism
        // that explains the symptom is not the same as the mechanism, and I shipped the guess.
        //
        // So walk the chain and set the oneof member at the far end. GPB getters auto-create the
        // intermediate submessages; an auto-created one only attaches to its parent once a field
        // is set on it, which the final setPlaylist: does. The readback below is what confirms
        // that actually happened -- it is not decoration.
        id<YTLNativeQueueChain> node = nil; NSString *broke = nil;
        if (![resp respondsToSelector:@selector(contents)]) broke = @"contents";
        else {
            node = [(id<YTLNativeQueueChain>)resp contents];
            if (![node respondsToSelector:@selector(singleColumnWatchNextResults)])
                broke = @"singleColumnWatchNextResults";
            else {
                node = [node singleColumnWatchNextResults];
                if (![node respondsToSelector:@selector(playlist)]) broke = @"playlist";
                else node = [node playlist];
            }
        }
        if (broke || !node || ![node respondsToSelector:@selector(setPlaylist:)]) {
            // Name the link that broke. "could not set the renderer" sends the next person down
            // the whole chain by hand; naming the hop points straight at the rename.
            YTLQPATHV("install.path-broke", @"at=%@", broke);
            YTLLogW(YTLCatQueue, @"panel: watch-next path broke at %@ -- the nested route to "
                                 @"singleColumnPlaylistPanelRenderer moved [%s]",
                    broke ?: @"setPlaylist:", why);
            return;
        }
        @try {
            [node setPlaylist:renderer];
        } @catch (NSException *e) {
            YTLLogE(YTLCatQueue, @"panel: setPlaylist: threw %@ -- %@", e.name, e.reason);
            return;
        }
        // ASK, do not assume. A setter that silently no-ops would otherwise look identical to a
        // config gate refusing us two lines further down, and those need opposite fixes.
        if ([resp respondsToSelector:@selector(hasSingleColumnPlaylistPanelRenderer)]
            && ![(id<YTLNativeQueueChain>)resp hasSingleColumnPlaylistPanelRenderer]) {
            YTLQPATH("install.write-did-not-take");
            YTLLogW(YTLCatQueue, @"panel: set the renderer but has… still says NO -- the write "
                                 @"did not take [%s]", why);
            return;
        }
        id built = [cls playlistEngagementPanelSupportedRenderersWithWatchNextResponse:resp];
        if (!built) {
            // The field went in and the builder still said no, so a LATER gate turned us down --
            // the MDX/queue-phase config checks that follow the bail. Worth a Warn: it is the
            // difference between "we could not reach the builder" and "the builder refused us".
            YTLQPATH("install.builder-nil");
            YTLLogW(YTLCatQueue, @"panel: builder still returned nil after installing "
                                 @"singleColumnPlaylistPanelRenderer -- a later gate refused [%s]", why);
            return;
        }
        [(id)panel setValue:built forKey:@"playlistEngagementPanelSupportedRenderers"];

        // ...and MAKE SOMETHING READ IT. Storing the renderers is not registering them.
        //
        // The container snapshots: replaceContentsWithEngagementPanelRenderers:trackingParams:
        // pulls playlistEngagementPanelSupportedRenderers off the responder chain once, registers
        // what it got, and then removeEngagementPanelsNotPresentInRenderers: drops anything that
        // was not in that list. That snapshot is taken during watch-page setup, long before the
        // user queues anything -- so without this the ivar above is written and never read again,
        // and the FAB keeps opening nothing while our log cheerfully says "installed".
        //
        // That is the same mistake as the mini bar, one layer down: owning the question and not
        // the answer. Writing the value was never the goal; being registered is.
        id wvc = gYTLWatchVC;
        if (wvc && [wvc respondsToSelector:@selector(refreshEngagementPanelRenderersWithWatchNextResponse:)]) {
            @try {
                [(id<YTLNativeQueueChain>)wvc refreshEngagementPanelRenderersWithWatchNextResponse:resp];
            } @catch (NSException *e) {
                YTLLogE(YTLCatQueue, @"panel: re-register threw %@ -- %@", e.name, e.reason);
            }
        } else {
            YTLQPATHV("install.no-watchvc", @"wvc=%@", wvc ? NSStringFromClass([wvc class]) : @"nil");
            YTLLogW(YTLCatQueue, @"panel: installed the renderers but cannot re-register them "
                                 @"(watchVC=%@) -- the container keeps its old snapshot and the "
                                 @"FAB will still open nothing",
                    wvc ? NSStringFromClass([wvc class]) : @"nil");
        }
        YTLQPATHV("install.ok", @"why=%s", why);
        ytlQueueDumpState(why);
        YTLLogI(YTLCatQueue, @"panel: engagement panel installed and re-registered (%@) [%s]",
                NSStringFromClass([built class]), why);
    } @catch (NSException *e) {
        YTLLogE(YTLCatQueue, @"panel: install threw %@ -- %@", e.name, e.reason);
    }
}

// Returns YES if the item reached the native queue. Never throws: every step is guarded, because
// a spike that can crash the app is a spike nobody will leave switched on.
static BOOL ytlNativeQueueAppend(NSString *videoID, BOOL playNext) {
    if (!ytlBool(@"nativeQueue") || !videoID.length) return NO;
    @try {
        NSString *why = nil; id panel = nil;
        id<YTLNativeQueueChain> items = ytlNativeQueueItems(&why, &panel);
        if (!items) {
            // No panel yet is the ordinary case (queued from the feed, nothing playing), so it
            // is Debug and the id is held for the flush. Any OTHER break is a real failure.
            if (!gYTLPanelController && [why hasPrefix:@"no playlist panel"]) {
                YTLQPATHV("append.hold-pending", @"vid=%@ next=%d", videoID, playNext);
                if (!gYTLNativeQueuePending) gYTLNativeQueuePending = [NSMutableArray array];
                if (!ytlPendingContains(videoID))
                    [gYTLNativeQueuePending addObject:@{@"id": videoID, @"next": @(playNext)}];
                YTLLogD(YTLCatQueue, @"native-queue: holding %@ until a panel exists (%lu pending)",
                        videoID, (unsigned long)gYTLNativeQueuePending.count);
            } else {
                YTLQPATHV("append.chain-broken", @"at=%@", why);
                YTLLogW(YTLCatQueue, @"native-queue: chain broken at -- %@", why);
            }
            return NO;
        }
        NSUInteger before = [items respondsToSelector:@selector(count)] ? [items count] : 0;
        id renderer = ytlBuildPanelVideoRenderer(videoID);
        if (!renderer) { YTLLogW(YTLCatQueue, @"native-queue: could not build a panel renderer"); return NO; }
        id qi = (id)%c(YTQueueItem);
        if (![qi respondsToSelector:@selector(queueItemWithPlaylistPanelVideoRenderer:)]) {
            YTLLogW(YTLCatQueue, @"native-queue: YTQueueItem has no +queueItemWithPlaylistPanelVideoRenderer:");
            return NO;
        }
        id item = [qi queueItemWithPlaylistPanelVideoRenderer:renderer];
        if (!item) { YTLLogW(YTLCatQueue, @"native-queue: YTQueueItem build returned nil for %@", videoID); return NO; }

        // SEED THE NOW-PLAYING VIDEO FIRST.
        //
        // YouTube's queue holds the CURRENT video at videoIndex, with "up next" after it. Append
        // into an empty queue and you get count=1, videoIndex=0 -- so the one entry is both the
        // current item and the last one, isEndOfPlaylist comes back YES, and the panel stays
        // hidden because by its own model there is nothing next. That is exactly what the device
        // reported: renderer installed, contents present, endOfPlaylist=1, still hidden.
        //
        // So put the playing video in at index 0 before ours goes in behind it. It costs one
        // extra item and makes the queue mean what YouTube thinks a queue means.
        // DO NOT SEED A FEED AUTO-PREVIEW.
        //
        // Scrolling the home feed autoplays a muted inline preview, and that fires
        // -didActivateNewPlaybackWithContentVideo: exactly like a real watch does. So the preview
        // became "the now-playing video", and the next queue insert seeded it at index 0 --
        // putting a video in the list that the user never queued and never chose to watch. That
        // is the reported "the list had a video that autoplayed in it".
        //
        // Gating the SEED rather than the tracking is deliberate: gYTLLastActiveVID is also what
        // the highlight matches on, and the miniplayer may or may not count as inline here. Not
        // seeding is the narrow fix; refusing to track would risk breaking queueing while a video
        // plays in the miniplayer, which is a real thing people do.
        BOOL previewing = gYTLPlayer && [gYTLPlayer respondsToSelector:@selector(isInlinePlaybackActive)]
                        && [(id<YTLNativeQueueChain>)gYTLPlayer isInlinePlaybackActive];
        if (previewing) {
            YTLQPATHV("append.seed-skipped-preview", @"would-have-seeded=%@", gYTLLastActiveVID);
            YTLLogD(YTLCatQueue, @"native-queue: not seeding %@ -- it is a feed auto-preview, "
                                 @"not something being watched", gYTLLastActiveVID);
        }
        if (!previewing && before == 0 && gYTLLastActiveVID.length && ![gYTLLastActiveVID isEqualToString:videoID]) {
            id seedR = ytlBuildPanelVideoRenderer(gYTLLastActiveVID);
            id seed  = seedR ? [qi queueItemWithPlaylistPanelVideoRenderer:seedR] : nil;
            YTLQPATHV("append.seed-attempt", @"seed=%@ for=%@", gYTLLastActiveVID, videoID);
            if (seed && [items appendQueueItem:seed]) {
                before = [items count];
                // ...and SAY SO. Seeding the array is only half of it: nowPlayingIndex is a
                // separate ivar that insertQueueItems:atIndex: never touches (confirmed in the
                // decompile -- it notifies observers and updates the lock screen, and that is
                // all). Leave it alone and it keeps whatever it held before, which on a fresh
                // watch is the NSIntegerMax sentinel clearQueueAndNotifyObservers: leaves
                // behind. Every later "play next" then computes its destination from garbage.
                // The setter is bounds-checked, so this only takes because the seed is in.
                id<YTLNativeQueueChain> seedQC = gYTLQueueController;
                if (seedQC && [seedQC respondsToSelector:@selector(setNowPlayingIndex:)])
                    [seedQC setNowPlayingIndex:0];
                YTLLogD(YTLCatQueue, @"native-queue: seeded now-playing %@ at index 0 (count=%lu)",
                        gYTLLastActiveVID, (unsigned long)before);
            } else {
                YTLLogW(YTLCatQueue, @"native-queue: could not seed now-playing %@", gYTLLastActiveVID);
            }
        }

        // PREFER YOUTUBE'S OWN INSERT.
        //
        // -[YTQueueController insertQueueItems:atIndex:] is the public mutation entry point, and
        // the queue controller is what owns the observers -- so going through it does the insert
        // AND notifies everything that cares, including the playlist panel, by YouTube's own code
        // path. Every observer callback I was preparing to send by hand is one this already
        // sends, at the right moment, without us knowing when that moment is.
        //
        // We were reaching past it into _queueItemsController, which is the storage behind it.
        // That stores the item and tells nobody -- which is the entire reason the panel never
        // updated and the entire reason there was a timing problem to solve.
        //
        // The items-controller path stays as the fallback: it is what we proved works for
        // insertion, and if the public API is not there on some version we still queue.
        BOOL ok = NO, viaController = NO;
        id<YTLNativeQueueChain> qc = gYTLQueueController;

        // WHERE "PLAY NEXT" GOES. This used to be index 0, which is the one place it must not be.
        //
        // We seed the now-playing video at index 0, so inserting at 0 puts the queued video IN
        // FRONT of the thing currently playing. Three "play next" taps and the queue reads
        // [new3, new2, new1, now-playing] -- every queued item BEHIND the playhead, with
        // nowPlayingIndex pointing at the last slot. The paddle then asks for nowPlayingIndex+1,
        // runs off the end, and YouTube falls through to its autoplay-promotion branch and plays
        // a recommendation. That is the whole "I queued it and it played something else" bug: the
        // insert was never the broken part, the destination was.
        //
        // The right destination is not a guess, it is the paddle's own arithmetic read back:
        //   nextNavigableVideoIndexWithAutoplay: = nowPlayingIndex + offsetForHeaderItem + 1
        // so we put the item exactly there. offsetForHeaderItem is 1 only when item 0 is a
        // header/message renderer rather than a video; ours are videos, so it is normally 0 --
        // but ask rather than assume, it costs one message send on a user action.
        NSUInteger insertAt = before;                 // "add to queue" = the end. Unchanged.
        // Read these ALWAYS, not just on the play-next branch. The first version left np at its
        // NSUIntegerMax placeholder on the append path and then printed it, so the log read
        // `nowPlaying=18446744073709551615` for a case where we had never asked the device --
        // a placeholder dressed up as a measurement, and indistinguishable from the real
        // sentinel. Two message sends on a user action is not a cost worth lying for.
        BOOL haveNP = qc && [qc respondsToSelector:@selector(nowPlayingIndex)];
        NSUInteger np = haveNP ? [qc nowPlayingIndex] : NSUIntegerMax, hdr = 0;
        if (qc && [qc respondsToSelector:@selector(offsetForHeaderItem)]) hdr = [qc offsetForHeaderItem];
        if (playNext) {
            if (np < before) {
                insertAt = MIN(np + hdr + 1, before);
                YTLQPATHV("append.play-next-placed", @"np=%lu hdr=%lu -> at=%lu of=%lu",
                          (unsigned long)np, (unsigned long)hdr,
                          (unsigned long)insertAt, (unsigned long)before);
            } else {
                // Not a real index -- the sentinel, or a queue we never seeded. Appending is the
                // honest fallback: it still queues, it just cannot promise to be next. Warn,
                // because silently demoting "play next" to "play last" is exactly the kind of
                // thing that gets reported as "the queue is broken" with no line to point at.
                YTLQPATH("append.play-next-fallback-append");
                YTLLogW(YTLCatQueue, @"native-queue: nowPlayingIndex=%lu is outside a queue of %lu"
                                     @" -- cannot place 'play next', appending instead",
                        (unsigned long)np, (unsigned long)before);
            }
        }
        if (qc && [qc respondsToSelector:@selector(insertQueueItems:atIndex:)]) {
            @try {
                [qc insertQueueItems:@[item] atIndex:insertAt];
                ok = viaController = YES;
                YTLQPATHV("append.via-queue-controller", @"at=%lu", (unsigned long)insertAt);
            } @catch (NSException *e) {
                YTLLogW(YTLCatQueue, @"native-queue: insertQueueItems:atIndex: threw %@ -- %@; "
                                     @"falling back to the items controller", e.name, e.reason);
            }
        }
        // Same destination on the fallback path. This one hardcoded 0 as well, so a version
        // without the public insert got the bug back even after the line above was fixed.
        if (!ok)
            ok = (playNext && insertAt < before && [items respondsToSelector:@selector(insertQueueItem:atIndex:)])
               ? [items insertQueueItem:item atIndex:insertAt]
               : [items appendQueueItem:item];
        NSUInteger after = [items respondsToSelector:@selector(count)] ? [items count] : 0;

        // The count is the only honest proof. A method that returns YES and leaves the queue the
        // same length has not queued anything.
        if (!ok || after <= before) {
            YTLQPATHV("append.refused", @"ret=%d %lu->%lu", ok, (unsigned long)before, (unsigned long)after);
            YTLLogW(YTLCatQueue, @"native-queue: %@ REFUSED %@ (ret=%d, count %lu -> %lu)",
                    NSStringFromClass([(id)items class]), videoID, ok,
                    (unsigned long)before, (unsigned long)after);
            return NO;
        }
        // Only hand-notify when we had to use the private path. Through the queue controller,
        // YouTube has already told its observers -- doing it again would report the same insert
        // twice.
        if (viaController) {
            // Deliberately NOT setting gYTLNativeQueueNotified here any more. It used to be set
            // to mean "don't double-report", but it is a whole-session latch: one insert through
            // the public API silenced every later insert that had to fall back to the private
            // path. Not incrementing the tally already says "we owe nobody a notification for
            // this one", which is the narrower and truer statement.
            // GATE 2. The count is the claim: "inserted" without it is an assertion, with it is
            // evidence. A reader who sees this line and then an empty panel knows the break is
            // downstream of the queue array, which is the whole point of numbering these.
            YTLLogI(YTLCatQueue, @"native-queue: GATE2 inserted via YTQueueController, count %lu -> %lu"
                                 @" -- observers notified by YouTube",
                    (unsigned long)before, (unsigned long)after);
        } else {
            // The measured delta, not 1: appendQueueItem: is free to coalesce or expand, and the
            // count is the only honest proof of what landed (same rule as the refusal check above).
            gYTLNativeQueueInserted += (after - before);
            ytlNativeQueueDeliverNotification(@"append");   // no-ops until the panel is up
        }
        // "not asked" is not "said no". The first version printed shouldShowPlaylist=0 while the
        // panel was nil and had never been consulted, which read as a definite answer and sent me
        // looking in the wrong place for a round.
        NSString *showState = gYTLPanelController && [gYTLPanelController respondsToSelector:@selector(shouldShowPlaylist)]
            ? ([(id<YTLNativeQueueChain>)gYTLPanelController shouldShowPlaylist] ? @"YES" : @"no")
            : @"no-panel-yet";

        if ([panel respondsToSelector:@selector(refreshPlaylistCollectionViewController)])
            [(id<YTLNativeQueueChain>)panel refreshPlaylistCollectionViewController];
        // Order matters: give the FAB its panel BEFORE showing the FAB. The bar is only an entry
        // point, and an entry point that appears before its destination exists is precisely the
        // dead affordance this file already warns about further down.
        ytlNativeQueueInstallEngagementPanel("after insert");
        YTLQPATHV("append.accepted", @"vid=%@ at=%lu count=%lu", videoID, (unsigned long)insertAt,
                  (unsigned long)after);
        ytlQueueDumpState("after insert");
        ytlNativeQueueRevealMiniBar();      // the queue is non-empty now: let it be seen
        // Say which of the three things nowPlayingIndex is: a usable index, YouTube's sentinel
        // (or otherwise past the end), or a question we could not ask. Printing a bare number
        // for all three is what made the last capture ambiguous.
        NSString *npState = !qc     ? @"no-queue-controller"
                          : !haveNP ? @"no-nowPlayingIndex-selector"
                          : np >= before ? [NSString stringWithFormat:@"%lu(past-end-of-%lu)",
                                            (unsigned long)np, (unsigned long)before]
                          : [NSString stringWithFormat:@"%lu", (unsigned long)np];
        YTLLogW(YTLCatQueue, @"native-queue: ACCEPTED %@ (%@ at %lu, nowPlaying=%@ hdr=%lu,"
                             @" count %lu -> %lu, shouldShowPlaylist=%@)",
                videoID, playNext ? @"play-next" : @"append", (unsigned long)insertAt,
                npState, (unsigned long)hdr,
                (unsigned long)before, (unsigned long)after, showState);
        return YES;
    } @catch (NSException *e) {
        YTLLogE(YTLCatQueue, @"native-queue: threw %@ -- %@", e.name, e.reason);
        return NO;
    }
}

static void ytlPresentQueueViewer(void) {
    YTLQueueViewController *vc = [YTLQueueViewController new];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (@available(iOS 15.0, *)) {
        UISheetPresentationController *sp = nav.sheetPresentationController;
        sp.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        sp.prefersGrabberVisible = YES;
    }
    [[%c(YTUIUtils) topViewControllerForPresenting] presentViewController:nav animated:YES completion:nil];
}

// NOTE: no player-overlay queue button. We tried one (hand-rolled, then via YTVideoOverlay)
// and both broke iSponsorBlock's skip overlay -- iSponsorBlock does its OWN button management
// on YTMainAppControlsOverlayView (addSubview + a layoutSubviews hook), and a second manager on
// that view displaces its button. The queue is reachable via the long-press "View queue" action
// instead. If a watch-page button is revisited, it must not touch YTMainAppControlsOverlayView.
//
// ...which is exactly why the queue overlay below HIJACKS the native prev/next paddles rather than
// ADDING a button: hooking existing controls adds no subview, so iSB's own skip-button management on
// this view is untouched. [SPIKE -- instrumented, gated on enableQueue; verify on-device that it
// shows, advances the queue, and doesn't disturb iSB before this is made permanent.]
// playlistControlsHidden distinguishes a SINGLETON video (YES) from a real playlist (NO),
// independent of autonav/history (which make hasNext/hasPreviousVideo YES even on singletons --
// so those can't tell the two apart). We only take over the paddles on a singleton.
@protocol YTLPlayerNav
- (BOOL)playlistControlsHidden;
@end
// True when we should drive the paddles: queue enabled + non-empty + a singleton video (not a
// real playlist). Everything below hangs off this -- no subview added, so iSB is untouched.
// Why the paddles are NOT ours, in words, for the one place that should say so out loud (an
// actual paddle press). Deliberately NOT called from ytlQueuePaddlesActive(): that runs on every
// overlay redraw, and a line per redraw would bury the one line per press that means something.
static NSString *ytlQueuePaddleStandDownReason(void) {
    if (!ytlBool(@"enableQueue"))  return @"enableQueue off";
    if (!ytlBool(@"queuePaddles")) return @"queuePaddles off";
    YTPlayerViewController *pvc = gYTLPlayer;
    if (!pvc) return @"no live player tracked";
    if (![pvc respondsToSelector:@selector(playlistControlsHidden)])
        return [NSString stringWithFormat:@"%@ has no -playlistControlsHidden (renamed?)",
                NSStringFromClass([pvc class])];
    if (![(id<YTLPlayerNav>)pvc playlistControlsHidden])
        return @"YouTube says this video is in a playlist/mix, so the native paddles own them";
    return @"unknown";
}

static BOOL ytlQueuePaddlesActive(void) {
    if (!ytlBool(@"enableQueue") || !ytlBool(@"queuePaddles") || [YTLQueueManager shared].count == 0) return NO;
    // Use the tracked live player, NOT overlay.playerViewController: YTMainAppControlsOverlayView has
    // no -playerViewController on YT 21.x, so touching it was an unrecognized-selector crash (fired
    // once the queue was non-empty and the overlay redrew its paddles → the "random" crash).
    YTPlayerViewController *pvc = gYTLPlayer;
    return pvc && [pvc respondsToSelector:@selector(playlistControlsHidden)]
        && [(id<YTLPlayerNav>)pvc playlistControlsHidden];
}
// Latch the panel and flush anything queued before one existed.
//
// The first attempt hooked -[YTWatchController setPlaylistPanelController:]. The selector is real
// -- it is in the 21.36.6 dump -- and the hook never fired once across a whole run that opened and
// played a video. A declared setter is not a called setter: the owning class almost certainly
// assigns its _playlistPanelController ivar directly, which no property hook can see. Textbook
// section 8: static verification proved the hook COULD fire, only the log proved it did not.
//
// So latch at construction instead. Both initialisers are hooked because YouTube picks between
// them, and a panel built through the one we skipped would be invisible to us.
//
// This also answers a question the setter never could: if NEITHER init fires while a video plays,
// then YouTube builds no playlist panel for a singleton at all -- and there is no native queue to
// append to, rather than one we are failing to reach.
static void ytlNativeQueueFlush(NSString *trigger);
static void ytlNativeQueueControllerReady(id controller, NSString *why);

// A new items controller means a new watch session and a queue that starts over, so our tally
// and the told-them-yet flag reset with it. Getting this wrong means either telling the panel
// about a change that already happened or never telling it at all.
static void ytlNativeQueueAdopt(id itemsController) {
    gYTLQueueItemsController = itemsController;
    gYTLNativeQueueInserted = 0;
    gYTLNativeQueueNotified = NO;
    YTLLogD(YTLCatQueue, @"native-queue: items controller adopted (count=%lu)",
            (unsigned long)([itemsController respondsToSelector:@selector(count)]
                            ? [(id<YTLNativeQueueChain>)itemsController count] : 0));
    // Deliberately NOT flushing here. YTQueueItemsController is constructed INSIDE
    // YTQueueController's init, so at this moment gYTLQueueController is still nil -- and
    // flushing now means every insert takes the private items-controller path and skips the
    // public API that notifies observers. The device said exactly that: "ACCEPTED ... (append)"
    // at the same millisecond as "queue controller latched", with no "inserted via
    // YTQueueController" line anywhere.
    //
    // Wait for the owner. ytlNativeQueueControllerReady is where the flush belongs.
}

// Give the queue controller a playlist panel to hang contents on.
//
// This is the whole reason the native panel never appeared, and it is one nil pointer. The panel's
// renderer does NOT come from the watch-next response and does NOT come from the panel controller's
// own _playlistPanelRenderer ivar (that one is a decoy -- the getter ignores it). It comes from
// YTQueueController's _playlistPanel, and -[YTPlaylistPanelController fullPlaylistPanelRenderer]
// then fills its contentsArray from [queueController playbackQueueItems] using YouTube's own
// playlistPanelContentsArrayFromQueueItems:. So YouTube will happily render OUR queue -- it just
// needs an object to render it into, and for a singleton watch the server never sends one.
//
// The renderer we seed is deliberately EMPTY. It does not need our videos in it: contentsArray is
// overwritten from the live queue items on every call, so a bare shell is sufficient and stays
// correct as the queue changes. Building a populated panel would be strictly more code and more
// drift surface for no gain.
//
// Two traps, both load-bearing:
//   1. replacePlaylistFromPlaylistPanel: REPLACES the queue. Seed only while it is still empty --
//      i.e. at controller-ready, before the flush -- never after inserting, which would wipe the
//      items we just added.
//   2. Only seed when the panel is genuinely nil. A real playlist, mix or radio DOES get a panel
//      from the server, and overwriting that would replace the user's actual playlist with nothing.
static void ytlNativeQueueSeedPanel(id controller) {
    if (!ytlBool(@"nativeQueue")) return;
    id<YTLNativeQueueChain> qc = (id<YTLNativeQueueChain>)controller;
    if (![qc respondsToSelector:@selector(playlistPanel)]) {
        YTLLogW(YTLCatQueue, @"native-queue: no playlistPanel on %@ "
                             @"-- YouTube moved the panel's data source; re-run the RE in re/QUEUE_PANEL_RE.md",
                NSStringFromClass([controller class]));
        return;
    }
    @try {
        if ([qc playlistPanel]) {               // a real playlist/mix/radio owns this; leave it alone
            YTLLogD(YTLCatQueue, @"native-queue: panel already present, not seeding");
            return;
        }
        Class cls = NSClassFromString(@"YTIPlaylistPanelRenderer");
        if (!cls) {
            YTLLogE(YTLCatQueue, @"native-queue: YTIPlaylistPanelRenderer class is gone");
            return;
        }
        id shell = [[cls alloc] init];

        // DO NOT use replacePlaylistFromPlaylistPanel: here. It is the obvious way in and it is a
        // trap: at 0x1016e35c8 it calls clearQueueAndNotifyObservers: UNCONDITIONALLY (no guard,
        // line 3571 of the decompile), stores your panel, then refills the queue *from that panel*.
        // Hand it an empty shell and the net effect is "wipe the queue, add nothing" -- taking the
        // now-playing video with it. All we ever wanted is the _playlistPanel ivar non-nil; the
        // clear-and-refill is collateral damage. Cost me a shipped build to find by reading it.
        //
        // KVC by NAME, not by offset: there is no setPlaylistPanel: anywhere on the class, so
        // setValue:forKey: falls through to the _playlistPanel ivar. If YouTube renames it this
        // throws and we log it, instead of an offset poke quietly corrupting a neighbouring ivar.
        [(id)qc setValue:shell forKey:@"playlistPanel"];
        if (![qc playlistPanel]) {
            YTLLogW(YTLCatQueue, @"native-queue: KVC set of playlistPanel did not stick "
                                 @"-- the ivar was probably renamed; re-run re/QUEUE_PANEL_RE.md");
            return;
        }

        // Setting the ivar alone leaves the panel controller ignorant. Replicate the ONE part of
        // YouTube's own path we actually want (0x1016e3659): tell the observers.
        id om = [(id)qc valueForKey:@"observerManager"];
        id<YTLNativeQueueChain> disp = [om respondsToSelector:@selector(dispatcher)]
                                     ? (id<YTLNativeQueueChain>)[om dispatcher] : nil;
        if ([disp respondsToSelector:@selector(queueController:didReplacePlaylistWithPlaylistPanel:)]) {
            [disp queueController:qc didReplacePlaylistWithPlaylistPanel:shell];
            YTLLogI(YTLCatQueue, @"native-queue: seeded playlist panel (was nil) and notified observers");
        } else {
            // Ivar is set, so the paddle and the renderer work; only the live view may lag.
            YTLLogW(YTLCatQueue, @"native-queue: seeded panel but no observer dispatcher "
                                 @"-- panel may not rebuild until the next queue change");
        }
    } @catch (NSException *e) {
        YTLLogE(YTLCatQueue, @"native-queue: seeding the playlist panel threw %@ -- %@", e.name, e.reason);
    }
}

// The queue controller is constructed LAST of the pair, so this is the first moment the public
// insert API exists. Flush held videos here, not when the storage appeared.
static void ytlNativeQueueControllerReady(id controller, NSString *why) {
    gYTLQueueController = controller;
    YTLLogD(YTLCatQueue, @"native-queue: %@", why);
    // Seed before the flush. This is no longer destructive (see ytlNativeQueueSeedPanel), but the
    // panel should exist before items land so the observers have something to render into.
    ytlNativeQueueSeedPanel(controller);
    ytlNativeQueueFlush(@"queue-controller ready");
}

static void ytlNativeQueueFlush(NSString *trigger) {
    if (gYTLNativeQueuePending.count == 0) return;
    // Copy and clear FIRST: ytlNativeQueueAppend puts failures back on this list, and mutating an
    // array while iterating it is the kind of bug that only shows up on a real device.
    NSArray<NSDictionary<NSString *, id> *> *pending = [gYTLNativeQueuePending copy];
    [gYTLNativeQueuePending removeAllObjects];
    YTLLogD(YTLCatQueue, @"native-queue: flushing %lu held video(s) (%@)",
            (unsigned long)pending.count, trigger);
    // Replay each one with the verb it was queued with, not a blanket append.
    YTLQPATHV("flush.replayed", @"n=%lu (%@)", (unsigned long)pending.count, trigger);
    for (NSDictionary *e in pending)
        ytlNativeQueueAppend(e[@"id"], [e[@"next"] boolValue]);
    ytlQueueDumpState("after flush");
}

static void ytlLatchPanel(id panel) {
    gYTLPanelController = panel;
    YTLLogD(YTLCatQueue, @"native-queue: panel latched (%@)", NSStringFromClass([panel class]));
    if (!panel) return;
    ytlNativeQueueFlush(@"panel built");
    ytlNativeQueueDeliverNotification(@"panel latched");
}

// Latch the items controller the moment one is built. This is the object -appendQueueItem: lives
// on, so holding it removes the entire chain from the critical path -- the panel and the watch
// controller are only needed to REDRAW afterwards, not to append.
//
// Both initialisers, because YouTube chooses between them and a queue built through the one we
// skipped would be invisible. If neither ever fires, YouTube builds no queue for this playback at
// all, which is a different finding from "we could not reach it".
// Force the gate. Removed once as "a button that does nothing", restored now that the contents
// are actually pushed: the FAB (`playlist_fab_view`, "Show Playlist Videos") is the only way into
// the panel, so without this there is no entry point to test at all. If the push still leaves it
// empty, this comes out again -- a dead affordance is worse than none.
%hook YTPlaylistPanelController
- (BOOL)shouldShowPlaylist { YTLFIRE("YTPlaylistPanelController", "shouldShowPlaylist");
    if (ytlBool(@"nativeQueue") && gYTLQueueItemsController
        && [gYTLQueueItemsController respondsToSelector:@selector(count)]
        && [(id<YTLNativeQueueChain>)gYTLQueueItemsController count] > 1)
        return YES;
    return %orig;
}
%end

// NOTE (historical): the first version of the hook above also wrote
// _playlistEngagementPanelSupportedRenderers directly, derived from the disassembly in
// re/QUEUE_PANEL_RE.md. Returning YES does the same job without touching private state.
// It worked, and it was a mistake. Forcing it made `playlist_fab_view` ("Show Playlist Videos")
// appear on the watch page -- and tapping it did nothing, because the gate only decides whether
// to OFFER the panel; the collection view controller behind it is still never built for a video
// with no server playlist. A button that does nothing is worse than no button, so it is gone.
//
// Keep the lesson, not the code: flipping a decision is cheap and safe only when you also own
// what happens next. Here we owned the question and not the answer.

// The presenter. Latched so there is something real to wire in when YouTube leaves the link nil.
%hook YTWatchNextResponseViewController
- (void)viewDidLoad { YTLFIRE("YTWatchNextResponseViewController", "viewDidLoad");
    %orig;
    gYTLWatchNextVC = self;
    YTLLogD(YTLCatQueue, @"native-queue: watch-next VC latched");
}
%end

// THE CONSTRUCTION MOMENT. The delegate and the response arrive together here, which is why a
// singleton never gets a panel: nothing upstream has a playlist to wire. Log what actually comes
// through -- is the delegate nil, or is it set and simply never used? -- and, when it is nil and
// we have a queue, put our latched presenter in afterwards.
%hook YTWatchController
- (void)setAutoplayAutonavController:(id)c infoCardContainer:(id)ic playlistPanelUpdateDelegate:(id)upd
                    watchNextResults:(id)wnr descriptionDetails:(id)dd teaserCarousel:(id)tc
                     currentEndpoint:(id)ce videoReportingRenderers:(id)vrr addToMenuRenderer:(id)amr
                   addToMenuEndpoint:(id)ame addToMenuLongPressEndpoint:(id)amlp shareEndpoint:(id)se
                   watchNextResponse:(id)resp {
    %orig;
    if (!ytlBool(@"nativeQueue")) return;
    YTLLogW(YTLCatQueue, @"native-queue: watch setup -- updateDelegate=%@ watchNextResults=%@ response=%@",
            upd ? NSStringFromClass([upd class]) : @"nil",
            wnr ? NSStringFromClass([wnr class]) : @"nil",
            resp ? NSStringFromClass([resp class]) : @"nil");
    // The condition here was backwards on the first try: it only wired when `upd` was nil, and
    // `upd` is never nil -- a real YTWatchNextResponseViewController arrives every time. The
    // delegate is not MISSING, it simply never reaches the panel controller. The watch controller
    // is handed a presenter and keeps it; nothing propagates it down unless there is a playlist.
    //
    // So the test is on the PANEL's pointer, not on the argument.
    id panel = gYTLPanelController;
    if (!panel) return;
    id<YTLNativeQueueChain> pc = (id<YTLNativeQueueChain>)panel;
    id existing = [pc respondsToSelector:@selector(playlistPanelUpdateDelegate)]
                ? [pc playlistPanelUpdateDelegate] : nil;
    if (existing) {
        // THIS is the moment everything is ready, and we were walking away from it.
        //
        // The push ran at flush time and reported delegate=nil, because the delegate arrives
        // about a second later -- the log shows the flush at .380, the watch-next VC latched at
        // .448, and the delegate present at +1.3s. Every earlier attempt pushed before the thing
        // it was pushing to existed. So push HERE, where we have just confirmed a delegate.
        YTLLogD(YTLCatQueue, @"native-queue: panel already has a delegate (%@)", NSStringFromClass([existing class]));
        ytlNativeQueueDeliverNotification(@"watch-setup (delegate confirmed)");
        return;
    }
    id presenter = upd ?: gYTLWatchNextVC;
    if (!presenter) { YTLLogW(YTLCatQueue, @"native-queue: no presenter to wire"); return; }
    @try {
        [panel setValue:presenter forKey:@"playlistPanelUpdateDelegate"];
        YTLLogW(YTLCatQueue, @"native-queue: wired %@ as the panel update delegate",
                NSStringFromClass([presenter class]));
        // Now push, so something actually happens rather than waiting for a refresh that the
        // presentation side has no reason to perform on its own.
        if ([presenter respondsToSelector:@selector(updatePlaylistPanelContents:)]) {
            @try {
                // contentsArray, NOT the renderer -- see the unwrap in
                // ytlNativeQueueEnsurePanelVisible for why this exact line crashed the app.
                id rend = [pc respondsToSelector:@selector(playlistPanelRenderer)]
                        ? [pc playlistPanelRenderer] : nil;
                [(id<YTLNativeQueueChain>)presenter updatePlaylistPanelContents:
                    [rend respondsToSelector:@selector(contentsArray)]
                        ? [(id<YTLNativeQueueChain>)rend contentsArray] : nil];
                YTLLogW(YTLCatQueue, @"native-queue: pushed panel contents after wiring");
            } @catch (NSException *e) {
                YTLLogE(YTLCatQueue, @"native-queue: push after wiring threw %@ -- %@", e.name, e.reason);
            }
        }
        if ([panel respondsToSelector:@selector(refreshPlaylistCollectionViewController)])
            [pc refreshPlaylistCollectionViewController];
    } @catch (NSException *e) {
        YTLLogE(YTLCatQueue, @"native-queue: could not wire the update delegate -- %@", e.reason);
    }
}
%end

// Latch the queue controller itself. It is the object with the public mutation API and the
// observer list, so holding it is what lets us stop poking its storage directly.
%hook YTQueueController
- (id)initWithAccountID:(id)accountID parentResponder:(id)responder { YTLFIRE("YTQueueController", "initWithAccountID:parentResponder:");
    id s = %orig;
    if (s) ytlNativeQueueControllerReady(s, @"queue controller latched");
    return s;
}
- (id)initWithAccountID:(id)accountID restorableQueueState:(id)state parentResponder:(id)responder { YTLFIRE("YTQueueController", "initWithAccountID:restorableQueueState:parentResponder:");
    id s = %orig;
    if (s) ytlNativeQueueControllerReady(s, @"queue controller latched (restorable)");
    return s;
}

// GATE 5 -- the paddle bug lives in %orig, and this is the only place to see it decide.
//
// advanceToNextWithAutoplay: reads _playlistPanel FIRST. Finding it nil it sets _autoplayOnLoad
// and returns, never reaching the line that would read the queue -- which is exactly why "add to
// queue" followed by the next paddle plays a recommendation instead. Signature confirmed against
// the binary (v32@0:8B16B20@24) rather than guessed; a wrong one here is a hook that never fires.
//
// Log the panel state and BOTH values that pick the branch, so a wrong outcome says which branch
// ran. "It played the wrong video" is not a finding; "panel=nil so it never consulted a queue of
// 3" is.
- (void)advanceToNextWithAutoplay:(BOOL)autoplay
      isPlaybackControllerInternalTransition:(BOOL)internal
                       unplayableVideoID:(id)unplayableVideoID {
#if YTL_LOG_FLOOR >= YTL_LVL_INFO
    if (ytlBool(@"nativeQueue")) {
        @try {
            id<YTLNativeQueueChain> me = (id<YTLNativeQueueChain>)self;
            id panel = [me respondsToSelector:@selector(playlistPanel)] ? [me playlistPanel] : nil;
            long next = [me respondsToSelector:@selector(nextNavigableVideoIndexWithAutoplay:)]
                      ? (long)[me nextNavigableVideoIndexWithAutoplay:autoplay] : -1;
            id items = [me respondsToSelector:@selector(queueItemsController)] ? [me queueItemsController] : nil;
            long cnt = [items respondsToSelector:@selector(count)]
                     ? (long)[(id<YTLNativeQueueChain>)items count] : -1;
            YTLLogI(YTLCatQueue, @"native-queue: GATE5 advanceToNext panel=%@ next=%ld count=%ld "
                                 @"autoplay=%d unplayable=%@ -> %@",
                    panel ? @"SET" : @"nil", next, cnt, autoplay,
                    unplayableVideoID ? @"yes" : @"no",
                    !panel ? @"BAILS to autoplay (never reads the queue)"
                           : (next >= 0 && cnt >= 0 && next < cnt ? @"plays queued item" : @"falls through to autoplay"));
        } @catch (NSException *e) {
            YTLLogW(YTLCatQueue, @"native-queue: GATE5 probe threw %@ -- %@", e.name, e.reason);
        }
    }
#endif
    %orig;
}
%end

%hook YTQueueItemsController
- (id)initWithQueueItems:(id)items { YTLFIRE("YTQueueItemsController", "initWithQueueItems:");
    id s = %orig;
    if (s) { ytlNativeQueueAdopt(s); }
    return s;
}
- (id)initWithQueueItems:(id)items omitUnplayableItems:(BOOL)omit { YTLFIRE("YTQueueItemsController", "initWithQueueItems:omitUnplayableItems:");
    id s = %orig;
    if (s) { ytlNativeQueueAdopt(s); }
    return s;
}
%end

%hook YTPlaylistPanelController
- (id)initWithAccountID:(id)accountID parentResponder:(id)responder { YTLFIRE("YTPlaylistPanelController", "initWithAccountID:parentResponder:");
    id s = %orig;
    if (s) ytlLatchPanel(s);
    return s;
}
- (id)initWithAccountID:(id)accountID parentResponder:(id)responder queueController:(id)controller { YTLFIRE("YTPlaylistPanelController", "initWithAccountID:parentResponder:queueController:");
    id s = %orig;
    if (s) ytlLatchPanel(s);
    return s;
}

// GATE 4 -- where the panel's contents are actually built, and from WHAT.
//
// %orig copies the queue controller's playlist panel and overwrites contentsArray from
// [queueController playbackQueueItems] via YouTube's own converter. So this one line separates
// three different bugs that all look like "no panel": never called (nothing upstream asked),
// returned nil (our seed didn't take), or returned a renderer with contents=0 while the queue has
// items (the conversion itself failed -- the only reading that would be evidence against F2).
- (id)fullPlaylistPanelRenderer { YTLFIRE("YTPlaylistPanelController", "fullPlaylistPanelRenderer");
    id r = %orig;
#if YTL_LOG_FLOOR >= YTL_LVL_INFO
    if (ytlBool(@"nativeQueue")) {
        @try {
            NSArray *arr = [r respondsToSelector:@selector(contentsArray)]
                         ? (NSArray *)[(id<YTLNativeQueueChain>)r contentsArray] : nil;
            YTLLogI(YTLCatQueue, @"native-queue: GATE4 fullPlaylistPanelRenderer -> %@ contents=%ld",
                    r ? NSStringFromClass([r class]) : @"nil",
                    [arr respondsToSelector:@selector(count)] ? (long)arr.count : -1);
        } @catch (NSException *e) {
            YTLLogW(YTLCatQueue, @"native-queue: GATE4 probe threw %@ -- %@", e.name, e.reason);
        }
    }
#endif
    return r;
}
%end

%hook YTMainAppControlsOverlayView
// Reveal + enable the native paddles (singletons hide them by default) so our queue is reachable.
- (void)setNextButtonHidden:(BOOL)hidden      { YTLFIRE("YTMainAppControlsOverlayView", "setNextButtonHidden:"); %orig(ytlQueuePaddlesActive() ? NO  : hidden);  }
- (void)setNextButtonEnabled:(BOOL)enabled    { YTLFIRE("YTMainAppControlsOverlayView", "setNextButtonEnabled:"); %orig(ytlQueuePaddlesActive() ? YES : enabled); }
- (void)setPreviousButtonHidden:(BOOL)hidden  { YTLFIRE("YTMainAppControlsOverlayView", "setPreviousButtonHidden:"); %orig(ytlQueuePaddlesActive() ? NO  : hidden);  }
- (void)setPreviousButtonEnabled:(BOOL)enabled{ YTLFIRE("YTMainAppControlsOverlayView", "setPreviousButtonEnabled:"); %orig(ytlQueuePaddlesActive() ? YES : enabled); }
// Next paddle -> play the next queued video; Previous paddle -> open the queue viewer. In a real
// playlist ytlQueuePaddlesActive is NO, so both fall through to YouTube's native navigation.
- (void)didPressNext:(id)next { YTLFIRE("YTMainAppControlsOverlayView", "didPressNext:");
    if (ytlQueuePaddlesActive()) {
        NSString *vid = [[YTLQueueManager shared] dequeue];
        YTLLogI(YTLCatQueue, @"next paddle: playing queued %@ (%lu left)",
                vid, (unsigned long)[YTLQueueManager shared].count);
        if (vid.length) { YTLQPATHV("paddle.played-queued", @"vid=%@", vid); gYTLQueueEngaged = YES; ytlQueueDumpState("paddle"); ytlPlayVideoID(vid, gYTLPlayer); return; }
    }
    // Warn, and only on an actual press: the user queued something and asked for the next one,
    // and we are about to play YouTube's pick instead. That is the feature failing to do what it
    // was told, which is exactly what Warn is for -- and it ships, so a report of "the queue
    // sometimes doesn't work" is answerable from the build the reporter already has.
    NSUInteger pending = [YTLQueueManager shared].count;
    if (pending)
    {
        YTLQPATHV("paddle.stood-down", @"pending=%lu", (unsigned long)pending);
        YTLLogW(YTLCatQueue, @"next paddle: %lu queued but the paddles are stood down (%@) "
                             @"-- playing YouTube's next instead",
                (unsigned long)pending, ytlQueuePaddleStandDownReason());
    } else {
        YTLQPATH("paddle.queue-empty");
        YTLLogD(YTLCatQueue, @"next paddle: queue empty, native navigation");
    }
    %orig;
}
- (void)didPressPrevious:(id)previous { YTLFIRE("YTMainAppControlsOverlayView", "didPressPrevious:");
    if (ytlQueuePaddlesActive()) {
        YTLLogI(YTLCatQueue, @"prev paddle: opening queue viewer");
        ytlPresentQueueViewer();
        return;
    }
    NSUInteger pending = [YTLQueueManager shared].count;
    if (pending)
        YTLLogW(YTLCatQueue, @"prev paddle: %lu queued but the paddles are stood down (%@)",
                (unsigned long)pending, ytlQueuePaddleStandDownReason());
    %orig;
}
%end

// Remove Dark Background in Overlay
%hook YTMainAppVideoPlayerOverlayView
- (void)setBackgroundVisible:(BOOL)arg1 isGradientBackground:(BOOL)arg2 { YTLFIRE("YTMainAppVideoPlayerOverlayView", "setBackgroundVisible:isGradientBackground:"); ytlBool(@"noDarkBg") ? %orig(NO, arg2) : %orig; }
%end

// No Endscreen Cards
%hook YTCreatorEndscreenView
- (void)setHidden:(BOOL)arg1 { YTLFIRE("YTCreatorEndscreenView", "setHidden:"); ytlBool(@"endScreenCards") ? %orig(YES) : %orig; }
%end

// Disable Fullscreen Actions
%hook YTFullscreenActionsView
- (BOOL)enabled { YTLFIRE("YTFullscreenActionsView", "enabled"); return ytlBool(@"noFullscreenActions") ? NO : YES; }
- (void)setEnabled:(BOOL)arg1 { YTLFIRE("YTFullscreenActionsView", "setEnabled:"); ytlBool(@"noFullscreenActions") ? %orig(NO) : %orig; }
%end

// Dont Show Related Videos on Finish
%hook YTFullscreenEngagementOverlayController
- (void)setRelatedVideosVisible:(BOOL)arg1 { YTLFIRE("YTFullscreenEngagementOverlayController", "setRelatedVideosVisible:"); ytlBool(@"noRelatedVids") ? %orig(NO) : %orig; }
%end

// Hide Paid Promotion Cards
%hook YTMainAppVideoPlayerOverlayViewController
// (Removed dead setPaidContentWithPlayerData: -- that selector moved to the inline-muted overlay
// class in 21.x; noPromotionCards is handled by the didInsertPlayerOverlay: identity check below.)
- (void)playerOverlayProvider:(YTPlayerOverlayProvider *)provider didInsertPlayerOverlay:(YTPlayerOverlay *)overlay { YTLFIRE("YTMainAppVideoPlayerOverlayViewController", "playerOverlayProvider:didInsertPlayerOverlay:");
    YTLLogT(YTLCatPlayer, @"TRACE overlay.insert  %@", [overlay overlayIdentifier]);
    if (ytlIsPaidContentOverlay([overlay overlayIdentifier]) && ytlBool(@"noPromotionCards")) return;
    %orig;
}
%end

%hook YTInlineMutedPlaybackPlayerOverlayViewController
- (void)setPaidContentWithPlayerData:(id)data { YTLFIRE("YTInlineMutedPlaybackPlayerOverlayViewController", "setPaidContentWithPlayerData:"); if (!ytlBool(@"noPromotionCards")) %orig; }
%end

%hook YTInlinePlayerBarContainerView
- (void)setPlayerBarAlpha:(CGFloat)alpha { YTLFIRE("YTInlinePlayerBarContainerView", "setPlayerBarAlpha:"); ytlBool(@"persistentProgressBar") ? %orig(1.0) : %orig; }
%end

// Remove Watermarks
%hook YTAnnotationsViewController
- (void)loadFeaturedChannelWatermark { YTLFIRE("YTAnnotationsViewController", "loadFeaturedChannelWatermark"); if (!ytlBool(@"noWatermarks")) %orig; }
%end

%hook YTMainAppVideoPlayerOverlayView
- (BOOL)isWatermarkEnabled { YTLFIRE("YTMainAppVideoPlayerOverlayView", "isWatermarkEnabled"); return ytlBool(@"noWatermarks") ? NO : %orig; }
%end

// Forcibly Enable Miniplayer
// YT 21.x switched to a floating miniplayer (YTWatchMiniBarViewController -> ...FloatingMiniplayerViewController).
%hook YTWatchFloatingMiniplayerViewController
- (void)updateMiniBarPlayerStateFromRenderer { YTLFIRE("YTWatchFloatingMiniplayerViewController", "updateMiniBarPlayerStateFromRenderer"); if (!ytlBool(@"miniplayer")) %orig; }
%end

// Portrait Fullscreen
%hook YTWatchViewController
// Latch point for the mini-bar reveal. This is the right hook rather than a lifecycle one
// because YouTube only calls -showPlaylistMiniBar from inside this method: being here at all
// means _playlistPanelController is populated and shouldShowPlaylist is answerable. A viewDidLoad
// latch would hand us a controller whose panel is still nil.
- (void)updateWithWatchNextResponse:(id)response { YTLFIRE("YTWatchViewController", "updateWithWatchNextResponse:");
    %orig;
    BOOL first = (gYTLWatchVC == nil);
    gYTLWatchVC = self;
    YTLLogD(YTLCatQueue, @"minibar: watch controller latched (%@)", NSStringFromClass([self class]));
    // A fresh watch latches us here, which can be AFTER the queue flush has already rebuilt the
    // panel -- and the install needs this controller to re-register with the engagement-panel
    // container. Without this, the install that ran during the flush logged "cannot re-register
    // (watchVC=nil)" and the FAB opened nothing.
    if (first || ytlBool(@"nativeQueue")) {
        ytlNativeQueueEnsurePanelVisible();
        ytlNativeQueueRevealMiniBar();
    }
}
- (unsigned long long)allowedFullScreenOrientations { YTLFIRE("YTWatchViewController", "allowedFullScreenOrientations"); return ytlBool(@"portraitFullscreen") ? UIInterfaceOrientationMaskAllButUpsideDown : %orig; }
%end

// Disable Autoplay
%hook YTPlaybackConfig
- (void)setStartPlayback:(BOOL)arg1 { YTLFIRE("YTPlaybackConfig", "setStartPlayback:"); ytlBool(@"disableAutoplay") ? %orig(NO) : %orig; }
%end

// Skip Content Warning (https://github.com/qnblackcat/uYouPlus/blob/main/uYouPlus.xm#L452-L454)
%hook YTPlayabilityResolutionUserActionUIControllerImpl
- (void)showConfirmAlert { YTLFIRE("YTPlayabilityResolutionUserActionUIControllerImpl", "showConfirmAlert"); ytlBool(@"noContentWarning") ? [self confirmAlertDidPressConfirm] : %orig; }
%end

// Classic Video Quality (https://github.com/PoomSmart/YTClassicVideoQuality)
%hook YTVideoQualitySwitchControllerFactoryImpl
- (id)videoQualitySwitchControllerWithParentResponder:(id)responder { YTLFIRE("YTVideoQualitySwitchControllerFactoryImpl", "videoQualitySwitchControllerWithParentResponder:");
    Class originalClass = %c(YTVideoQualitySwitchOriginalController);
    return ytlBool(@"classicQuality") && originalClass ? [[originalClass alloc] initWithParentResponder:responder] : %orig;
}
%end

// Extra Speed Options
%hook YTVarispeedSwitchControllerImpl
- (void)setDelegate:(id)arg1 { YTLFIRE("YTVarispeedSwitchControllerImpl", "setDelegate:");
    NSMutableArray *optionsCopy = [ytlSafeValueForKey(self, @"_options", @"extraSpeedOptions", YTL_SITE) mutableCopy];
    NSArray *speedOptions = @[@"2.5", @"3", @"3.5", @"4", @"5"];

    for (NSString *title in speedOptions) {
        float rate = [title floatValue];
        YTVarispeedSwitchControllerOption *option = [[%c(YTVarispeedSwitchControllerOption) alloc] initWithTitle:title rate:rate];
        [optionsCopy addObject:option];
    }

    if (ytlBool(@"extraSpeedOptions")) ytlSafeSetValue(self, [optionsCopy copy], @"_options", @"extraSpeedOptions", YTL_SITE);

    return %orig;
}
%end

// Temprorary Fix For 'Classic Video Quality' and 'Extra Speed Options'
// REMOVED: the YTVersionUtils +appVersion spoof (reported "18.18.2" whenever `classicQuality`
// or `extraSpeedOptions` was on), plus the YTSettingsCell hook that existed only to hide the fake
// string again in Settings.
//
// That spoof SOFT-BRICKED THE APP. The version it returns feeds the InnerTube client context, so
// the server saw an 18.18.2 client and answered with the upgrade killswitch -- "Update available"
// for classicQuality, a modal "Update Required / You must update to continue" for
// extraSpeedOptions. No feed, no playback, and no way back from inside the app (the modal only
// offers Quit), so recovering meant a reinstall.
//
// It was also redundant by this point: both features are implemented directly and check nothing
// about the version -- classicQuality constructs YTVideoQualitySwitchOriginalController itself in
// the YTVideoQualitySwitchControllerFactoryImpl hook above, and extraSpeedOptions appends to
// `_options` in the YTVarispeedSwitchControllerImpl hook. The spoof was a leftover from when the
// old quality sheet was selected by version alone.
//
// Lesson: never spoof a value YouTube sends to the server to unlock a CLIENT-side code path.

// Disable Snap To Chapter (https://github.com/qnblackcat/uYouPlus/blob/main/uYouPlus.xm#L457-464)
// YT 21.x moved the player bar to YTModularPlayerBarController; instead of the old
// didMoveToWindow-on-the-view trick, just force the setter off (more robust anyway).
%hook YTModularPlayerBarController
- (void)setEnableSnapToChapter:(BOOL)arg1 { YTLFIRE("YTModularPlayerBarController", "setEnableSnapToChapter:"); %orig(ytlBool(@"dontSnapToChapter") ? NO : arg1); }
%end

// Red Progress Bar and Gray Buffer Progress
%hook YTInlinePlayerBarContainerView
- (id)quietProgressBarColor { YTLFIRE("YTInlinePlayerBarContainerView", "quietProgressBarColor"); return ytlBool(@"redProgressBar") ? [UIColor redColor] : %orig; }
%end

// YT 21.x: buffer color moved to YTPlayerBarSegmentView. (Also always call %orig now --
// the old hook skipped it entirely when redProgressBar was off, leaving the buffer uncolored.)
%hook YTPlayerBarSegmentView
- (void)setBufferedProgressBarColor:(id)arg1 { YTLFIRE("YTPlayerBarSegmentView", "setBufferedProgressBarColor:"); %orig(ytlBool(@"redProgressBar") ? [UIColor colorWithRed:0.65 green:0.65 blue:0.65 alpha:0.60] : arg1); }
%end

// Disable Hints

%hook YTUserDefaults
- (BOOL)areHintsDisabled { YTLFIRE("YTUserDefaults", "areHintsDisabled"); return ytlBool(@"noHints") ? YES : NO; }
- (void)setHintsDisabled:(BOOL)arg1 { YTLFIRE("YTUserDefaults", "setHintsDisabled:"); ytlBool(@"noHints") ? %orig(YES) : %orig; }
%end

// ============================================================================
// PLAYBACK AUTOMATION
//   video end-time label, auto-skip shorts, auto quality/speed/fullscreen,
//   shorts->regular, caption handling, copy-timestamped-link
// ============================================================================

void addEndTime(YTPlayerViewController *self, YTSingleVideoController *video, YTSingleVideoTime *time) {
    if (!ytlBool(@"videoEndTime")) return;

    // playbackRate/totalMediaTime are OUR forward declarations (see YTLite.h) -- they compile
    // against every YouTube build but only EXIST on some. YT 21.36.x dropped playbackRate, and
    // this runs on every playback tick, so an unguarded read aborted the app the moment a video
    // started: -[... playbackRate]: unrecognized selector. A missing rate just means "assume 1x";
    // without a duration there is no end time to show at all, so bail.
    if (!ytlSafeResponds(video, @selector(totalMediaTime), @"videoEndTime", YTL_SITE)) return;

    CGFloat rate = 1.0;
    if (ytlSafeResponds(video, @selector(playbackRate), @"videoEndTime", YTL_SITE) && video.playbackRate != 0)
        rate = video.playbackRate;

    NSTimeInterval remainingTime = (lround(video.totalMediaTime) - lround(time.time)) / rate;

    NSDate *estimatedEndTime = [NSDate dateWithTimeIntervalSinceNow:remainingTime];

    NSDateFormatter *dateFormatter = [[NSDateFormatter alloc] init];
    [dateFormatter setLocale:[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"]];
    [dateFormatter setDateFormat:ytlBool(@"24hrFormat") ? @"HH:mm" : @"h:mm a"];

    NSString *formattedEndTime = [dateFormatter stringFromDate:estimatedEndTime];

    YTPlayerView *playerView = (YTPlayerView *)self.view;
    if (![playerView.overlayView isKindOfClass:%c(YTMainAppVideoPlayerOverlayView)]) return;

    YTMainAppVideoPlayerOverlayView *overlay = (YTMainAppVideoPlayerOverlayView*)playerView.overlayView;
    YTLabel *durationLabel = overlay.playerBar.durationLabel;
    overlay.playerBar.endTimeString = formattedEndTime;

    if (![durationLabel.text containsString:formattedEndTime]) {
        durationLabel.text = [durationLabel.text stringByAppendingString:[NSString stringWithFormat:@" • %@", formattedEndTime]];
        [durationLabel sizeToFit];
    }
}

void autoSkipShorts(YTPlayerViewController *self, YTSingleVideoController *video, YTSingleVideoTime *time) {
    if (!ytlBool(@"autoSkipShorts")) return;

    if (!ytlSafeResponds(video, @selector(totalMediaTime), @"autoSkipShorts", YTL_SITE)) return;

    if (floor(time.time) >= floor(video.totalMediaTime)) {
        if ([self.parentViewController isKindOfClass:%c(YTShortsPlayerViewController)]) {
            YTShortsPlayerViewController *shortsVC = (YTShortsPlayerViewController *)self.parentViewController;

            if ([shortsVC respondsToSelector:@selector(reelContentViewRequestsAdvanceToNextVideo:)]) {
                [shortsVC performSelector:@selector(reelContentViewRequestsAdvanceToNextVideo:)];
            }
        }
    }
}

%hook YTPlayerViewController
// YT 21.x removed loadWithPlayerTransition:playbackConfig: from this class, so our old hook there
// silently died -- gYTLPlayer never got set (breaking the queue's "is anything playing?" check)
// and the per-video auto-* features below stopped running. This callback is the live replacement:
// it fires when a new content video becomes active. Repeat calls for the same video are ignored.
- (void)playbackController:(id)arg1 didActivateNewPlaybackWithContentVideo:(id)arg2 { YTLFIRE("YTPlayerViewController", "playbackController:didActivateNewPlaybackWithContentVideo:");
    %orig;

    gYTLPlayer = self; // latch the live player so the queue knows a video is open
    NSString *vid = self.contentVideoID;
    YTLLogD(YTLCatQueue, @"activate: self=%p vid=%@ expecting=%d inline=%d", self, vid,
            gYTLExpectingQueueLoad,
            [self respondsToSelector:@selector(isInlinePlaybackActive)]
                ? [(id<YTLNativeQueueChain>)self isInlinePlaybackActive] : -1);
    if ([vid isEqualToString:gYTLLastActiveVID]) return; // same video re-activating -- nothing to do
    gYTLLastActiveVID = [vid copy];

    // A new video is playing, so the panel's highlight and the queue's index are both stale RIGHT
    // NOW. Rebuilding here rather than only at watch setup is what makes "play next" move the
    // list: the device report was "playing next doesn't update the list", and the reason is that
    // nothing refreshed it at the moment the video changed -- watch setup had already run, with
    // the old video still current.
    if (ytlBool(@"nativeQueue")) ytlNativeQueueEnsurePanelVisible();

    // Engage the queue only for videos WE started from it; any other new video (the user opened
    // something else) disengages, so a stale queue can't hijack unrelated playback.
    if (gYTLExpectingQueueLoad) { gYTLExpectingQueueLoad = NO; gYTLQueueEngaged = YES; }
    else gYTLQueueEngaged = NO;

    if (ytlInt(@"wiFiQualityIndex") != 0 || ytlInt(@"cellQualityIndex") != 0) ytlSafePerform(self, @selector(autoQuality), 1.0, @"wiFiQualityIndex/cellQualityIndex", YTL_SITE);
    if (ytlBool(@"autoFullscreen")) ytlSafePerform(self, @selector(autoFullscreen), 0.75, @"autoFullscreen", YTL_SITE);
    if (ytlBool(@"shortsToRegular")) ytlSafePerform(self, @selector(shortsToRegular), 0.75, @"shortsToRegular", YTL_SITE);
    if (ytlInt(@"autoSpeedIndex") != 3) ytlSafePerform(self, @selector(setAutoSpeed), 0.75, @"autoSpeedIndex", YTL_SITE);
    if (ytlBool(@"disableAutoCaptions")) ytlSafePerform(self, @selector(turnOffCaptions), 1.0, @"disableAutoCaptions", YTL_SITE);
}

// This is what makes the queue a QUEUE: the player tells us a video finished, and
// if we've got something lined up, we play it. Note it fires no matter what the
// autoplay toggle says -- a queue you built by hand should drain even with autoplay off.
- (void)playbackControllerDidFinishPlayback:(id)arg1 { YTLFIRE("YTPlayerViewController", "playbackControllerDidFinishPlayback:");
    %orig;
    YTLLogD(YTLCatQueue, @"finish: engaged=%d count=%lu", gYTLQueueEngaged, (unsigned long)[YTLQueueManager shared].count);
    // Only advance while the session is engaged with the queue (see gYTLQueueEngaged) -- so
    // exiting mid-queue and later finishing an unrelated video doesn't get hijacked.
    if (!ytlBool(@"enableQueue") || !gYTLQueueEngaged || ![YTLQueueManager shared].count) return;
    NSString *next = [[YTLQueueManager shared] dequeue];
    // Hand ytlPlayVideoID the player VC as the responder -- it's alive and in the chain
    // even when we're backgrounded, which is what lets the queue keep going with the screen off.
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_main_queue(), ^{ ytlPlayVideoID(next, ws); });
}

%new
- (void)autoFullscreen {
    YTWatchController *watchController = ytlSafeValueForKey(self, @"_UIDelegate", @"autoFullscreen", YTL_SITE);
    [watchController showFullScreen];
}

%new
- (void)shortsToRegular {
    if (self.contentVideoID != nil && [self.parentViewController isKindOfClass:NSClassFromString(@"YTShortsPlayerViewController")]) {
        NSString *vidLink = [NSString stringWithFormat:@"vnd.youtube://%@", self.contentVideoID];
        if ([[UIApplication sharedApplication] canOpenURL:[NSURL URLWithString:vidLink]]) {
            [[UIApplication sharedApplication] openURL:[NSURL URLWithString:vidLink] options:@{} completionHandler:nil];
        }
    }
}

%new
- (void)turnOffCaptions {
    // -setActiveCaptionTrack: is NOT on YTPlayerViewController. class-dump puts it on the player
    // OVERLAY controllers (YTMainAppVideoPlayerOverlayViewController and friends), so sending it
    // to `self` here was an unrecognized selector waiting to abort the moment anyone switched
    // disableAutoCaptions on. Go through the overlay, exactly as setAutoSpeed above does.
    if (![self.view.superview isKindOfClass:NSClassFromString(@"YTWatchView")]) return;
    if (![self.activeVideoPlayerOverlay isKindOfClass:NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController")]) return;

    YTMainAppVideoPlayerOverlayViewController *overlayVC =
        (YTMainAppVideoPlayerOverlayViewController *)self.activeVideoPlayerOverlay;
    if (ytlSafeResponds(overlayVC, @selector(setActiveCaptionTrack:), @"disableAutoCaptions", YTL_SITE))
        [overlayVC setActiveCaptionTrack:nil];
}

%new
- (void)setAutoSpeed {
    if ([self.activeVideoPlayerOverlay isKindOfClass:NSClassFromString(@"YTMainAppVideoPlayerOverlayViewController")]
        && [self.view.superview isKindOfClass:NSClassFromString(@"YTWatchView")]) {
        YTMainAppVideoPlayerOverlayViewController *overlayVC = (YTMainAppVideoPlayerOverlayViewController *)self.activeVideoPlayerOverlay;

        NSArray *speedLabels = @[@0.25, @0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0, @3.0, @4.0, @5.0];
        [overlayVC setPlaybackRate:[speedLabels[ytlClampIndex(ytlInt(@"autoSpeedIndex"), speedLabels.count)] floatValue]];
    }
}

%new
- (void)autoQuality {
    if (![self.view.superview isKindOfClass:NSClassFromString(@"YTWatchView")]) {
        return;
    }

    NetworkStatus status = [[Reachability reachabilityForInternetConnection] currentReachabilityStatus];
    NSInteger kQualityIndex = status == ReachableViaWiFi ? ytlInt(@"wiFiQualityIndex") : ytlInt(@"cellQualityIndex");

    NSString *bestQualityLabel = nil;
    int highestResolution = 0;
    for (MLFormat *format in self.activeVideo.selectableVideoFormats) {
        int reso = format.singleDimensionResolution;
        if (reso > highestResolution) {
            highestResolution = reso;
            bestQualityLabel = format.qualityLabel;
        }
    }

    // No formats yet -> bestQualityLabel is nil, and a nil in an @[] literal throws
    // NSInvalidArgumentException. This runs from a delayed perform a second after playback
    // starts, so the abort lands with none of our frames on the stack and reads as "the quality
    // toggle crashes the app". Empty selectableVideoFormats is normal: audio-only, DRM, or the
    // player simply not populated yet. There is nothing to constrain in that case -- bail.
    if (!bestQualityLabel) return;

    NSArray *qualityLabels = @[@"Default", bestQualityLabel, @"2160p60", @"2160p", @"1440p60", @"1440p", @"1080p60", @"1080p", @"720p60", @"720p", @"480p", @"360p"];
    NSString *qualityLabel = qualityLabels[ytlClampIndex(kQualityIndex, qualityLabels.count)];

    if (![qualityLabel isEqualToString:bestQualityLabel]) {
        BOOL exactMatch = NO;
        NSString *closestQualityLabel = qualityLabel;

        for (MLFormat *format in self.activeVideo.selectableVideoFormats) {
            if ([format.qualityLabel isEqualToString:qualityLabel]) {
                exactMatch = YES;
                break;
            }
        }

        if (!exactMatch) {
            // AUDIT: this used to split every format's qualityLabel on "p" to recover a number,
            // and re-split the target label once per iteration. MLFormat carries `height` as an
            // int -- the value the label is *rendered from*. Parsing the rendering to recover the
            // value is the keyhole habit; ask for the value.
            //
            // It also fixes two real defects. The old loop skipped any format whose label did not
            // split into exactly two pieces, so anything YouTube labels differently (a localised
            // string, "Auto", a bare "1080") silently dropped out of the candidate set. And
            // labs() on NSInteger is the wrong width -- it takes long, which is fine on arm64 but
            // is the sort of thing that is only accidentally correct.
            NSInteger targetHeight = [qualityLabel integerValue];   // "1080p60" -> 1080
            NSInteger bestQualityDifference = NSIntegerMax;

            for (MLFormat *format in self.activeVideo.selectableVideoFormats) {
                NSInteger formatHeight = [format respondsToSelector:@selector(height)]
                                       ? (NSInteger)format.height
                                       : [format.qualityLabel integerValue];   // belt: pre-21.x
                if (formatHeight <= 0) continue;
                NSInteger difference = ABS(formatHeight - targetHeight);
                if (difference < bestQualityDifference) {
                    bestQualityDifference = difference;
                    closestQualityLabel = format.qualityLabel;
                }
            }

            YTLLogD(YTLCatPlayer, @"quality: wanted %@ (%ld) -> closest %@",
                    qualityLabel, (long)targetHeight, closestQualityLabel);
            qualityLabel = closestQualityLabel;
        }
    }

    MLQuickMenuVideoQualitySettingFormatConstraint *fc = [[%c(MLQuickMenuVideoQualitySettingFormatConstraint) alloc] init];
    if ([fc respondsToSelector:@selector(initWithVideoQualitySetting:formatSelectionReason:qualityLabel:)]) {
        [self.activeVideo setVideoFormatConstraint:[fc initWithVideoQualitySetting:3 formatSelectionReason:2 qualityLabel:qualityLabel]];
    }
}

// (Removed the dead singleVideo:currentVideoTimeDidChange: twin -- 21.x renamed the observer to
// potentiallyMutatedSingleVideo:...; the live hook below already drives end-time + auto-skip.)
- (void)potentiallyMutatedSingleVideo:(YTSingleVideoController *)video currentVideoTimeDidChange:(YTSingleVideoTime *)time { YTLFIRE("YTPlayerViewController", "potentiallyMutatedSingleVideo:currentVideoTimeDidChange:");
    %orig;

    addEndTime(self, video, time);
    autoSkipShorts(self, video, time);
}
%end

%hook YTInlinePlayerBarContainerView
%property (nonatomic, strong) NSString *endTimeString;
- (void)setPeekableViewVisible:(BOOL)visible { YTLFIRE("YTInlinePlayerBarContainerView", "setPeekableViewVisible:");
    %orig;

    if (!ytlBool(@"videoEndTime")) return;

    if (self.endTimeString && ![self.durationLabel.text containsString:self.endTimeString]) {
        self.durationLabel.text = [self.durationLabel.text stringByAppendingString:[NSString stringWithFormat:@" • %@", self.endTimeString]];
        [self.durationLabel sizeToFit];
    }
}
%end

// Exit Fullscreen on Finish
%hook YTWatchFlowController
- (BOOL)shouldExitFullScreenOnFinish { YTLFIRE("YTWatchFlowController", "shouldExitFullScreenOnFinish"); return ytlBool(@"exitFullscreen") ? YES : NO; }
%end

%hook YTMainAppVideoPlayerOverlayViewController
// Disable Double Tap To Seek
- (BOOL)allowDoubleTapToSeekGestureRecognizer { YTLFIRE("YTMainAppVideoPlayerOverlayViewController", "allowDoubleTapToSeekGestureRecognizer"); return ytlBool(@"noDoubleTapToSeek") ? NO : %orig; }

// Disable Two Finger Double Tap
- (BOOL)allowTwoFingerDoubleTapGestureRecognizer { YTLFIRE("YTMainAppVideoPlayerOverlayViewController", "allowTwoFingerDoubleTapGestureRecognizer"); return ytlBool(@"noTwoFingerSnapToChapter") ? NO : %orig; }

// Copy Timestamped Link by Pressing On Pause
- (void)didPressPause:(id)arg1 { YTLFIRE("YTMainAppVideoPlayerOverlayViewController", "didPressPause:");
    %orig;

    if (ytlBool(@"copyWithTimestamp")) {
        NSInteger mediaTimeInteger = (NSInteger)self.mediaTime;
        NSString *currentTimeLink = [NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@&t=%lds", self.videoID, mediaTimeInteger];

        UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
        pasteboard.string = currentTimeLink;
    }
}
%end

// ============================================================================
// MISC UI FIXES & MENU / PLAYER-BUTTON REMOVAL
//   label fitting, playlist minibar, menu-action removal, under-player buttons
// ============================================================================

// Fit 'Play All' Buttons Text For Localizations
%hook YTQTMButton
- (UILabel *)titleLabel { YTLFIRE("YTQTMButton", "titleLabel");
    UILabel *label = %orig;

    if (ytlIsPlayAllButton(self.accessibilityIdentifier)) {
        label.adjustsFontSizeToFitWidth = YES;
    }

    return label;
}
%end

// Fit Shorts Button Labels For Localizations
// REMOVED (21.36.6): the YTReelPlayerButton class is gone; YTReelPlayerPivotButton below is the
// replacement and carries the identical body. The @interface stays in YTLite.h because the Pivot
// class is declared as its compile-time subclass.

// Same fix for 21.36.x, which renamed the class YTReelPlayerButton -> YTReelPlayerPivotButton.
// Dual-hook: whichever class is absent on a given build no-ops at %init (objc_getClass -> nil).
// Keep this body in sync with the one above. (21.25/21.31 = YTReelPlayerButton,
// 21.36+ = YTReelPlayerPivotButton.)
%hook YTReelPlayerPivotButton
- (UILabel *)titleLabel { YTLFIRE("YTReelPlayerPivotButton", "titleLabel");
    UILabel *label = %orig;
    label.adjustsFontSizeToFitWidth = YES;

    return label;
}
%end

// Fix Playlist Mini-bar Height For Small Screens
%hook YTPlaylistMiniBarView
- (void)setFrame:(CGRect)frame { YTLFIRE("YTPlaylistMiniBarView", "setFrame:");
    if (frame.size.height < 54.0) frame.size.height = 54.0;
    %orig(frame);
}
%end

// -- MENU ITEM VISIBILITY: kill YouTube's own (upsell) queue rows -------------
//
// Why this exists: with enableQueue on we APPEND our own working "Add to queue" / "View queue"
// rows to the very same sheet (see ytlInjectQueueActions). YouTube's native queue rows are the
// PREMIUM UPSELL ones -- for a non-Premium account the server ships them with an upsell command
// inside a generic YTICommand, so tapping one gets you a sales pitch, not a queue (AGENTS.md §6).
// Leave both in and the menu shows two identically-titled rows, one of which lies. Suppress theirs.
//
// Matched on ICON TYPE, never on title: titles are localised and the server rewords them freely.
//
// The three menu-item renderers (service / conditional-service / navigation) are separate
// GPBMessage subclasses that merely HAPPEN to share `icon` and `text`. The old hook typed its
// argument as YTIMenuConditionalServiceItemRenderer and read .icon straight off it, which works
// only by that coincidence; ask the object instead so a renderer we did not anticipate degrades
// to "no icon" rather than messaging a selector it does not have.
static int ytlMenuIconType(id renderer) {
    if (![renderer respondsToSelector:@selector(icon)]) return -1;
    YTIIcon *icon = [(YTIMenuServiceItemRenderer *)renderer icon];
    if (![icon respondsToSelector:@selector(iconType)]) return -1;
    return (int)icon.iconType;
}

// Only ever called from inside YTLDBG, which compiles to nothing in release -- hence the explicit
// unused attribute, or -Werror,-Wunused-function fails the release build.
__attribute__((unused)) static NSString *ytlMenuItemText(id renderer) {
    if (![renderer respondsToSelector:@selector(text)]) return nil;
    YTIFormattedString *s = [(YTIMenuServiceItemRenderer *)renderer text];
    return [s respondsToSelector:@selector(stringWithFormattingRemoved)] ? [s stringWithFormattingRemoved] : nil;
}

// Dump EVERY row of a menu, whatever renderer type it is.
//
// The per-item visibility logs below only see items that actually reach a visibility callback, and
// they see them one at a time with no grouping. This prints the whole menu in one block at build
// time, which is what you want when hunting an icon number: open the ⋯ menu once, read one block.
//
// Menu rows arrive wrapped in YTIMenuItemSupportedRenderers, a protobuf ONEOF with ten cases
// (service / navigation / conditional-service / conditional-navigation / toggle-service /
// placeholder / element / three unplugged). Two traps:
//
//   1. PoomSmart's YTIMenuItemSupportedRenderers.h declares only three of the ten and NONE of the
//      has-flags, so this reads by KVC rather than by property. No header edit, and a case that
//      disappears next version degrades to a skipped row instead of a compile error.
//   2. Reading a GPB oneof field that is NOT the set case returns a DEFAULT-CONSTRUCTED EMPTY
//      message, not nil -- so "first non-nil sub-renderer wins" silently picks the wrong case and
//      reports iconType 0 for everything. The has-flag is the only honest discriminator.
//
// Rows whose icon we cannot read (elementRenderer is EML, not a typed item) still print, with a
// truncated protobuf description, so nothing in the menu is invisible to the trace.
// Capitalised oneof case names: "has%@" and the lowercase-first value key derive from these.
static NSArray<NSString *> *ytlMenuItemCases(void) {
    return @[@"MenuServiceItemRenderer", @"MenuNavigationItemRenderer",
             @"MenuConditionalServiceItemRenderer", @"MenuConditionalNavigationItemRenderer",
             @"ToggleMenuServiceItemRenderer", @"MenuPlaceholderItemRenderer", @"ElementRenderer"];
}

// Pull the set oneof case out of a YTIMenuItemSupportedRenderers wrapper. See ytlDumpMenuRenderers
// for the two traps this exists to dodge (partial header, and empty-message-not-nil oneof reads).
static id ytlUnwrapMenuItem(id wrapper, NSString **matchedOut) {
    for (NSString *c in ytlMenuItemCases()) {
        NSNumber *has = ytlSafeValueForKey(wrapper, [NSString stringWithFormat:@"has%@", c],
                                           @"replaceNativeQueue", YTL_SITE);
        if (![has boolValue]) continue;
        NSString *key = [[[c substringToIndex:1] lowercaseString] stringByAppendingString:[c substringFromIndex:1]];
        if (matchedOut) *matchedOut = c;
        return ytlSafeValueForKey(wrapper, key, @"replaceNativeQueue", YTL_SITE);
    }
    return nil;
}

static void ytlDumpMenuRenderers(id renderers) {
#if defined(YTL_POST_DEBUG)
    if (![renderers isKindOfClass:[NSArray class]]) return;
    YTLLogT(YTLCatMenu, @"menu-dump: ---- %lu row(s) ----", (unsigned long)[renderers count]);
    NSUInteger i = 0;
    for (id wrapper in renderers) {
        NSString *matched = nil;
        id item = ytlUnwrapMenuItem(wrapper, &matched);
        int icon = ytlMenuIconType(item);
        if (icon >= 0) {
            YTLLogT(YTLCatMenu, @"menu-dump: [%lu] icon=%d text=%@ case=%@", (unsigned long)i, icon,
                   ytlMenuItemText(item), matched);
        } else {
            // No readable icon: say so and show the raw protobuf so the row is still identifiable.
            NSString *d = [(item ?: wrapper) description];
            if (d.length > 400) d = [[d substringToIndex:400] stringByAppendingString:@"…"];
            YTLLogT(YTLCatMenu, @"menu-dump: [%lu] icon=?  case=%@ raw=%@", (unsigned long)i, matched ?: @"(unknown)", d);
        }
        i++;
    }
#else
    (void)renderers;
#endif
}

// The icon types belonging to YouTube's native queue rows, read off the device (menu-dump trace,
// YouTube 21.36.6, 2026-12-08). Only 251 is documented -- YTIcon.h is a 123-line hand-curated
// subset, and the binary carries the enum as a bare int with its value names stripped, so a
// strings sweep for ADD_TO_QUEUE / QUEUE_LAST finds nothing. 63 and 895 exist ONLY because the
// trace printed them; do not "tidy" them into a guess, and re-run the trace if a YouTube update
// makes the rows reappear.
//
//   251  Play next in queue   (YT_QUEUE_PLAY_NEXT -- the one name YTIcon.h has)
//    63  Play last in queue
//   895  Play last in queue   <- SAME LABEL, DIFFERENT ICON
//
// That last pair is the trap. YouTube ships the same logical row MORE THAN ONCE as competing
// YTIMenuConditionalServiceItemRenderer variants and lets the visibility handler pick one, so a
// 13-renderer menu renders as 9 rows. "Play on different device" does it too (242 twice, same
// icon); "Play last in queue" does it with two DIFFERENT icon numbers. Match only one and the row
// still shows up roughly half the time, which reads as "the fix is flaky" rather than "incomplete".
//
// Verified against the same trace: no icon number in the menu carries two different labels, so
// matching on these three cannot eat an unrelated row. All three arrive as conditional-service
// renderers, i.e. on shouldShowServiceItemRenderer:; the navigation hook never sees them and is
// kept for the trace.
static const int kYTLNativeQueueIcons[] = { YT_QUEUE_PLAY_NEXT, 63, 895 };

// Survival of each CONDITIONAL renderer, in callback order, for the current menu. Written by the
// visibility hooks, reset before %orig in actionsForRenderers:, replayed by ytlQueueRowInsertIndex.
// Nil outside a menu build, where -addObject: is a harmless no-op that trips the desync guard.
static NSMutableArray<NSNumber *> *gYTLMenuVisibility;

static BOOL ytlIsNativeQueueRow(id renderer) {
    int icon = ytlMenuIconType(renderer);
    if (icon < 0) return NO;
    for (size_t i = 0; i < sizeof(kYTLNativeQueueIcons) / sizeof(kYTLNativeQueueIcons[0]); i++)
        if (icon == kYTLNativeQueueIcons[i]) return YES;
    return NO;
}

// Suppress only when OUR queue is actually there to replace it -- hiding YouTube's row while
// enableQueue is off would just delete a menu entry and give nothing back.
// Native icon images, lifted from the very rows we are about to hide.
//
// Guessing asset names did NOT work: ytlMenuIcon fell through every candidate
// ("ic_queue_play_next", "ic_add_to_queue", "youtube_outline/list_queue_24pt", ...) to an SF
// symbol, which is exactly why our rows looked foreign next to YouTube's. The names exist as
// strings in the binary but are not what YTImageNamed resolves.
//
// So stop guessing: YTIIcon renders its own image, so ask the renderer we are suppressing. The
// result is pixel-identical to what YouTube would have drawn, needs no asset name, and cannot
// drift when the asset catalogue is reorganised.
//
// Ordering works out for free: the visibility callbacks run INSIDE %orig of actionsForRenderers:,
// and we inject AFTER %orig returns -- so the cache is warm for the very menu being built. Worst
// case (an icon we never saw suppressed) falls back to the old name/SF path.
static NSMutableDictionary<NSNumber *, UIImage *> *gYTLNativeQueueIcons;
static BOOL ytlIsNativeQueueRow(id renderer);

// Call this for EVERY native queue row we are shown, whichever way the row is then handled.
//
// It used to be called from inside ytlSuppressNativeQueueRow -- after that function's early
// return for adoptNativeQueueRows. So with adoption on (the default path) the cache stayed empty
// forever, ytlQueueRowIcon fell through to ytlMenuIcon, every asset-name candidate missed, and
// our rows drew the SF-symbol fallback. Reported from the device as "some kind of computer"
// sitting where YouTube's queue glyph should be.
//
// The lesson is the one the comment above already argued and the code then undid: the icon is
// not ours to guess, it is the renderer's to render. Taking it must not be conditional on what
// we decide about the row, because those are two unrelated questions.
static void ytlCacheNativeQueueIcon(id renderer) {
    if (!ytlIsNativeQueueRow(renderer)) return;     // keep it cheap: only the rows we redraw
    int type = ytlMenuIconType(renderer);
    if (type < 0) return;
    if (!gYTLNativeQueueIcons) gYTLNativeQueueIcons = [NSMutableDictionary dictionary];
    if (gYTLNativeQueueIcons[@(type)]) return;                  // first capture wins; images are stable
    if (![renderer respondsToSelector:@selector(icon)]) return;
    YTIIcon *icon = [(YTIMenuServiceItemRenderer *)renderer icon];
    UIImage *img = nil;
    if ([icon respondsToSelector:@selector(iconImageWithSelected:)]) img = [icon iconImageWithSelected:NO];
    if (!img && [icon respondsToSelector:@selector(iconImageWithColor:)]) img = [icon iconImageWithColor:UIColor.labelColor];
    if (!img) { YTLLogW(YTLCatMenu, @"queue-icon: type=%d rendered NO image", type); return; }
    gYTLNativeQueueIcons[@(type)] = img;
    YTLLogD(YTLCatMenu, @"queue-icon: cached type=%d size=%@", type, NSStringFromCGSize(img.size));
}

// Native image for one of our rows, falling back to the old name/SF path. "Play last" is passed
// BOTH of its icon types (63 and 895) because which one the server sent varies per menu.
static UIImage *ytlQueueRowIcon(NSArray<NSNumber *> *preferredTypes, NSArray<NSString *> *names, NSString *sf) {
    for (NSNumber *n in preferredTypes) {
        UIImage *img = gYTLNativeQueueIcons[n];
        if (img) return img;
    }
    return ytlMenuIcon(names, sf);
}

static BOOL ytlSuppressNativeQueueRow(id renderer) {
    if (!ytlBool(@"enableQueue") || !ytlBool(@"replaceNativeQueue")) return NO;
    // adoptNativeQueueRows keeps YouTube's own rows and swaps their handlers instead of hiding
    // them, so suppressing would delete the very rows that path adopts.
    if (ytlBool(@"adoptNativeQueueRows")) return NO;
    if (!ytlIsNativeQueueRow(renderer)) return NO;
    // Log the KILL, not just the candidates. A suppressed row leaves no trace of its own -- the
    // menu-dump prints the renderers going IN, so a successful removal looks identical to a hook
    // that never ran. This line is the difference between "verified" and "assumed".
    YTLLogI(YTLCatMenu, @"queue-row: SUPPRESSED icon=%d text=%@", ytlMenuIconType(renderer), ytlMenuItemText(renderer));
    return YES;
}

// Remove "Play next in queue" from the menu @PoomSmart (https://github.com/qnblackcat/uYouPlus/issues/1138#issuecomment-1606415080)
// YT 21.x renamed YTMenuItemVisibilityHandler -> ...HandlerImpl (same method).
%hook YTMenuItemVisibilityHandlerImpl
- (BOOL)shouldShowServiceItemRenderer:(YTIMenuConditionalServiceItemRenderer *)renderer { YTLFIRE("YTMenuItemVisibilityHandlerImpl", "shouldShowServiceItemRenderer:");
    YTLLogT(YTLCatMenu, @"menu-item: service    icon=%d text=%@ cls=%@",
           ytlMenuIconType(renderer), ytlMenuItemText(renderer), [renderer class]);
    ytlCacheNativeQueueIcon(renderer);   // unconditional -- see the note on the function
    BOOL show;
    if (ytlBool(@"removePlayNext") && renderer.icon.iconType == YT_QUEUE_PLAY_NEXT) show = NO;
    else if (ytlSuppressNativeQueueRow(renderer)) show = NO;
    else show = %orig;
    // Record EVERY outcome, ours and YouTube's alike -- the slot replay needs the full sequence,
    // and YouTube drops duplicates of its own here too (the 242 pair renders once).
    [gYTLMenuVisibility addObject:@(show)];
    return show;
}
// Hooked for the trace as much as the removal: we do not yet know which of the two visibility
// callbacks "Add to queue" arrives on, and an unlogged callback is how a dead hook ships.
// Selector confirmed on YTMenuItemVisibilityHandlerImpl in the 21.36.6 class-dump.
- (BOOL)shouldShowNavigationItemRenderer:(id)renderer { YTLFIRE("YTMenuItemVisibilityHandlerImpl", "shouldShowNavigationItemRenderer:");
    YTLLogT(YTLCatMenu, @"menu-item: navigation icon=%d text=%@ cls=%@",
           ytlMenuIconType(renderer), ytlMenuItemText(renderer), [renderer class]);
    ytlCacheNativeQueueIcon(renderer);   // unconditional -- see the note on the function
    BOOL show = ytlSuppressNativeQueueRow(renderer) ? NO : %orig;
    [gYTLMenuVisibility addObject:@(show)];
    return show;
}
%end

// Remove Download button from the menu
%hook YTDefaultSheetController
- (void)addAction:(YTActionSheetAction *)action { YTLFIRE("YTDefaultSheetController", "addAction:");
    NSString *identifier = ytlSafeValueForKey(action, @"_accessibilityIdentifier", @"menuRemoval", YTL_SITE);

    NSDictionary *actionsToRemove = @{
        @"7": @(ytlBool(@"removeDownloadMenu")),
        @"1": @(ytlBool(@"removeWatchLaterMenu")),
        @"3": @(ytlBool(@"removeSaveToPlaylistMenu")),
        @"5": @(ytlBool(@"removeShareMenu")),
        @"12": @(ytlBool(@"removeNotInterestedMenu")),
        @"31": @(ytlBool(@"removeDontRecommendMenu")),
        @"58": @(ytlBool(@"removeReportMenu"))
    };

    if (![actionsToRemove[identifier] boolValue]) {
        %orig;
    }
}
%end

// Hide buttons under the video player (@PoomSmart)
// Depth-capped: the walk is over a view tree we do not control, and an unbounded recursion here
// is a stack overflow waiting for a deep layout.
//
// BUG this fixes: the `return NO;` used to sit INSIDE the `for (id child …)` body, and the
// recursive call was itself a bare `return`, so the function examined only the FIRST child and
// never visited a sibling. Any target that was not on the first branch simply was not found --
// silently, which is why noPlayerRemixButton / noPlayerClipButton / noPlayerDownloadButton were
// unreliable rather than obviously broken.
static BOOL findCell(ASNodeController *nodeController, NSArray <NSString *> *identifiers, int depth) {
    if (!nodeController || depth > 12) return NO;
    for (id child in [nodeController children]) {
        if ([child isKindOfClass:%c(ELMNodeController)]) {
            NSArray <ELMComponent *> *elmChildren = [(ELMNodeController *)child children];
            for (ELMComponent *elmChild in elmChildren) {
                for (NSString *identifier in identifiers) {
                    if ([[elmChild description] containsString:identifier])
                        return YES;
                }
            }
        }

        if ([child isKindOfClass:%c(ASNodeController)]) {
            ASDisplayNode *childNode = ((ASNodeController *)child).node; // ELMContainerNode
            NSArray *yogaChildren = childNode.yogaChildren;
            // Substring, NOT containsObject:. The ELM branch a dozen lines above already
            // matched this way and this one did not, so the same lookup was forgiving or
            // brittle depending purely on which kind of child it happened to land on.
            // Equality against one full server identifier is the thing section 6 says never to
            // do -- it dies on any wrapper or suffix change, which is exactly how these
            // identifiers move. All three callers pass one long specific string, so a substring
            // can only match a strict superset of what equality did.
            for (ASDisplayNode *displayNode in yogaChildren) {
                NSString *ident = displayNode.accessibilityIdentifier;
                if (!ident) continue;                       // containsObject: tolerated nil; keep that
                for (NSString *identifier in identifiers)
                    if ([ident containsString:identifier]) return YES;
            }

            if (findCell(child, identifiers, depth + 1)) return YES;
        }
    }
    return NO;
}

%hook ASCollectionView
- (CGSize)sizeForElement:(ASCollectionElement *)element { YTLFIRE("ASCollectionView", "sizeForElement:");
    if (ytlIsScrollableActionBar(self.accessibilityIdentifier)) {
        ASCellNode *node = [element node];
        ASNodeController *nodeController = [node controller];

        if (ytlBool(@"noPlayerRemixButton") && findCell(nodeController, @[@"id.video.remix.button"], 0)) {
            return CGSizeZero;
        }

        if (ytlBool(@"noPlayerClipButton") && findCell(nodeController, @[@"clip_button.eml"], 0)) {
            return CGSizeZero;
        }

        if (ytlBool(@"noPlayerDownloadButton") && findCell(nodeController, @[@"id.ui.add_to.offline.button"], 0)) {
            return CGSizeZero;
        }
    }

    return %orig;
}
%end


// ============================================================================
// SHORTS
//   progress bar, startup suppression, element hiding, pinch-to-fullscreen,
//   shorts-only mode
// ============================================================================

// Shorts Progress Bar (https://github.com/PoomSmart/YTShortsProgress)
%hook YTReelPlayerViewController
// (Removed dead shouldEnablePlayerBar -- absent on 21.x; shouldAlwaysEnablePlayerBar covers it.)
- (BOOL)shouldAlwaysEnablePlayerBar { YTLFIRE("YTReelPlayerViewController", "shouldAlwaysEnablePlayerBar"); return ytlBool(@"shortsProgress") ? YES : NO; }
- (BOOL)shouldEnablePlayerBarOnlyOnPause { YTLFIRE("YTReelPlayerViewController", "shouldEnablePlayerBarOnlyOnPause"); return ytlBool(@"shortsProgress") ? NO : YES; }
%end

// (Removed the dead YTReelPlayerViewControllerSub hook — class + shouldEnablePlayerBar are gone
// in YT 21.x. Shorts progress is now driven by the YTShortsPlayerViewController hook below plus
// the YTColdConfig/YTHotConfig scrubber flags.)

%hook YTShortsPlayerViewController
- (BOOL)shouldAlwaysEnablePlayerBar { YTLFIRE("YTShortsPlayerViewController", "shouldAlwaysEnablePlayerBar"); return ytlBool(@"shortsProgress") ? YES : NO; }
- (BOOL)shouldEnablePlayerBarOnlyOnPause { YTLFIRE("YTShortsPlayerViewController", "shouldEnablePlayerBarOnlyOnPause"); return ytlBool(@"shortsProgress") ? NO : YES; }
%end

%hook YTColdConfig
- (BOOL)iosEnableVideoPlayerScrubber { YTLFIRE("YTColdConfig", "iosEnableVideoPlayerScrubber"); return ytlBool(@"shortsProgress") ? YES : NO; }
// REMOVED (21.36.6): iosUseSystemVolumeControlInFullscreen is gone from YTColdConfig, so the
// stockVolumeHUD toggle never did anything. Verified by class-dump, not by strings.
%end
// (Removed dead mobileShortsTabInlined + the YTHotConfig enablePlayerBarForVerticalVideo… block --
// both absent on 21.x; shortsProgress is covered by iosEnableVideoPlayerScrubber + shouldAlwaysEnablePlayerBar.)

// Dont Startup Shorts
%hook YTShortsStartupCoordinatorImpl
- (id)evaluateResumeToShorts { YTLFIRE("YTShortsStartupCoordinatorImpl", "evaluateResumeToShorts"); return ytlBool(@"resumeShorts") ? nil : %orig; }
%end

// Hide Shorts Elements
%hook YTReelPausedStateCarouselView
- (void)setPausedStateCarouselVisible:(BOOL)arg1 animated:(BOOL)arg2 { YTLFIRE("YTReelPausedStateCarouselView", "setPausedStateCarouselVisible:animated:"); ytlBool(@"hideShortsSubscriptions") ? %orig(arg1 = NO, arg2) : %orig; }
%end

// DEAD (21.x): YTReelWatchPlaybackOverlayView no longer exposes per-button setters -- the Shorts
// overlay is now driven by element renderers (setActionBarElementRenderer:/setInfoPanelElementRenderer:/
// setMetapanelElementRenderer:), so all seven hideShorts* toggles below are inactive. Reviving them
// needs a rewrite against those renderers. See HOOK_AUDIT.md.
// REMOVED (21.36.6, ipsw class-dump): YTReelWatchPlaybackOverlayView no longer implements ANY of
// the per-button setters -- setReelLikeButton:, setReelDislikeButton:, setViewCommentButton:,
// setRemixButton:, setShareButton:, setNativePivotButton:, setPivotButtonElementRenderer:. The
// whole action bar is one element renderer now, which is what setActionBarElementRenderer: below
// hides. Six toggles went with them (hideShortsLike/Dislike/Comments/Remix/Share/Avatars).
//
// NB hideShortsShare looked like a false "dead" label because `setShareButton:` IS in the binary
// -- but on YTLCGoLiveView / YTLCMetadataEditorView (live streaming), not here. A strings hit
// proves a selector exists somewhere, never that it exists on YOUR class.

// LIVE replacement for the dead per-button setters above. YouTube drives the Shorts right-hand
// button column through one element renderer now, so we can't hide buttons individually without
// walking ELM nodes -- but we CAN drop the whole column. Present on 21.25.5/21.31.3/21.36.6, so
// this works across the whole support window (unlike the per-button setters, which never fired).
%hook YTReelWatchPlaybackOverlayView
- (void)setActionBarElementRenderer:(id)renderer { YTLFIRE("YTReelWatchPlaybackOverlayView", "setActionBarElementRenderer:"); if (!ytlBool(@"hideShortsActionBar")) %orig; }
%end

%hook YTReelHeaderView
- (void)setTitleLabelVisible:(BOOL)arg1 animated:(BOOL)arg2 { YTLFIRE("YTReelHeaderView", "setTitleLabelVisible:animated:"); ytlBool(@"hideShortsLogo") ? %orig(arg1 = NO, arg2) : %orig; }
%end

%hook YTReelTransparentStackView
- (void)layoutSubviews { YTLFIRE("YTReelTransparentStackView", "layoutSubviews");
    %orig;

    for (YTQTMButton *button in self.subviews) {
        if ([button respondsToSelector:@selector(buttonRenderer)]) {
            if (ytlBool(@"hideShortsSearch") && button.buttonRenderer.icon.iconType == 1045) button.hidden = YES;
            if (ytlBool(@"hideShortsCamera") && button.buttonRenderer.icon.iconType == 1046) button.hidden = YES;
            if (ytlBool(@"hideShortsMore") && button.buttonRenderer.icon.iconType == 1047) button.hidden = YES;
        }
    }
}
%end

// REMOVED (21.36.6, ipsw class-dump): YTReelWatchHeaderView implements none of its seven
// setters any more -- setChannelBarElementRenderer:, setHeaderRenderer:,
// setShortsVideoTitleElementRenderer:, setSoundMetadataElementRenderer:, setActionElement:,
// setBadgeRenderer:, setMultiFormatLinkElementRenderer:. Six more toggles went with them
// (hideShortsChannelName/Description/AudioTrack/PromoCards/Thanks/Source). The Shorts header
// moved to ELM element renderers; reviving these means an ELM rewrite, not a re-hook.

static BOOL isOverlayShown = YES;

%hook YTPlayerView
- (void)didPinch:(UIPinchGestureRecognizer *)gesture { YTLFIRE("YTPlayerView", "didPinch:");
    %orig;

    if (ytlBool(@"pinchToFullscreenShorts") && [self.playerViewDelegate.parentViewController isKindOfClass:NSClassFromString(@"YTShortsPlayerViewController")]) {
        YTShortsPlayerViewController *shortsPlayerVC = (YTShortsPlayerViewController *)self.playerViewDelegate.parentViewController;
        YTReelContentView *contentView = (YTReelContentView *)shortsPlayerVC.view;
        UIWindow *mainWindow = [[[UIApplication sharedApplication] delegate] window];
        YTAppViewControllerImpl *appVC = (YTAppViewControllerImpl *)mainWindow.rootViewController;

        if (gesture.scale > 1) {
            if (!ytlBool(@"shortsOnlyMode")) [appVC hidePivotBar];

            [UIView animateWithDuration:0.3 animations:^{
                contentView.playbackOverlay.alpha = 0;
                isOverlayShown = contentView.playbackOverlay.alpha;
            }];
        } else {
            if (!ytlBool(@"shortsOnlyMode")) [appVC showPivotBar];

            [UIView animateWithDuration:0.3 animations:^{
                contentView.playbackOverlay.alpha = 1;
                isOverlayShown = contentView.playbackOverlay.alpha;
            }];
        }
    }
}
%end

%hook YTReelContentView
- (void)setPlaybackView:(id)arg1 { YTLFIRE("YTReelContentView", "setPlaybackView:");
    %orig;

    self.playbackOverlay.alpha = isOverlayShown;

    if (ytlBool(@"shortsOnlyMode")) {
        UILongPressGestureRecognizer *longPressGesture = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(turnShortsOnlyModeOff:)];
        longPressGesture.numberOfTouchesRequired = 2;
        longPressGesture.minimumPressDuration = 0.5;

        [self addGestureRecognizer:longPressGesture];
    }
}

%new
- (void)turnShortsOnlyModeOff:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        ytlSetBool(NO, @"shortsOnlyMode");

        [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"ShortsModeTurnedOff") firstResponder:[%c(YTUIUtils) topViewControllerForPresenting]] send];

        UIWindow *mainWindow = [[[UIApplication sharedApplication] delegate] window];
        YTAppViewControllerImpl *appVC = (YTAppViewControllerImpl *)mainWindow.rootViewController;
        ytlSafePerform(appVC, @selector(showPivotBar), 1.0, @"shortsOnlyMode", YTL_SITE);
    }
}
%end

// ============================================================================
// COMMUNITY POST: IMAGE URL HELPERS, FULLSCREEN GALLERY & GESTURES
//   (the multi-image group cache is near the top of this file)
//   URL sizing, node-tree image lookup, Photos auth/save, YTLZoomView,
//   YTLImageViewer, long-press action menus, tap-to-open gallery
// ============================================================================

// Rewrites a Google image CDN URL (ggpht / googleusercontent) to a given size option.
// The options string follows the first '=' (e.g. "=s800-c-fcrop64=1,…-rw-nd-v1");
// replacing it drops the crop/downscale. sizeOption is e.g. "=s0" (original) or
// "=s2048". Non-Google URLs are returned unchanged.
static NSString *ytSizedURLString(NSString *urlString, NSString *sizeOption) {
    if (!urlString) return urlString;
    if (![urlString containsString:@"ggpht.com"] && ![urlString containsString:@"googleusercontent.com"])
        return urlString;
    NSRange eqRange = [urlString rangeOfString:@"="];
    NSString *base = (eqRange.location == NSNotFound) ? urlString : [urlString substringToIndex:eqRange.location];
    return [base stringByAppendingString:sizeOption];
}

// "=s0" is the original full resolution — better than merely stripping the size token.
static NSString *ytMaxResURLString(NSString *urlString) {
    return ytSizedURLString(urlString, @"=s0");
}

// Returns a node's image URL if it exposes one (ASNetworkImageNode and subclasses,
// or any node responding to -URL). Filtering out avatar-sized thumbnails is left to callers.
static NSURL *nodeImageURL(ASDisplayNode *node) {
    if ([node respondsToSelector:@selector(URL)]) {
        id u = [(id)node URL];
        if ([u isKindOfClass:[NSURL class]]) return (NSURL *)u;
    }
    return nil;
}

// Walks a node tree depth-first (both yogaChildren and subnodes) for the first image URL.
static NSURL *findImageURLInNode(ASDisplayNode *node, int depth) {
    if (!node || depth > 12) return nil;
    NSURL *own = nodeImageURL(node);
    if (own) return own;
    for (ASDisplayNode *child in node.yogaChildren) {
        NSURL *url = findImageURLInNode(child, depth + 1);
        if (url) return url;
    }
    if ([node respondsToSelector:@selector(subnodes)]) {
        NSArray *subs = [node valueForKey:@"subnodes"];
        for (ASDisplayNode *child in subs) {
            NSURL *url = findImageURLInNode(child, depth + 1);
            if (url) return url;
        }
    }
    return nil;
}

// -- QUEUE: inject "Add to queue" into YouTube's own menu ---------------------
// ELM RE (re/ELM_RE.md) proved every ⋯/long-press video menu, on every surface INCLUDING
// the channel-Videos grid, funnels through -[YTMenuController actionsForRenderers:…], which
// returns the sheet's action list. So rather than fight per-cell gesture arbitration (the
// old long-press only ever reached YTVideoWithContextNode home/search cells), we append our
// own row to that list. It shows up wherever the native menu does.

// Walk a node subtree for the first image URL that resolves to a watch-video ID
// (i.ytimg.com/vi/<ID>/) — skips channel avatars (yt3.ggpht.com), which yield no ID. Unlike
// findImageURLInNode (first image, possibly the avatar) this keeps going until it finds a video.
static NSString *ytlVideoIDInNode(ASDisplayNode *node, int depth) {
    if (!node || depth > 14) return nil;
    NSString *vid = ytlVideoIDFromNodeEntry(node) ?: ytlVideoIDFromThumbnailURL(nodeImageURL(node));
    if (vid) return vid;
    for (ASDisplayNode *child in node.yogaChildren) { NSString *v = ytlVideoIDInNode(child, depth + 1); if (v) return v; }
    if ([node respondsToSelector:@selector(subnodes)]) {
        for (ASDisplayNode *child in [node valueForKey:@"subnodes"]) { NSString *v = ytlVideoIDInNode(child, depth + 1); if (v) return v; }
    }
    return nil;
}

// From the view a menu is anchored to (the ⋯ button, or the pressed cell on long-press),
// climb to the owning ASDK cell node and read the video ID from its thumbnail. Cell class
// is irrelevant — the menu funnels through YTMenuController on all of them.
static NSString *ytlVideoIDForAnchorView(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        if ([v respondsToSelector:@selector(keepalive_node)]) {
            NSString *vid = ytlVideoIDInNode((ASDisplayNode *)[(id)v keepalive_node], 0);
            if (vid) return vid;
        }
    }
    return nil;
}

// Where to put our rows so they land where YouTube's queue rows were, rather than at the bottom.
//
// The obvious anchor -- find "Save to Watch later" by its _accessibilityIdentifier -- DOES NOT
// WORK, and the trace says why: at actionsForRenderers: time YouTube's YTActionSheetActions carry
// neither an identifier nor a title (both read (null); only OUR rows have titles, because we set
// them). Those ids exist later, which is why the sheet-level removal dict can key on them, but
// they are not there yet when we need them. Don't re-try the anchor.
//
// So compute the slot instead of looking it up. Two facts from the same trace make it exact:
//
//   1. The actions array is the renderer array minus the ones that did not survive, IN ORDER.
//   2. Only CONDITIONAL renderers go through a visibility callback; plain service/navigation
//      renderers never do (6 callbacks for 13 renderers), so those always survive.
//
// and the callbacks arrive in renderer order (observed: 242, 242, 251, 63, 251, 895). So we
// record each conditional's survival during %orig and replay it against the renderer list, which
// yields the action index of the first native queue row -- exactly the slot it vacated.
//
// gYTLMenuVisibility is reset before %orig and consumed after it; the count guard below is what
// keeps a desync (a callback for something outside this list, or out of order) from silently
// producing a wrong index -- it falls back to appending, which is the old behaviour.
static BOOL ytlRendererIsConditional(id wrapper) {
    for (NSString *c in @[@"hasMenuConditionalServiceItemRenderer", @"hasMenuConditionalNavigationItemRenderer"]) {
        NSNumber *has = ytlSafeValueForKey(wrapper, c, @"enableQueue", YTL_SITE);
        if ([has boolValue]) return YES;
    }
    return NO;
}

static NSUInteger ytlQueueRowInsertIndex(id renderers, NSUInteger fallback) {
    if (![renderers isKindOfClass:[NSArray class]]) return fallback;
    NSUInteger conditionals = 0;
    for (id w in renderers) if (ytlRendererIsConditional(w)) conditionals++;
    if (conditionals != gYTLMenuVisibility.count) {
        YTLLogW(YTLCatMenu, @"queue-slot: DESYNC %lu conditional renderer(s) vs %lu recorded -- appending",
               (unsigned long)conditionals, (unsigned long)gYTLMenuVisibility.count);
        return fallback;
    }
    NSUInteger cursor = 0, actionIdx = 0;
    for (id w in renderers) {
        BOOL conditional = ytlRendererIsConditional(w);
        BOOL survived = conditional ? [gYTLMenuVisibility[cursor++] boolValue] : YES;
        if (ytlIsNativeQueueRow(ytlUnwrapMenuItem(w, NULL))) {
            YTLLogD(YTLCatMenu, @"queue-slot: first native queue row -> action index %lu", (unsigned long)actionIdx);
            return actionIdx;
        }
        if (survived) actionIdx++;
    }
    YTLLogD(YTLCatMenu, @"queue-slot: no native queue row in this menu -- appending");
    return fallback;
}

// Companion to the menu-dump: that one prints the renderers going IN, this prints the actions
// coming OUT, which is the list our rows are actually positioned within. Without it, "the row
// landed in the wrong place" has no evidence behind it but a screenshot.
static void ytlDumpMenuActions(NSArray *actions) {
#if defined(YTL_POST_DEBUG)
    NSUInteger i = 0;
    for (id a in actions) {
        // Log BOTH the ivar and the public property. The anchor lookup read the ivar and found
        // nothing, so the open question is whether the identifier is simply not assigned yet at
        // actionsForRenderers: time (it demonstrably IS set later, since the sheet-level removal
        // dict keys on it) or lives somewhere else on the action.
        YTLLogT(YTLCatMenu, @"menu-action: [%lu] cls=%@ ivar=%@ prop=%@ title=%@", (unsigned long)i++, [a class],
               ytlSafeValueForKey(a, @"_accessibilityIdentifier", @"enableQueue", YTL_SITE),
               [a respondsToSelector:@selector(accessibilityIdentifier)] ? [a accessibilityIdentifier] : @"(n/a)",
               ytlSafeValueForKey(a, @"title", @"enableQueue", YTL_SITE));
    }
#else
    (void)actions;
#endif
}

// Inject our queue rows into the action list YTMenuController built for a video's menu, standing
// in for the native (upsell) rows that ytlSuppressNativeQueueRow removed -- same two verbs, same
// place in the sheet, except ours actually queue something.
// AUDIT: the menu hook is HANDED an `entry` and we never looked at it, then went hunting for the
// video ID by walking the anchor view's node subtree for a thumbnail URL and scraping 11 chars
// out of it. Two layers of keyhole -- a view-tree search feeding a string parse -- for a value
// the caller may simply be holding.
//
// Probe, do not assume: `entry` has no documented type here, so try the obvious accessors and
// report which one answered. The view walk stays as the fallback until a device run says the
// entry is reliable; if it is, the walk and its drift watch can both go.
static NSString *ytlVideoIDFromMenuEntry(id entry) {
    if (!entry) return nil;
    for (NSString *key in @[@"videoId", @"videoID"]) {
        SEL sel = NSSelectorFromString(key);
        if (![entry respondsToSelector:sel]) continue;
        id v = ytlSafeValueForKey(entry, key, @"enableQueue", YTL_SITE);
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] == 11) {
            YTLLogD(YTLCatQueue, @"menu-queue: videoID from entry (%@.%@) -- no view walk needed",
                    NSStringFromClass([entry class]), key);
            return v;
        }
    }
    YTLLogD(YTLCatQueue, @"menu-queue: entry %@ gave no videoID; walking the view",
            NSStringFromClass([entry class]));
    return nil;
}

// AUDIT 6: adopt YouTube's own queue rows instead of rebuilding them.
//
// The existing path hides the native "Play next / Play last in queue" rows, then works out which
// slot they vacated so ours can take it. Working out that slot takes ~45 lines: record every
// conditional renderer's visibility during %orig, replay YouTube's own filtering against the
// renderer array, and guard against the replay desyncing. On top of that we steal the rows'
// UIImages on the way past, because YTImageNamed could not resolve the asset names.
//
// All of that exists to reproduce a row YouTube is already drawing correctly. The row is only
// useless because its HANDLER runs an upsell -- and YTActionSheetAction.handler is readwrite.
// So keep the row and change what it does: native label, native icon, native position, and none
// of the machinery above.
//
// The join is trackingParams, which both the renderer and the action carry. That is an exact
// correspondence, not an inferred one -- no index arithmetic, nothing to desync.
//
// DEFAULT OFF. This replaces a path verified on device with one that is not, and the failure
// mode is user-visible: if the swap misses, YouTube's upsell rows are simply there. Prove it with
// the log line below before trusting it; `adoptNativeQueueRows` off keeps the old behaviour
// exactly.
// Maps each native queue row's trackingParams to the VERB it performs: @YES for "play next",
// @NO for "play last". The icon type already distinguishes them (251 vs 63/895, see the map
// above), and that trace also established no icon number carries two different labels -- so this
// is a lookup, not a heuristic.
//
// The old version returned a bare array of trackingParams and the adopter treated every row as
// append. That was defensible only while "play next" and "append" both landed in the same place;
// once play-next got a real destination it meant tapping YouTube's OWN "Play next" row silently
// did "Add to queue". Caught by the WDA sweep: the journey tapped "Play next" and the log said
// `append`. Keep the verb attached to the row from here on.
static NSDictionary<NSData *, NSNumber *> *ytlNativeQueueTrackingParams(id renderers) {
    if (![renderers isKindOfClass:[NSArray class]]) return nil;
    NSMutableDictionary<NSData *, NSNumber *> *out = [NSMutableDictionary dictionary];
    for (id wrapper in renderers) {
        id item = ytlUnwrapMenuItem(wrapper, NULL);
        if (!item || !ytlIsNativeQueueRow(item)) continue;
        id tp = ytlSafeValueForKey(item, @"trackingParams", @"adoptNativeQueueRows", YTL_SITE);
        if ([tp isKindOfClass:[NSData class]] && [(NSData *)tp length])
            out[(NSData *)tp] = @(ytlMenuIconType(item) == YT_QUEUE_PLAY_NEXT);
    }
    return out.count ? out : nil;
}

static id ytlAdoptNativeQueueRows(id actions, id renderers, NSString *videoID, id responder) {
    NSDictionary<NSData *, NSNumber *> *wanted = ytlNativeQueueTrackingParams(renderers);
    if (!wanted || ![actions isKindOfClass:[NSArray class]]) return nil;

    YTLQueueManager *q = [YTLQueueManager shared];
    NSUInteger swapped = 0;
    for (id action in actions) {
        if (![action respondsToSelector:@selector(trackingParams)]) continue;
        id tp = ytlSafeValueForKey(action, @"trackingParams", @"adoptNativeQueueRows", YTL_SITE);
        if (![tp isKindOfClass:[NSData class]]) continue;
        NSNumber *verb = wanted[(NSData *)tp];
        if (!verb) continue;
        if (![action respondsToSelector:@selector(setHandler:)]) continue;
        // Do what the row SAYS. We are not changing the label, so doing the other thing is
        // simply lying to the user -- and it is invisible, because the toast was hardcoded to
        // "QueuedPlayNext" regardless, so even the confirmation agreed with the label.
        BOOL playNext = verb.boolValue;
        [(YTActionSheetAction *)action setHandler:^{
            if (playNext) [q enqueueNext:videoID]; else [q enqueue:videoID];
            ytlNativeQueueAppend(videoID, playNext);
            if (ytlVideoIsActive()) gYTLQueueEngaged = YES;
            NSString *msg = [NSString stringWithFormat:@"%@ (%lu)",
                             LOC(playNext ? @"QueuedPlayNext" : @"AddedToQueue"), (unsigned long)q.count];
            [[%c(YTToastResponderEvent) eventWithMessage:msg infoType:0 duration:0.8
                                          firstResponder:responder ?: [%c(YTUIUtils) topViewControllerForPresenting]] send];
        }];
        swapped++;
    }
    if (!swapped) {
        YTLLogW(YTLCatMenu, @"adopt: %lu native queue row(s) in the renderers but 0 actions matched "
                            @"by trackingParams -- falling back to injecting our own",
                (unsigned long)wanted.count);
        return nil;
    }
    YTLLogI(YTLCatMenu, @"adopt: took over %lu native queue row(s) for %@", (unsigned long)swapped, videoID);
    return actions;
}

static id ytlInjectQueueActions(id actions, id renderers, UIView *fromView, id entry, id responder) {
    if (!ytlBool(@"enableQueue") || ![actions isKindOfClass:[NSArray class]]) return actions;
    NSString *videoID = ytlVideoIDFromMenuEntry(entry) ?: ytlVideoIDForAnchorView(fromView);
    YTLLogD(YTLCatMenu, @"menu-queue: fromView=%@ videoID=%@", [fromView class], videoID);
    if (!videoID.length) return actions;   // not a video menu (comment/channel/other overflow)

    // Adoption first when enabled; it returns nil if it could not take over any row, and we fall
    // straight through to building our own. A failed adoption costs one pass over the actions.
    if (ytlBool(@"adoptNativeQueueRows")) {
        id adopted = ytlAdoptNativeQueueRows(actions, renderers, videoID, responder);
        if (adopted) return adopted;
    }

    YTLQueueManager *q = [YTLQueueManager shared];
    if (!responder) responder = [%c(YTUIUtils) topViewControllerForPresenting];
    NSMutableArray *out = [actions mutableCopy];

    // One toast shape for both verbs: the count is what tells you it worked.
    void (^toast)(NSString *) = ^(NSString *key) {
        NSString *msg = [NSString stringWithFormat:@"%@ (%lu)", LOC(key), (unsigned long)q.count];
        [[%c(YTToastResponderEvent) eventWithMessage:msg infoType:0 duration:0.8 firstResponder:responder] send];
    };

    NSMutableArray *rows = [NSMutableArray array];

    // "Play next" is offered even when the video is ALREADY queued, because there it means
    // promote-to-front (see -enqueueNext:), which is a thing you genuinely want on a long queue.
    [rows addObject:[%c(YTActionSheetAction) actionWithTitle:LOC(@"QueuePlayNext")
        iconImage:ytlQueueRowIcon(@[@(YT_QUEUE_PLAY_NEXT)], @[@"ic_queue_play_next", @"youtube_outline_experimental/queue_24pt"], @"text.insert") style:0 handler:^{
        [q enqueueNext:videoID];
        ytlNativeQueueAppend(videoID, YES);              // spike, no-op unless nativeQueue is on
        if (ytlVideoIsActive()) gYTLQueueEngaged = YES;   // auto-continue only if something's already playing
        toast(@"QueuedPlayNext");
    }]];

    if ([q contains:videoID]) {
        [rows addObject:[%c(YTActionSheetAction) actionWithTitle:LOC(@"RemoveFromQueue") iconImage:ytlMenuIcon(@[@"ic_remove_circle_outline"], @"minus.circle") style:0 handler:^{
            [q remove:videoID];
        }]];
    } else {
        // No "play last" for something already in the list -- it is already somewhere, and a row
        // that silently no-ops (which is what -enqueue: would do) is worse than no row.
        [rows addObject:[%c(YTActionSheetAction) actionWithTitle:LOC(@"QueuePlayLast")
            iconImage:ytlQueueRowIcon(@[@63, @895], @[@"ic_add_to_queue", @"youtube_outline/list_queue_24pt", @"youtube_outline_experimental/queue_last_24pt"], @"text.append") style:0 handler:^{
            [q enqueue:videoID];
            ytlNativeQueueAppend(videoID, NO);           // spike, no-op unless nativeQueue is on
            if (ytlVideoIsActive()) gYTLQueueEngaged = YES;
            toast(@"AddedToQueue");
        }]];
    }
    if (q.count) {
        [rows addObject:[%c(YTActionSheetAction) actionWithTitle:[NSString stringWithFormat:@"%@ (%lu)", LOC(@"ViewQueue"), (unsigned long)q.count] iconImage:ytlMenuIcon(@[@"yt_outline_list_view_24pt", @"youtube_outline/list_view_24pt"], @"list.bullet") style:0 handler:^{
            ytlPresentQueueViewer();
        }]];
    }

    NSUInteger at = ytlQueueRowInsertIndex(renderers, out.count);
    [out insertObjects:rows atIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(at, rows.count)]];
    YTLLogI(YTLCatMenu, @"menu-queue: inserted %lu row(s) at %lu (contains=%d count=%lu total=%lu)",
           (unsigned long)rows.count, (unsigned long)at, [q contains:videoID],
           (unsigned long)q.count, (unsigned long)out.count);
    ytlDumpMenuActions(out);
    return out;
}

// Community-post image actions injected into the SAME native ⋯ menu. Defined in the community-post
// section below (needs ytlDescIsPost + the post-image node walk); forward-declared here for the hook.
// `entry` is the menu's element renderer — the view-independent fallback for surfaces (Posts detail,
// Community tab) whose ⋯ anchor has no ELM node in its view ancestry.
static id ytlInjectPostActions(id actions, UIView *fromView, id entry);

@interface YTMenuController : NSObject @end
%hook YTMenuController
// Only the shouldLogItems: variant — it is the one that fired on every traced surface (home ⋯,
// home long-press, channel-Videos ⋯ + long-press). Hooking the sibling too would double-append
// if one calls the other.
- (id)actionsForRenderers:(id)renderers fromView:(UIView *)view entry:(id)entry shouldLogItems:(BOOL)items firstResponder:(id)responder { YTLFIRE("YTMenuController", "actionsForRenderers:fromView:entry:shouldLogItems:firstResponder:");
    // Chain both injectors on the one menu choke point. A given menu is either a video's or a
    // post's, so exactly one injects; the other no-ops (queue finds no video ID / post finds no
    // backstage container).
    //
    // The reset must happen BEFORE %orig, because %orig is what drives the visibility callbacks
    // that fill gYTLMenuVisibility. Writing it as an argument to the injector call would evaluate
    // %orig first and leave the previous menu's record in place -- a stale slot, not an obvious
    // crash, which is the kind of bug that gets blamed on YouTube.
    gYTLMenuVisibility = [NSMutableArray array];
    ytlDumpMenuRenderers(renderers);
    id built = %orig;
    return ytlInjectPostActions(ytlInjectQueueActions(built, renderers, view, entry, responder), view, entry);
}
%end

// Getting permission to save a photo, the annoying way. YouTube's Info.plist has the
// read-write Photos key but NOT the add-only one -- so the easy calls are off the table.
// WARNING: do NOT use UIImageWriteToSavedPhotosAlbum here; with no add-only description
// key it just fails silently. We ask for the READ-WRITE level instead and save through
// PHPhotoLibrary. done(YES) always comes back on the main queue.
static void ytlEnsurePhotosAuth(void (^done)(BOOL granted)) {
    if (@available(iOS 14.0, *)) {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
        if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(YES); });
        } else {
            [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus s) {
                BOOL ok = (s == PHAuthorizationStatusAuthorized || s == PHAuthorizationStatusLimited);
                dispatch_async(dispatch_get_main_queue(), ^{ done(ok); });
            }];
        }
    } else {
        PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatus];
        if (status == PHAuthorizationStatusAuthorized) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(YES); });
        } else {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus s) {
                BOOL ok = (s == PHAuthorizationStatusAuthorized);
                dispatch_async(dispatch_get_main_queue(), ^{ done(ok); });
            }];
        }
    }
}

static void downloadImageFromURL(UIResponder *responder, NSURL *URL, BOOL download) {
    NSString *URLString = URL.absoluteString;

    if (ytlBool(@"fixAlbums") && [URLString hasPrefix:@"https://yt3."]) {
        URLString = [URLString stringByReplacingOccurrencesOfString:@"https://yt3." withString:@"https://yt4."];
    }

    // =s0 requests the original full-res, uncropped image (better than the old
    // c-fcrop -> nd-v1 rewrite, which kept the =s800 downscale).
    NSURL *downloadURL = [NSURL URLWithString:ytMaxResURLString(URLString)] ?: URL;

    NSURLSession *session = [NSURLSession sharedSession];
    [[session dataTaskWithURL:downloadURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (data) {
            if (download) {
                ytlEnsurePhotosAuth(^(BOOL granted) {
                    if (!granted) {
                        [[%c(YTToastResponderEvent) eventWithMessage:[NSString stringWithFormat:LOC(@"%@: %@"), LOC(@"Error"), @"Photos access denied"] firstResponder:responder] send];
                        return;
                    }
                    [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                        PHAssetCreationRequest *request = [PHAssetCreationRequest creationRequestForAsset];
                        [request addResourceWithType:PHAssetResourceTypePhoto data:data options:nil];
                    } completionHandler:^(BOOL success, NSError *error) {
                        [[%c(YTToastResponderEvent) eventWithMessage:success ? LOC(@"Saved") : [NSString stringWithFormat:LOC(@"%@: %@"), LOC(@"Error"), error.localizedDescription] firstResponder:responder] send];
                    }];
                });
            } else {
                [UIPasteboard generalPasteboard].image = [UIImage imageWithData:data];
                [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"Copied") firstResponder:responder] send];
            }
        } else {
            [[%c(YTToastResponderEvent) eventWithMessage:[NSString stringWithFormat:LOC(@"%@: %@"), LOC(@"Error"), error.localizedDescription] firstResponder:responder] send];
        }
    }] resume];
}

static void genImageFromLayer(CALayer *layer, UIColor *backgroundColor, void (^completionHandler)(UIImage *)) {
    UIGraphicsBeginImageContextWithOptions(layer.frame.size, NO, 0.0);
    CGContextRef context = UIGraphicsGetCurrentContext();
    CGContextSetFillColorWithColor(context, backgroundColor.CGColor);
    CGContextFillRect(context, CGRectMake(0, 0, layer.frame.size.width, layer.frame.size.height));
    [layer renderInContext:context];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    if (completionHandler) {
        completionHandler(image);
    }
}

%hook ELMContainerNode
%property (nonatomic, strong) NSString *copiedComment;
%property (nonatomic, strong) NSURL *copiedURL;
%end

%hook ASDisplayNode
- (void)setFrame:(CGRect)frame { YTLFIRE("ASDisplayNode", "setFrame:");
    %orig;

    if (ytlBool(@"commentManager") && ytlIsCommentLabelIdentifier(ytlSafeValueForKey(self, @"_accessibilityIdentifier", @"commentManager", YTL_SITE))) {
        if ([self isKindOfClass:NSClassFromString(@"ASTextNode")]) {
            ASTextNode *textNode = (ASTextNode *)self;

            NSString *comment;
            if ([textNode respondsToSelector:@selector(attributedText)]) {
                if (textNode.attributedText) comment = textNode.attributedText.string;
            }

            NSMutableArray *allObjects = self.supernodes.allObjects;
            for (ELMContainerNode *containerNode in allObjects) {
                if (ytlDescIsComment(containerNode.description) && comment) {
                    containerNode.copiedComment = comment;
                    break;
                }
            }
        }
    }

    if (ytlBool(@"postManager") && [self isKindOfClass:NSClassFromString(@"ELMExpandableTextNode")]) {
        ELMExpandableTextNode *expandableTextNode = (ELMExpandableTextNode *)self;

        if ([expandableTextNode.currentTextNode isKindOfClass:NSClassFromString(@"ASTextNode")]) {
            ASTextNode *textNode = (ASTextNode *)expandableTextNode.currentTextNode;

            NSString *text;
            if ([textNode respondsToSelector:@selector(attributedText)]) {
                if (textNode.attributedText) text = textNode.attributedText.string;
            }

            NSMutableArray *allObjects = self.supernodes.allObjects;
            for (ELMContainerNode *containerNode in allObjects) {
                // ytlDescIsPost, NOT a bare "original_post" match. The helper knows FOUR
                // container spellings across two YouTube eras; this site knew one. It was already
                // wired into the gesture-attachment path and never into the capture paths, so the
                // long-press attached fine and then had nothing to copy -- which is exactly the
                // "Copy post text does nothing" report.
                //
                // Do NOT try to confirm which spelling is live with a strings dump of the binary:
                // ALL FOUR are absent from 21.36.6, including the one YouTube supposedly added,
                // and yet the image path matches at runtime. These identifiers arrive in the
                // server's EML payload and are built into the node description at runtime, so a
                // static string test says nothing about them in either direction. I ran exactly
                // that test and briefly believed it. The Warn below is what actually tells you.
                if (ytlDescIsPost(containerNode.description) && text) {
                    containerNode.copiedComment = text;
                    YTLLogD(YTLCatPost, @"post text captured (%lu chars)", (unsigned long)text.length);
                    break;
                }
            }
        }
    }
}
%end

%hook YTImageZoomNode
- (BOOL)gestureRecognizer:(id)arg1 shouldRecognizeSimultaneouslyWithGestureRecognizer:(id)arg2 { YTLFIRE("YTImageZoomNode", "gestureRecognizer:shouldRecognizeSimultaneouslyWithGestureRecognizer:");
    BOOL isImageLoaded = [ytlSafeValueForKey(self, @"_didLoadImage", @"postManager", YTL_SITE) boolValue];
    if (ytlBool(@"postManager") && isImageLoaded) {
        ASDisplayNode *displayNode = (ASDisplayNode *)self;
        ASNetworkImageNode *imageNode = (ASNetworkImageNode *)self;
        NSURL *URL = imageNode.URL;

        NSMutableArray *allObjects = displayNode.supernodes.allObjects;
        for (ELMContainerNode *containerNode in allObjects) {
            if (ytlDescIsPost(containerNode.description)) {   // same stale identifier as above
                containerNode.copiedURL = URL;
                break;
            }
        }
    }

    return %orig;
}
%end

// Shared delegate for YTLite's injected long-press recognizers. YouTube's native
// community-post image tap-to-fullscreen is delivered as raw touchesBegan/Ended on
// the same _ASDisplayView we attach our long-press to. A delegate-less recognizer
// with the default delaysTouchesEnded=YES buffers those touches and suppresses the
// native single-tap (swipe survives because the carousel pan is on an ancestor
// scroll view). This delegate permits simultaneous recognition so our long-press
// coexists with — never blocks — the native tap.
// The gesture wars. We bolt long-presses onto YouTube's feed cells, and its own
// recognizers fight us for the touch. This one delegate arbitrates for all of them.
// Fair warning: gesture arbitration is decided at touch-BEGIN and can't be changed
// late -- everything here has to be set before the finger goes down.
@interface YTLGestureCoordinator : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
@end

@implementation YTLGestureCoordinator
+ (instancetype)shared {
    static YTLGestureCoordinator *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [YTLGestureCoordinator new]; });
    return inst;
}
// Say yes to simultaneous recognition so we never BLOCK a native gesture --
// we want to coexist, not fight (that just breaks scrolling).
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other { return YES; }

// The finger-lift bug: YouTube's post cell opens the detail page on a plain TAP.
// Our long-press opens a menu, but on release the tap fired too and navigated out
// from behind the menu. Fix: make that tap wait for our long-press to FAIL. When the
// long-press wins (menu up) it never fails -> the tap never fires. A quick tap fails
// the long-press instantly, so normal tap-to-open still works. Only tap-vs-long-press,
// so pans/pinches are left alone and scrolling stays smooth.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other {
    return [g isKindOfClass:[UILongPressGestureRecognizer class]] &&
           [other isKindOfClass:[UITapGestureRecognizer class]];
}
@end

// One place to birth all our long-presses so they behave identically.
// 0.4s beats YouTube's ~0.5s hold, so ours wins the race (see suppress below).
// cancelsTouchesInView=YES: the instant we recognize, the underlying touch is
// cancelled -- that's what stops the touch-driven nav on finger-lift. A quick tap
// never reaches 0.4s so it never trips this; tap-to-open is safe.
static void ytlConfigureLongPress(UILongPressGestureRecognizer *lp) {
    lp.minimumPressDuration = 0.4;
    lp.cancelsTouchesInView = YES;
    lp.delaysTouchesBegan = NO;
    lp.delaysTouchesEnded = NO;
    lp.delegate = [YTLGestureCoordinator shared];
}

// cancelsTouchesInView only stops TOUCH-driven navs -- it does nothing to other
// gesture recognizers, which track the touch on their own. So when our menu opens we
// also reach up the view chain and switch off YouTube's own taps AND long-presses:
// (a) so finger-lift can't fire a recognizer-driven nav, and (b) so YT's own context
// menu doesn't pop up next to ours. Ours are named "YTL…" -- leave those be. We fire
// at 0.4s, YT's at ~0.5s, so we kill its recognizer before it ever begins. Flip them
// back on after 0.6s so a normal tap/long-press works next time.
static void ytlSuppressAncestorTaps(UIView *view) {
    NSMutableArray<UIGestureRecognizer *> *toReenable = [NSMutableArray array];
    for (UIView *v = view; v; v = v.superview) {
        for (UIGestureRecognizer *gr in v.gestureRecognizers) {
            BOOL isOurs = [gr.name hasPrefix:@"YTL"];
            BOOL isTapOrHold = [gr isKindOfClass:[UITapGestureRecognizer class]] ||
                               [gr isKindOfClass:[UILongPressGestureRecognizer class]];
            if (!isOurs && isTapOrHold && gr.isEnabled) {
                gr.enabled = NO;
                [toReenable addObject:gr];
            }
        }
    }
    if (toReenable.count)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ for (UIGestureRecognizer *r in toReenable) r.enabled = YES; });
}

#if defined(YTL_POST_DEBUG)
// Diagnostic: dump every gesture recognizer on `view` and each ancestor so we can see what
// actually drives the post-open navigation (class, name, enabled, state). Called before and
// after ytlSuppressAncestorTaps to confirm which recognizers we did/didn't disable.
static void ytlDumpRecognizers(UIView *view, NSString *tag) {
    int level = 0;
    for (UIView *v = view; v; v = v.superview, level++) {
        for (UIGestureRecognizer *gr in v.gestureRecognizers) {
            NSMutableString *targets = [NSMutableString string];
            @try {
                for (id t in [gr valueForKey:@"_targets"]) {
                    id target = [t valueForKey:@"_target"];
                    if (target) [targets appendFormat:@"%@ ", NSStringFromClass([target class])];
                }
            } @catch (__unused id e) {}
            YTLLogT(YTLCatPost, @"recognizer[%@] L%d %@ name=%@ enabled=%d state=%ld view=%@ targets=[%@]",
                   tag, level, NSStringFromClass([gr class]), gr.name ?: @"(nil)",
                   gr.isEnabled, (long)gr.state, NSStringFromClass([v class]), targets);
        }
    }
}
#endif

// YES while some scroll view above us is moving. A hold that lands mid-scroll (say
// you grab the feed to stop it decelerating) shouldn't be read as "open my menu" --
// so every handler bails on this first.
static BOOL ytlEnclosingScrollActive(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        if ([v isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)v;
            if (sv.isDragging || sv.isDecelerating) return YES;
        }
    }
    return NO;
}

// Depth-first search of the node tree for an image node whose frame contains `p`
// (p expressed in `node`'s own coordinate space). Node frames are in the supernode's
// space, so we translate the point as we descend.
// Minimum edge length (pt) for a node to count as a tappable post photo. Excludes
// avatars/badges/icons (~24–56pt) so tapping the header/"read more"/avatar doesn't open
// the profile picture — only a real attached image (which is large) qualifies.
static const CGFloat kYTLMinImageEdge = 100.0;

// Finds the image URL strictly UNDER `p` (in `node`'s coordinate space) by frame
// containment, descending only into children whose frame contains the point.
static NSURL *imageURLAtPoint(ASDisplayNode *node, CGPoint p, int depth) {
    if (!node || depth > 14) return nil;
    for (ASDisplayNode *child in node.yogaChildren) {
        CGRect f = child.frame;
        if (CGRectIsEmpty(f) || !CGRectContainsPoint(f, p)) continue;
        CGPoint cp = CGPointMake(p.x - f.origin.x, p.y - f.origin.y);
        NSURL *deeper = imageURLAtPoint(child, cp, depth + 1);
        if (deeper) return deeper;
        NSURL *own = nodeImageURL(child);
        if (own && f.size.width >= kYTLMinImageEdge && f.size.height >= kYTLMinImageEdge)
            return own;
    }
    return nil;
}

// Finds the image URL under `point` (in rootView's coords). Uses UIView hit-testing to
// reach the tapped element (robust to nested collection cells / scroll offsets, e.g. the
// "Posts from …'s Community" carousel), then requires the point to actually fall inside a
// large-enough image's frame. Precise: tapping text/"read more"/empty area or an avatar
// yields nil, so only tapping the attached photo opens the viewer.
// A photo attachment we should open. Excludes video thumbnails (i.ytimg.com/vi/…), which
// are video attachments — tapping those should play the video, not open a still image.
static BOOL ytlIsPostPhotoURL(NSURL *u) {
    if (!u) return NO;
    NSString *s = u.absoluteString;
    if ([s containsString:@"i.ytimg.com"] || [s containsString:@"/vi/"]) return NO;
    return YES;
}

static NSURL *ytlImageURLForView(UIView *rootView, CGPoint point) {
    UIView *v = [rootView hitTest:point withEvent:nil];
    for (int i = 0; v && i < 12; i++) {
        if ([v respondsToSelector:@selector(keepalive_node)]) {
            ASDisplayNode *node = (ASDisplayNode *)[(id)v keepalive_node];
            if (node) {
                CGPoint p = [rootView convertPoint:point toView:v];
                NSURL *inner = imageURLAtPoint(node, p, 0);
                if (inner) return ytlIsPostPhotoURL(inner) ? inner : nil;
                // The hit view itself may be the (layer-backed) image node.
                NSURL *own = nodeImageURL(node);
                if (own && v.bounds.size.width >= kYTLMinImageEdge &&
                    v.bounds.size.height >= kYTLMinImageEdge && CGRectContainsPoint(v.bounds, p))
                    return ytlIsPostPhotoURL(own) ? own : nil;
            }
        }
        v = v.superview;
    }
    return nil;
}

// Self-contained fullscreen zoomable image viewer. YouTube's native
// tap-to-fullscreen for community-post images (didTapBackstageImageView: ->
// YTBackstageFullscreenImageViewController) is gated behind the server hot-config
// experiment iosPostImageGalleryStart and does nothing when that experiment is off.
// The current closed-source YTLite 5.2.1 solves this the same way: it ships its own
// viewer (DVNImageViewController) instead of relying on the native path.
// One zoomable page in the gallery: a UIScrollView holding an aspect-fit UIImageView that
// loads its URL (full-res =s0) with pinch + double-tap zoom. Reports zoom changes so the
// container can disable paging/dismiss while zoomed.
@interface YTLZoomView : UIScrollView <UIScrollViewDelegate>
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) NSData *imageData;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, assign) BOOL fullLoaded;
@property (nonatomic, copy) void (^onZoomChanged)(void);
- (instancetype)initWithFrame:(CGRect)frame url:(NSURL *)url;
- (BOOL)isZoomedIn;
@end

@implementation YTLZoomView

- (instancetype)initWithFrame:(CGRect)frame url:(NSURL *)url {
    if ((self = [super initWithFrame:frame])) {
        _url = url;
        self.delegate = self;
        self.minimumZoomScale = 1.0;
        self.maximumZoomScale = 4.0;
        self.showsHorizontalScrollIndicator = NO;
        self.showsVerticalScrollIndicator = NO;
        self.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;

        _imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_imageView];

        _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        _spinner.color = [UIColor whiteColor];
        _spinner.center = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
        _spinner.autoresizingMask = UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin | UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
        [_spinner startAnimating];
        [self addSubview:_spinner];

        UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
        doubleTap.numberOfTapsRequired = 2;
        [self addGestureRecognizer:doubleTap];

        [self load];
    }
    return self;
}

// Progressive load: a fast ~2048px preview appears almost immediately, then the =s0
// original replaces it (and its bytes are kept for full-res save). Avoids the long wait
// on huge originals while still ending up full resolution.
- (void)load {
    NSString *base = self.url.absoluteString;
    NSURL *previewURL = [NSURL URLWithString:ytSizedURLString(base, @"=s2048")] ?: self.url;
    NSURL *fullURL = self.url;
    __weak typeof(self) weakSelf = self;

    [[[NSURLSession sharedSession] dataTaskWithURL:previewURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !image || self.fullLoaded) return;
            [self.spinner stopAnimating];
            self.imageView.image = image;
            if (!self.imageData) self.imageData = data; // fallback for save until full arrives
        });
    }] resume];

    [[[NSURLSession sharedSession] dataTaskWithURL:fullURL completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        UIImage *image = data ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || !image) return;
            [self.spinner stopAnimating];
            self.fullLoaded = YES;
            self.imageData = data;
            self.imageView.image = image;
        });
    }] resume];
}

- (BOOL)isZoomedIn { return self.zoomScale > self.minimumZoomScale + 0.01; }

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView { return self.imageView; }

- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    CGSize b = scrollView.bounds.size, c = scrollView.contentSize;
    CGFloat ox = c.width < b.width ? (b.width - c.width) / 2.0 : 0;
    CGFloat oy = c.height < b.height ? (b.height - c.height) / 2.0 : 0;
    self.imageView.center = CGPointMake(c.width / 2.0 + ox, c.height / 2.0 + oy);
    if (self.onZoomChanged) self.onZoomChanged();
}

- (void)scrollViewDidEndZooming:(UIScrollView *)scrollView withView:(UIView *)view atScale:(CGFloat)scale {
    if (self.onZoomChanged) self.onZoomChanged();
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)g {
    if ([self isZoomedIn]) {
        [self setZoomScale:self.minimumZoomScale animated:YES];
    } else {
        CGPoint pt = [g locationInView:self.imageView];
        CGFloat scale = 2.5;
        CGSize size = self.bounds.size;
        CGRect rect = CGRectMake(pt.x - (size.width / scale) / 2.0, pt.y - (size.height / scale) / 2.0, size.width / scale, size.height / scale);
        [self zoomToRect:rect animated:YES];
    }
}

@end

// Self-contained fullscreen gallery. YouTube's native tap-to-fullscreen for community-post
// images (didTapBackstageImageView: -> YTBackstageFullscreenImageViewController) is gated
// behind the server hot-config experiment iosPostImageGalleryStart and does nothing when
// off. The current closed-source YTLite 5.2.1 ships its own viewer for the same reason.
// Horizontal paging browses multiple images in a post; each page zooms independently.
// A STABLE, UNIQUE filename for a shared post image.
//
// The bug this fixes: shareTapped handed UIActivityViewController a bare UIImage. An image has no
// filename, so "Save to Files" invents a generic one -- the SAME generic one every time -- and
// iOS then greets every single save with the "Keep Both / Replace" dialog. Handing it a file URL
// instead makes Files use that file's basename, and the dialog only appears for a genuine repeat.
//
// The name comes from the image's own identifier, not a random UUID, so saving the same image
// twice is correctly recognised as a duplicate rather than quietly producing a second copy.
// Google CDN URLs carry that identifier in the last path component, followed by the size/crop
// directive after the first "=" (see ytSizedURLString) -- strip the directive and what is left
// uniquely names the image. Non-Google URLs (i.ytimg.com) have no such token, hence the hash.
static NSString *ytlImageFileExtension(NSData *data) {
    if (data.length < 12) return @"jpg";
    const unsigned char *b = data.bytes;
    if (b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return @"jpg";
    if (b[0] == 0x89 && b[1] == 'P' && b[2] == 'N' && b[3] == 'G') return @"png";
    if (!memcmp(b, "GIF8", 4)) return @"gif";
    if (!memcmp(b, "RIFF", 4) && !memcmp(b + 8, "WEBP", 4)) return @"webp";
    if (!memcmp(b + 4, "ftyp", 4)) return @"heic";
    return @"jpg";
}

static NSString *ytlImageDataSHA256(NSData *data, NSUInteger hexChars) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hexChars && hexChars < hex.length ? [hex substringToIndex:hexChars] : hex;
}

static NSString *ytlImageFileName(NSURL *url, NSData *data) {
    NSString *ident = nil;
    // Walk path components from the end: the identifier is usually the last one, but some URLs
    // end in a bare directive, in which case the real token sits one component earlier.
    for (NSString *comp in url.pathComponents.reverseObjectEnumerator) {
        NSString *c = comp;
        NSRange eq = [c rangeOfString:@"="];
        if (eq.location != NSNotFound) c = [c substringToIndex:eq.location];
        NSCharacterSet *drop = [[NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
        c = [[c componentsSeparatedByCharactersInSet:drop] componentsJoinedByString:@""];
        if (c.length >= 8) { ident = c; break; }
    }
    // No usable token (or no URL at all): the bytes themselves are the identity. Same image ->
    // same name, which is exactly the property we want.
    if (!ident) ident = data.length ? ytlImageDataSHA256(data, 32) : [NSUUID UUID].UUIDString;
    // Google ids run long. Truncating alone could collide, so a short hash of the FULL token
    // rides along to keep distinct images distinct.
    if (ident.length > 64) {
        NSData *identData = [ident dataUsingEncoding:NSUTF8StringEncoding];
        ident = [NSString stringWithFormat:@"%@_%@", [ident substringToIndex:48],
                 ytlImageDataSHA256(identData, 12)];
    }
    return [NSString stringWithFormat:@"%@.%@", ident, ytlImageFileExtension(data)];
}

// Stage the ORIGINAL bytes under that name and hand back a file URL to share. Original bytes, not
// a re-encoded UIImage -- same reasoning as the Photos path in saveTapped (re-encoding is lossy
// and, there, outright fails). Returns nil if anything goes wrong so the caller can fall back.
static NSURL *ytlStageImageForSharing(NSURL *sourceURL, NSData *data) {
    if (!data.length) return nil;
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"YTLiteShare"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dir] &&
        ![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL]) return nil;
    NSString *path = [dir stringByAppendingPathComponent:ytlImageFileName(sourceURL, data)];
    // Overwrite rather than skip: a half-written file from a previous run would be shared as-is.
    if (![data writeToFile:path options:NSDataWritingAtomic error:NULL]) return nil;
    return [NSURL fileURLWithPath:path];
}

@interface YTLImageViewer : UIViewController <UIScrollViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) NSArray<NSURL *> *urls;
@property (nonatomic, assign) NSInteger startIndex;
@property (nonatomic, strong) UIScrollView *pager;
@property (nonatomic, strong) NSMutableArray<YTLZoomView *> *pages;
@property (nonatomic, strong) UIButton *closeButton;
@property (nonatomic, strong) UIButton *saveButton;
@property (nonatomic, strong) UIButton *shareButton;
@property (nonatomic, strong) UILabel *counterLabel;
@property (nonatomic, assign) BOOL didInitialLayout;
+ (void)presentWithURLs:(NSArray<NSURL *> *)urls index:(NSInteger)index from:(UIViewController *)presenter;
+ (void)presentWithURL:(NSURL *)url from:(UIViewController *)presenter;
@end

@implementation YTLImageViewer

+ (void)presentWithURL:(NSURL *)url from:(UIViewController *)presenter {
    if (!url) return;
    [self presentWithURLs:@[url] index:0 from:presenter];
}

+ (void)presentWithURLs:(NSArray<NSURL *> *)urls index:(NSInteger)index from:(UIViewController *)presenter {
    if (urls.count == 0) return;
    UIViewController *host = presenter;
    if (!host) {
        UIWindow *keyWindow = nil;
        for (UIWindow *w in UIApplication.sharedApplication.windows) {
            if (w.isKeyWindow) { keyWindow = w; break; }
        }
        if (!keyWindow) keyWindow = UIApplication.sharedApplication.windows.firstObject;
        host = keyWindow.rootViewController;
    }
    if (!host) return;
    while (host.presentedViewController) host = host.presentedViewController;
    // Guard against double-present (a tap can be seen by more than one matching view).
    if ([host isKindOfClass:[YTLImageViewer class]]) return;

    // Normalize every URL to full-res (=s0).
    NSMutableArray<NSURL *> *full = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) {
        NSURL *n = [NSURL URLWithString:ytMaxResURLString(u.absoluteString)] ?: u;
        [full addObject:n];
    }
    YTLImageViewer *vc = [YTLImageViewer new];
    vc.urls = full;
    vc.startIndex = MAX(0, MIN((NSInteger)full.count - 1, index));
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    YTLLogI(YTLCatPost, @"presenting gallery: %lu image(s), index %ld, from %@", (unsigned long)full.count, (long)vc.startIndex, NSStringFromClass([host class]));
    [host presentViewController:vc animated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];

    self.pager = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.pager.pagingEnabled = YES;
    self.pager.showsHorizontalScrollIndicator = NO;
    self.pager.showsVerticalScrollIndicator = NO;
    self.pager.alwaysBounceVertical = NO;
    self.pager.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.pager.delegate = self;
    [self.view addSubview:self.pager];

    self.pages = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (NSURL *url in self.urls) {
        YTLZoomView *page = [[YTLZoomView alloc] initWithFrame:CGRectZero url:url];
        page.onZoomChanged = ^{ [weakSelf currentPageZoomChanged]; };
        [self.pager addSubview:page];
        [self.pages addObject:page];
    }

    self.closeButton = [self chromeButtonWithSystemImage:@"xmark" action:@selector(closeTapped)];
    self.saveButton = [self chromeButtonWithSystemImage:@"square.and.arrow.down" action:@selector(saveTapped)];
    self.shareButton = [self chromeButtonWithSystemImage:@"square.and.arrow.up" action:@selector(shareTapped)];
    [self.view addSubview:self.closeButton];
    [self.view addSubview:self.saveButton];
    [self.view addSubview:self.shareButton];

    self.counterLabel = [[UILabel alloc] init];
    self.counterLabel.textColor = [UIColor whiteColor];
    self.counterLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    self.counterLabel.textAlignment = NSTextAlignmentCenter;
    self.counterLabel.hidden = (self.urls.count < 2);
    [self.view addSubview:self.counterLabel];

    // Swipe up/down to dismiss (when not zoomed and drag is mostly vertical).
    UIPanGestureRecognizer *dismissPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleDismissPan:)];
    dismissPan.delegate = self;
    [self.view addGestureRecognizer:dismissPan];
}

- (UIButton *)chromeButtonWithSystemImage:(NSString *)name action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setImage:[UIImage systemImageNamed:name] forState:UIControlStateNormal];
    b.tintColor = [UIColor whiteColor];
    b.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45];
    b.layer.cornerRadius = 20.0;
    b.frame = CGRectMake(0, 0, 40, 40);
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width;
    CGFloat H = self.view.bounds.size.height;
    self.pager.frame = self.view.bounds;
    for (NSInteger i = 0; i < (NSInteger)self.pages.count; i++) {
        self.pages[i].frame = CGRectMake(i * W, 0, W, H);
    }
    self.pager.contentSize = CGSizeMake(W * self.pages.count, H);
    if (!self.didInitialLayout) {
        self.didInitialLayout = YES;
        self.pager.contentOffset = CGPointMake(self.startIndex * W, 0);
        [self updateCounter];
    }
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat top = safe.top + 8;
    CGFloat right = W - safe.right - 8 - 40;
    self.closeButton.frame = CGRectMake(safe.left + 8, top, 40, 40);
    self.shareButton.frame = CGRectMake(right, top, 40, 40);
    self.saveButton.frame = CGRectMake(right - 48, top, 40, 40);
    self.counterLabel.frame = CGRectMake(W / 2.0 - 60, top, 120, 40);
}

- (NSInteger)currentIndex {
    CGFloat W = self.view.bounds.size.width;
    if (W <= 0) return self.startIndex;
    NSInteger i = (NSInteger)lround(self.pager.contentOffset.x / W);
    return MAX(0, MIN((NSInteger)self.pages.count - 1, i));
}

- (YTLZoomView *)currentPage {
    NSInteger i = [self currentIndex];
    return (i >= 0 && i < (NSInteger)self.pages.count) ? self.pages[i] : nil;
}

- (void)updateCounter {
    if (self.urls.count < 2) return;
    self.counterLabel.text = [NSString stringWithFormat:@"%ld / %lu", (long)[self currentIndex] + 1, (unsigned long)self.urls.count];
}

// Disable paging while a page is zoomed in so panning moves within the image.
- (void)currentPageZoomChanged {
    self.pager.scrollEnabled = ![[self currentPage] isZoomedIn];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == self.pager) [self updateCounter];
}

- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView {
    if (scrollView != self.pager) return;
    // Reset zoom on pages that scrolled off-screen.
    NSInteger cur = [self currentIndex];
    for (NSInteger i = 0; i < (NSInteger)self.pages.count; i++) {
        if (i != cur && [self.pages[i] isZoomedIn]) [self.pages[i] setZoomScale:self.pages[i].minimumZoomScale animated:NO];
    }
}

- (void)closeTapped { [self dismissViewControllerAnimated:YES completion:nil]; }

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if ([g isKindOfClass:[UIPanGestureRecognizer class]] && g.view == self.view) {
        if ([[self currentPage] isZoomedIn]) return NO;
        CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:self.view];
        return fabs(v.y) > fabs(v.x);
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return YES;
}

- (void)handleDismissPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.view];
    switch (g.state) {
        case UIGestureRecognizerStateBegan:
            self.pager.scrollEnabled = NO; // don't page while dragging to dismiss
            break;
        case UIGestureRecognizerStateChanged: {
            self.pager.transform = CGAffineTransformMakeTranslation(0, t.y);
            CGFloat progress = MIN(1.0, fabs(t.y) / 320.0);
            self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:1.0 - progress * 0.75];
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            CGPoint vel = [g velocityInView:self.view];
            if (fabs(t.y) > 120.0 || fabs(vel.y) > 800.0) {
                // Fade out from wherever the drag left it — no directional re-animation.
                [UIView animateWithDuration:0.2 animations:^{
                    self.view.alpha = 0.0;
                } completion:^(BOOL finished) {
                    [self dismissViewControllerAnimated:NO completion:nil];
                }];
            } else {
                [UIView animateWithDuration:0.25 animations:^{
                    self.pager.transform = CGAffineTransformIdentity;
                    self.view.backgroundColor = [UIColor blackColor];
                } completion:^(BOOL finished) {
                    self.pager.scrollEnabled = YES;
                }];
            }
            break;
        }
        default: break;
    }
}

- (void)saveTapped {
    YTLZoomView *page = [self currentPage];
    UIImage *image = page.imageView.image;
    NSData *data = page.imageData;
    if (!image && !data) return;
    ytlEnsurePhotosAuth(^(BOOL granted) {
        if (!granted) { [self showSaveResult:NO error:[NSError errorWithDomain:@"YTLite" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Photos access denied"}]]; return; }
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            // Save the ORIGINAL bytes when we have them. creationRequestForAssetFromImage:
            // re-encodes the UIImage and chokes with PHPhotosErrorInvalidResource (3302) on
            // some images -- addResourceWithType: writes the bytes as-is and just works.
            if (data) {
                PHAssetCreationRequest *req = [PHAssetCreationRequest creationRequestForAsset];
                [req addResourceWithType:PHAssetResourceTypePhoto data:data options:nil];
            } else {
                [PHAssetChangeRequest creationRequestForAssetFromImage:image];
            }
        } completionHandler:^(BOOL success, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self showSaveResult:success error:error]; });
        }];
    });
}

- (void)showSaveResult:(BOOL)success error:(NSError *)error {
    YTLLogI(YTLCatPost, @"viewer save success=%d error=%@", success, error.localizedDescription ?: @"(none)");
    NSString *msg = success ? LOC(@"Saved") : [NSString stringWithFormat:LOC(@"%@: %@"), LOC(@"Error"), error.localizedDescription];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:nil message:msg preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)shareTapped {
    YTLZoomView *page = [self currentPage];
    UIImage *image = page.imageView.image;
    NSData *data = page.imageData;
    NSInteger idx = [self currentIndex];
    NSURL *sourceURL = (idx >= 0 && idx < (NSInteger)self.urls.count) ? self.urls[idx] : nil;

    // Share a FILE, not a UIImage: a file carries a name, and the name is what stops "Save to
    // Files" prompting Keep/Replace on every single save. Falls back to the image when we have
    // no bytes (the preview resolved but the full-res fetch has not landed yet).
    id item = ytlStageImageForSharing(sourceURL, data) ?: image;
    if (!item) return;
    YTLLogD(YTLCatPost, @"viewer share: item=%@ name=%@", [item class],
           [item isKindOfClass:[NSURL class]] ? [(NSURL *)item lastPathComponent] : @"(UIImage, unnamed)");
    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:@[item] applicationActivities:nil];
    av.popoverPresentationController.sourceView = self.shareButton;
    av.popoverPresentationController.sourceRect = self.shareButton.bounds;
    [self presentViewController:av animated:YES completion:nil];
}

@end

// Appends any community-post photo URLs found in a string (a node/element/renderer
// description) to `out`, in order, deduped by =s0-normalized form. Post attachment images
// carry a post-image marker (see ytlIsPostImageURLString), which distinguishes them from
// avatars/emoji/badges. NB 21.36.x dropped the old "fcrop64" directive -- do not re-hardcode it.
// This reads the post's model text, so it finds ALL images even ones not yet realized in
// the lazily-loaded carousel.
// Community-post ids ("Ugk…", base64-ish) are the per-post boundary inside an element's bytes.
// Needed because ONE element can carry several posts: a channel-home posts shelf
// (post_shelf_slim.eml-fe) packs ~6 posts' thumbnails together, and treating that as one group
// made tapping any image page all of them. A real single post (images_post_root_slim.eml-fe)
// carries exactly one id, repeated once per image -- so each image sits beside its owner.
static NSString *ytlPostIDNearestBefore(NSString *s, NSUInteger loc) {
    static NSCharacterSet *idChars;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *m = [NSMutableCharacterSet alphanumericCharacterSet];
        [m addCharactersInString:@"-_"];
        idChars = [m copy];
    });
    NSRange search = NSMakeRange(0, loc);
    NSString *best = nil;
    while (search.length) {
        NSRange r = [s rangeOfString:@"Ugk" options:NSBackwardsSearch range:search];
        if (r.location == NSNotFound) break;
        NSUInteger end = r.location;
        while (end < loc && [idChars characterIsMember:[s characterAtIndex:end]]) end++;
        NSUInteger len = end - r.location;
        if (len >= 20) { best = [s substringWithRange:NSMakeRange(r.location, len)]; break; }
        search = NSMakeRange(0, r.location);   // too short to be an id; keep looking back
    }
    return best;
}

// Record what we scraped as one group PER POST rather than one group per element.
static void ytlRecordImageGroupsSplitByPost(NSString *s, NSArray<NSURL *> *found) {
    NSMutableDictionary<NSString *, NSMutableArray<NSURL *> *> *byPost = [NSMutableDictionary dictionary];
    NSMutableArray<NSURL *> *unowned = [NSMutableArray array];

    for (NSURL *u in found) {
        // `found` holds =s0-normalised URLs; the part before the first '=' is the stable id we
        // can locate back in the raw bytes.
        NSString *key = [[u.absoluteString componentsSeparatedByString:@"="] firstObject];
        NSRange at = key.length ? [s rangeOfString:key] : NSMakeRange(NSNotFound, 0);
        NSString *pid = (at.location == NSNotFound) ? nil : ytlPostIDNearestBefore(s, at.location);
        if (!pid) { [unowned addObject:u]; continue; }
        NSMutableArray<NSURL *> *g = byPost[pid];
        if (!g) { g = [NSMutableArray array]; byPost[pid] = g; }
        [g addObject:u];
    }

    for (NSArray<NSURL *> *g in byPost.allValues)
        if (g.count >= 2) ytlRecordImageGroup(g);

    // No post id anywhere: an older/other layout. Fall back to the previous all-in-one behaviour
    // so we do not regress those, but only when nothing was attributable -- a MIX means the ids
    // are present and the leftovers genuinely belong to no post.
    if (byPost.count == 0 && unowned.count >= 2) {
        YTLLogW(YTLCatPost, @"POSTSPLIT fallback: no post id found, grouping %lu as one",
                 (unsigned long)unowned.count);
        ytlRecordImageGroup(unowned);
    } else if (byPost.count) {
        YTLLogD(YTLCatPost, @"POSTSPLIT split %lu imgs into %lu post(s)%@",
                 (unsigned long)found.count, (unsigned long)byPost.count,
                 unowned.count ? [NSString stringWithFormat:@" (+%lu unowned)", (unsigned long)unowned.count] : @"");
    }
}

static void ytlAddPhotoURLsFromString(NSString *s, NSMutableArray<NSURL *> *out) {
    if (s.length == 0) return;
    NSScanner *sc = [NSScanner scannerWithString:s];
    sc.charactersToBeSkipped = nil;
    NSCharacterSet *stops = [NSCharacterSet characterSetWithCharactersInString:@" \t\n\r\f\"'<>(){}[]\\|,;"];
    while (![sc isAtEnd]) {
        if (![sc scanUpToString:@"https://" intoString:NULL]) break;
        NSString *candidate = nil;
        if (![sc scanUpToCharactersFromSet:stops intoString:&candidate] || candidate.length == 0) continue;
        if (![candidate containsString:@"ggpht.com"] && ![candidate containsString:@"googleusercontent.com"]) continue;
        if (!ytlIsPostImageURLString(candidate)) continue; // exclude avatars/badges
        if (out.count >= 30) break;
        NSString *norm = ytMaxResURLString(candidate);
        BOOL dup = NO;
        for (NSURL *u in out) { if ([ytMaxResURLString(u.absoluteString) isEqualToString:norm]) { dup = YES; break; } }
        if (!dup) { NSURL *nu = [NSURL URLWithString:norm]; if (nu) [out addObject:nu]; }
    }
}


// Opens the gallery for the tapped image. If a multi-image group containing it was cached
// at feed time (from the elementRenderer's EML bytes), pages the whole ordered group
// starting on the tapped image; otherwise shows just the tapped image.
static void ytlPresentGallery(NSURL *tapped, UIViewController *host) {
    if (!tapped) return;
    NSString *tappedNorm = ytMaxResURLString(tapped.absoluteString);
    NSMutableArray<NSURL *> *all = [NSMutableArray array];
    NSInteger idx = 0;

    NSArray<NSString *> *group = ytlImageGroupContaining(tappedNorm);
    YTLLogD(YTLCatPost, @"POSTTAP group=%lu cached=%lu | tapped=%@", (unsigned long)group.count,
             (unsigned long)gYTLImageGroups.count, tappedNorm);
    if (group.count >= 2) {
        for (NSString *g in group) { NSURL *u = [NSURL URLWithString:g]; if (u) [all addObject:u]; }
        NSInteger gi = [group indexOfObject:tappedNorm];
        idx = (gi == NSNotFound) ? 0 : gi;
    } else {
        [all addObject:([NSURL URLWithString:tappedNorm] ?: tapped)];
    }
    YTLLogD(YTLCatPost, @"gallery: group=%lu total=%lu index=%ld", (unsigned long)group.count, (unsigned long)all.count, (long)idx);
    [YTLImageViewer presentWithURLs:all index:idx from:host];
}

// Matches the post CONTENT container(s) — not the backstage action buttons
// (post_menu_button / comment_button / like_button / dislike_button, which also contain
// "backstage"). YouTube added an outer "id.ui.backstage.post" wrapper alongside the older
// "id.ui.backstage.original_post"; the identifier is printed as "…post>"/"…original_post>"
// in the node description, so we match with the trailing '>' to exclude the "…post_*" buttons.
// DRIFT ALARM for EML/server identifiers.
//
// The expensive failure is always the same shape: a matcher quietly stops matching and the
// feature dies in silence, because we only ever log the SUCCESS path. "Copy post text" was dead
// for a whole YouTube release that way, and the only instrument that ever reported it was a
// human saying it did not work.
//
// So: when something is clearly OF THE FAMILY we care about (its description mentions
// "backstage", "comment_cell", ...) but none of our specific fragments matched, that is drift,
// and we say so AT WARN -- the level section 9 reserves for exactly this, and the level that
// survives into release. Crucially we log the REAL description, so the next spelling is handed
// to us instead of guessed at; adding it is then a one-line change.
//
// Deduped per distinct identifier, because this sits on a feed path that runs per cell per
// scroll. Gated on the runtime log level and NOT on a compile flag, so a shipped build can be
// swept by raising logLevel (section 9: the PiP freeze was only ever caught that way).
static void ytlDriftWarn(YTLLogCat cat, NSString *family, NSString *desc, NSString *where) {
    if (!ytlLogEnabled(YTLLogLevelWarn, cat)) return;
    static NSMutableSet<NSString *> *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });
    // The description carries pointers and geometry that differ per instance; key on the
    // identifier-looking fragment only, or every cell logs as "new". Falling back to the family
    // string means we could not find a token at all -- the report is then still worth making,
    // but it names a family rather than a replacement spelling.
    NSString *tok = ytlIdentifierToken(desc);
    NSString *key = tok ?: family;
    @synchronized (seen) {
        if ([seen containsObject:key]) return;
        [seen addObject:key];
    }
    YTLLogW(cat, @"DRIFT %@: '%@' looks like %@ but no fragment matched -- identifier is now "
                 @"'%@'; add it to the matcher", where, key, family, key);
}

// The last four inline exact-match identifiers, converted.
//
// The robustness win here is substring-on-the-distinctive-token instead of equality on a full
// identifier: a prefix or suffix change (id.ui.* wrappers, .view -> .container) then survives.
// A drift alarm is added ONLY where a weaker family signal is specific enough to mean something.
// For playall / action_bar / card_list there is no residual family once the broad match is in
// place -- any "family" test loose enough to fire would fire on dozens of unrelated buttons, and
// an alarm that cries wolf gets ignored, which is worse than no alarm.
static BOOL ytlIsStatementBanner(NSString *ident) {
    if (!ident) return NO;
    BOOL hit = [ident containsString:@"statement_banner"];
    if (!hit && [ident containsString:@"statement"] && [ident containsString:@"banner"])
        ytlDriftWarn(YTLCatAds, @"the statement banner", ident, @"ytlIsStatementBanner");
    return hit;
}

static BOOL ytlIsPaidContentOverlay(NSString *ident) {
    if (!ident) return NO;
    BOOL hit = [ident containsString:@"paid_content"] || [ident containsString:@"paid_product"];
    if (!hit && [ident containsString:@"paid"])
        ytlDriftWarn(YTLCatPlayer, @"the paid-content overlay", ident, @"ytlIsPaidContentOverlay");
    return hit;
}

static BOOL ytlIsPlayAllButton(NSString *ident) {
    return ident && [ident containsString:@"playall"];
}

static BOOL ytlIsScrollableActionBar(NSString *ident) {
    return ident && [ident containsString:@"scrollable_action_bar"];
}

static BOOL ytlIsHorizontalCardList(NSString *desc) {
    return desc && ([desc containsString:@"horizontal_card_list"] || [desc containsString:@"card_list_shelf"]);
}

// Comment-side equivalents of ytlDescIsPost. Same reasoning, same alarm: these identifiers are
// server-delivered and WILL drift, and a silent non-match is how a feature dies unnoticed.
static BOOL ytlDescIsComment(NSString *desc) {
    if (!desc) return NO;
    BOOL hit = [desc containsString:@"id.ui.comment_cell"] ||
               [desc containsString:@"comment_thread"] ||
               [desc containsString:@"id.ui.comment."];
    if (!hit && [desc containsString:@"comment"] && ![desc containsString:@"comment_button"])
        ytlDriftWarn(YTLCatPost, @"a comment cell", desc, @"ytlDescIsComment");
    return hit;
}

// The text label INSIDE a comment. Exact equality on one spelling was the old test.
static BOOL ytlIsCommentLabelIdentifier(NSString *ident) {
    if (!ident) return NO;
    BOOL hit = [ident isEqualToString:@"id.comment.content.label"] ||
               [ident hasPrefix:@"id.comment.content"] ||
               [ident hasPrefix:@"id.ui.comment.content"];
    if (!hit && [ident containsString:@"comment"] && [ident containsString:@"label"])
        ytlDriftWarn(YTLCatPost, @"the comment text label", ident, @"ytlIsCommentLabelIdentifier");
    return hit;
}

static BOOL ytlDescIsPost(NSString *desc) {
    if (!desc) return NO;
    BOOL hit = [desc containsString:@"id.ui.backstage.post>"] ||
               [desc containsString:@"id.ui.backstage.original_post>"] ||
               [desc containsString:@"post_base_wrapper"] ||
               [desc containsString:@"sharedpost"];
    // Family signal deliberately looser than the test above: anything backstage-ish that we
    // then failed to recognise is the exact event worth hearing about. The "post_" guard keeps
    // the action buttons (post_menu_button, ...) from crying drift -- they are MEANT not to match.
    if (!hit && [desc containsString:@"backstage"] && ![desc containsString:@"backstage.post_"])
        ytlDriftWarn(YTLCatPost, @"a post container", desc, @"ytlDescIsPost");
    return hit;
}

// -- POST: inject image actions into the native ⋯ menu (companion to the long-press) ----------
// ELM RE (2026-08-07 device trace) confirmed a community post's ⋯ (post_menu_button) funnels
// through the same -[YTMenuController actionsForRenderers:…] we use for the queue, with a backstage
// entry renderer. Stock YouTube gives post images NO interaction, so this is purely additive: the
// custom long-press stays as primary/fallback, and we ALSO surface Open/Save/Copy in the ⋯ menu so
// the feature survives the gesture layer breaking. Image extraction is unchanged (marker node walk
// + feed-time cache); only the delivery path is added.

// Climb from the menu anchor (the ⋯ button view) to the enclosing post CONTENT container node.
// ytlDescIsPost matches "…post>"/"…original_post>" (not "…post_menu_button>"), so it skips the
// button itself and lands on the container; keepalive_node is YouTube's own ASDK back-ref.
static id ytlPostContainerForAnchorView(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        if (ytlDescIsPost([v description]) && [v respondsToSelector:@selector(keepalive_node)]) {
            id node = [(id)v keepalive_node];
            if (node) return node;
        }
    }
    return nil;
}

// First ATTACHED post image in the subtree — filters out author avatars / badges without needing
// a finger location (the ⋯ button isn't on an image). ytlPresentGallery then pages the full
// cached group from that URL. Shares ytlIsPostImageURLString with the feed-time scan so both
// paths agree on what an attachment looks like; hard-coding "fcrop64" here broke the ⋯ menu's
// "Open Image" on 21.36.x the same way it broke the cache.
static NSURL *ytlPostImageURLInNode(ASDisplayNode *node, int depth) {
    if (!node || depth > 12) return nil;
    NSURL *own = nodeImageURL(node);
    if (own && ytlIsPostImageURLString(own.absoluteString)) return own;
    for (ASDisplayNode *child in node.yogaChildren) { NSURL *u = ytlPostImageURLInNode(child, depth + 1); if (u) return u; }
    if ([node respondsToSelector:@selector(subnodes)]) {
        for (ASDisplayNode *child in [node valueForKey:@"subnodes"]) { NSURL *u = ytlPostImageURLInNode(child, depth + 1); if (u) return u; }
    }
    return nil;
}

// Resolve a post's first attached image WITHOUT a view tree. On the Posts detail page and the
// Community tab the ⋯ anchor is a bare YTQTMButton whose ancestors carry no keepalive_node (device
// trace 2026-08-07: `menu-post-miss anchor=YTQTMButton`, zero ka-node lines) — so the feed's
// view-climb finds nothing there. But the menu hook still hands us the post's `entry` renderer; its
// EML bytes hold the same fcrop64 image URLs we scan at feed time. Reading elementData also re-enters
// our elementData hook, which caches the multi-image group, so ytlPresentGallery still pages the set.
// `elementData` lives on YTIElementRenderer but isn't in the imported header (the elementData hook
// works only because Logos doesn't need a declaration). Declare the selector via a throwaway protocol
// so we can send it to the id-typed entry after a respondsToSelector: guard, with no compile warning.
@protocol YTLElementDataProviding <NSObject>
- (NSData *)elementData;
@end
static NSURL *ytlPostImageURLFromEntry(id entry) {
    if (!entry) return nil;
    NSString *s = nil;
    if ([entry respondsToSelector:@selector(elementData)]) {
        NSData *data = [(id<YTLElementDataProviding>)entry elementData];
        if ([data isKindOfClass:[NSData class]] && data.length && data.length < 600000)
            s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding]; // lossless byte->char
    }
    if (!s) s = [entry description];
    if (!ytlStringHasPostImageMarker(s)) return nil;                  // fast reject: videos / text-only posts
    NSMutableArray<NSURL *> *found = [NSMutableArray array];
    ytlAddPhotoURLsFromString(s, found);
    if (found.count >= 2) ytlRecordImageGroupsSplitByPost(s, found);
    return found.firstObject;
}

static id ytlInjectPostActions(id actions, UIView *fromView, id entry) {
    if (!ytlBool(@"postManager") || ![actions isKindOfClass:[NSArray class]]) return actions;
    id container = ytlPostContainerForAnchorView(fromView);
    NSURL *URL = container ? ytlPostImageURLInNode((ASDisplayNode *)container, 0) : nil;
// Declared under the SAME condition as the line that reads it. It used to be YTL_POST_DEBUG,
// which matched its old YTLDBG consumer exactly -- but YTLLogD is gated on the log floor, and
// FLAG_DEBUG=1 raises that floor without defining YTL_POST_DEBUG. The two conditions drifted
// apart the moment the log call was migrated, and only the flag build noticed.
#if YTL_LOG_FLOOR >= YTL_LVL_DEBUG
    NSString *via = URL ? @"container" : @"entry";   // which source resolved it (for the trace below)
#endif
    if (!URL) URL = ytlPostImageURLFromEntry(entry);                  // Posts-detail / Community fallback
    if (!URL) return actions;                                         // not a post menu, or text-only (Community miss is probed separately)
    UIViewController *host = [%c(YTUIUtils) topViewControllerForPresenting];
    NSMutableArray *out = [actions mutableCopy];
    [out addObject:[%c(YTActionSheetAction) actionWithTitle:@"Open Image" iconImage:YTImageNamed(@"yt_outline_image_24pt") style:0 handler:^{ ytlPresentGallery(URL, host); }]];
    [out addObject:[%c(YTActionSheetAction) actionWithTitle:LOC(@"SaveCurrentImage") iconImage:YTImageNamed(@"yt_outline_image_24pt") style:0 handler:^{ downloadImageFromURL(host, URL, YES); }]];
    [out addObject:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyCurrentImage") iconImage:YTImageNamed(@"yt_outline_library_image_24pt") style:0 handler:^{ downloadImageFromURL(host, URL, NO); }]];
    YTLLogD(YTLCatMenu, @"menu-post: appended Open/Save/Copy via=%@ url=%@", via, URL);
    return out;
}

%hook _ASDisplayView
- (void)setKeepalive_node:(id)arg1 { YTLFIRE("_ASDisplayView", "setKeepalive_node:");
    %orig;

    NSString *desc = [self description];

    // NOTE: the old per-cell "keepalive post-like (match=%d)" trace lived here. It fired ~6 lines
    // per backstage cell on every setKeepalive_node: (i.e. constantly while scrolling), flooding
    // the log and truncating it before the events we actually care about (menu-queue/menu-post).
    // Its question — "does ytlDescIsPost() still match these cells?" — is long settled, so it's
    // retired. The menu-path probes in ytlInjectPostActions are the signal now.

    // This was a two-row table of {selector-name, identifier, flag} walked with
    // NSSelectorFromString. For two entries the indirection bought nothing and cost something
    // real: it hid the comment identifier from tools/idlint.py, which can only see a literal
    // handed straight to containsString:. So this attach site matched the ONE spelling
    // "id.ui.comment_cell" while the capture site that feeds it (search copiedComment) went
    // through ytlDescIsComment and its three. Different predicates for the two halves of one
    // feature: drift the identifier and the gesture quietly stops attaching, the capture
    // matcher is then never called on that cell, and the drift alarm built for exactly this
    // never fires. That is how "Copy post text" died for a whole release.
    //
    // Note the two identifiers are NOT the same kind of thing, which is why only one gets a
    // matcher. "ELMImageNode-View" is ASDK's runtime-generated backing-view class name -- ours,
    // client-side, and no server change can rename it. "id.ui.comment_cell" is server-delivered
    // EML and drifts on YouTube's schedule.
    //
    // At most one gesture attaches and the profile photo wins: that was the old loop's `break`,
    // kept deliberately.
    if (ytlBool(@"saveProfilePhoto") && [desc containsString:@"ELMImageNode-View"]) {
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(savePFP:)];
        ytlConfigureLongPress(longPress);
        [self addGestureRecognizer:longPress];
    } else if (ytlBool(@"commentManager") && ytlDescIsComment(desc)) {
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(commentManager:)];
        ytlConfigureLongPress(longPress);
        [self addGestureRecognizer:longPress];
    }

    // Community post: attach the long-press action menu (Open Image / Save / Copy). We
    // deliberately do NOT hook the tap — YouTube's feed now opens the post detail on a cell
    // tap (a lazily-added recognizer on the "id.ui.backstage.post" wrapper), and fighting it
    // is unreliable; the paid YTLite 5.x also opens its viewer from this long-press menu.
    if (ytlBool(@"postManager") && ytlDescIsPost(desc)) {
        // setKeepalive_node: is called repeatedly on reused cells; only attach once per view.
        BOOL already = NO;
        for (UIGestureRecognizer *gr in self.gestureRecognizers) {
            if ([gr.name isEqualToString:@"YTLPost"]) { already = YES; break; }
        }
        if (!already) {
            UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(postManager:)];
            ytlConfigureLongPress(longPress);
            longPress.name = @"YTLPost";
            [self addGestureRecognizer:longPress];
        }
    }

    // (Queue no longer attaches a long-press gesture here. The "Add to queue" row is injected
    // into YouTube's OWN ⋯/long-press menu via -[YTMenuController actionsForRenderers:] above,
    // which reaches every surface — incl. the channel-Videos grid this gesture never could.)
}

%new
- (void)savePFP:(UILongPressGestureRecognizer *)sender {
    if (sender.state == UIGestureRecognizerStateBegan) {

        ASNetworkImageNode *imageNode = (ASNetworkImageNode *)self.keepalive_node;
        NSString *URLString = imageNode.URL.absoluteString;
        if (URLString) {
            NSRange sizeRange = [URLString rangeOfString:@"=s"];
            if (sizeRange.location != NSNotFound) {
                NSRange dashRange = [URLString rangeOfString:@"-" options:0 range:NSMakeRange(sizeRange.location, URLString.length - sizeRange.location)];
                if (dashRange.location != NSNotFound) {
                    NSString *newURLString = [URLString stringByReplacingCharactersInRange:NSMakeRange(sizeRange.location + 2, dashRange.location - sizeRange.location - 2) withString:@"1024"];
                    NSURL *PFPURL = [NSURL URLWithString:newURLString];

                    UIImage *image = [UIImage imageWithData:[NSData dataWithContentsOfURL:PFPURL]];
                    if (image) {
                        YTDefaultSheetController *sheetController = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:nil];
    
                        // Was: UIImageWriteToSavedPhotosAlbum + an UNCONDITIONAL "Saved" toast.
                        // That API needs NSPhotoLibraryAddUsageDescription, which this app's
                        // Info.plist does not have (AGENTS.md 6), so it failed silently while
                        // telling the user it had worked -- the worst combination. Route through
                        // downloadImageFromURL, which asks for read-write auth, saves the
                        // ORIGINAL bytes via addResourceWithType:, and reports the real outcome.
                        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"SaveProfilePicture") iconImage:YTImageNamed(@"yt_outline_image_24pt") style:0 handler:^ {
                            downloadImageFromURL(self.keepalive_node.closestViewController, PFPURL, YES);
                        }]];

                        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyProfilePicture") iconImage:YTImageNamed(@"yt_outline_library_image_24pt") style:0 handler:^ {
                            [UIPasteboard generalPasteboard].image = image;
                            [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"Copied") firstResponder:self.keepalive_node.closestViewController] send];
                        }]];

                        [sheetController presentFromViewController:self.keepalive_node.closestViewController animated:YES completion:nil];
                    }
                }
            }
        }
    }
}

%new
- (void)postManager:(UILongPressGestureRecognizer *)sender {
    if (sender.state != UIGestureRecognizerStateBegan) return;
    if (ytlEnclosingScrollActive(self)) return; // ignore holds that begin a scroll
#if defined(YTL_POST_DEBUG)
    ytlDumpRecognizers(self, @"before");
#endif
    ytlSuppressAncestorTaps(self); // don't let the finger-lift also open the post
#if defined(YTL_POST_DEBUG)
    ytlDumpRecognizers(self, @"after");
#endif
    ELMContainerNode *containerNode = (ELMContainerNode *)self.keepalive_node;
    NSString *text = containerNode.copiedComment;
    // The image under the finger — the long-press location is valid because the touch is
    // still down. Fall back to a captured URL, then the first image in the post's subtree.
    NSURL *URL = ytlImageURLForView(self, [sender locationInView:self])
                 ?: containerNode.copiedURL
                 ?: findImageURLInNode((ASDisplayNode *)containerNode, 0);

    YTDefaultSheetController *sheetController = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:nil];

    if (URL) {
        // Open the actual full-resolution attached image (paged gallery for multi-image
        // posts) — not a screenshot of the post.
        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:@"Open Image" iconImage:YTImageNamed(@"yt_outline_image_24pt") style:0 handler:^ {
            ytlPresentGallery(URL, containerNode.closestViewController);
        }]];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"SaveCurrentImage") iconImage:YTImageNamed(@"yt_outline_image_24pt") style:0 handler:^ {
            downloadImageFromURL(containerNode.closestViewController, URL, YES);
        }]];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyCurrentImage") iconImage:YTImageNamed(@"yt_outline_library_image_24pt") style:0 handler:^ {
            downloadImageFromURL(containerNode.closestViewController, URL, NO);
        }]];
    }

    // Say something when there is nothing to copy. The old handler was `if (text) { copy }` with
    // no else, so once the container identifier drifted this row became a button that did
    // *nothing at all* -- no toast, no log, no clue. The feature was dead for a whole YouTube
    // release and the only symptom was a user saying "I can't copy text in posts". A silent
    // failure is the expensive kind; a Warn here names the drift the moment it happens again.
    [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyPostText") iconImage:YTImageNamed(@"yt_outline_message_bubble_right_24pt") style:0 handler:^ {
        if (text.length) {
            [UIPasteboard generalPasteboard].string = text;
            YTLLogI(YTLCatPost, @"copied post text (%lu chars)", (unsigned long)text.length);
            [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"Copied") firstResponder:containerNode.closestViewController] send];
        } else {
            YTLLogW(YTLCatPost, @"copy post text: nothing captured -- the post container identifier "
                                @"probably drifted again; check ytlDescIsPost against the live node description");
            [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"NothingToCopy") firstResponder:containerNode.closestViewController] send];
        }
    }]];

    [sheetController presentFromViewController:containerNode.closestViewController animated:YES completion:nil];
}

// The one entry point for the whole queue: hold a feed video and up comes our menu
%new
- (void)commentManager:(UILongPressGestureRecognizer *)sender {
    if (sender.state == UIGestureRecognizerStateBegan) {
        if (ytlEnclosingScrollActive(self)) return;
        ELMContainerNode *containerNode = (ELMContainerNode *)self.keepalive_node;
        NSString *comment = containerNode.copiedComment;

        CALayer *layer = self.layer;
        UIColor *backgroundColor = containerNode.closestViewController.view.backgroundColor;

        YTDefaultSheetController *sheetController = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:nil];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyCommentText") iconImage:YTImageNamed(@"yt_outline_message_bubble_right_24pt") style:0 handler:^ {
            if (comment.length) {        // same silent-no-op shape as the post path above
                [UIPasteboard generalPasteboard].string = comment;
                YTLLogI(YTLCatPost, @"copied comment text (%lu chars)", (unsigned long)comment.length);
                [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"Copied") firstResponder:containerNode.closestViewController] send];
            } else {
                YTLLogW(YTLCatPost, @"copy comment text: nothing captured -- the cell matched "
                                    @"ytlDescIsComment at attach time but nothing was stored for it");
                [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"NothingToCopy") firstResponder:containerNode.closestViewController] send];
            }
        }]];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"SaveCommentAsImage") iconImage:YTImageNamed(@"yt_outline_image_24pt") style:0 handler:^ {
            genImageFromLayer(layer, backgroundColor, ^(UIImage *image) {
                [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                    PHAssetCreationRequest *request = [PHAssetCreationRequest creationRequestForAssetFromImage:image];
                    request.creationDate = [NSDate date];
                } completionHandler:^(BOOL success, NSError *error) {
                    NSString *message = success ? LOC(@"Saved") : [NSString stringWithFormat:LOC(@"%@: %@"), LOC(@"Error"), error.localizedDescription];
                    [[%c(YTToastResponderEvent) eventWithMessage:message firstResponder:containerNode.closestViewController] send];
                }];
            });
        }]];

        [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyCommentAsImage") iconImage:YTImageNamed(@"yt_outline_library_image_24pt") style:0 handler:^ {
            genImageFromLayer(layer, backgroundColor, ^(UIImage *image) {
                [UIPasteboard generalPasteboard].image = image;
                [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"Copied") firstResponder:containerNode.closestViewController] send];
            });
        }]];

        [sheetController presentFromViewController:containerNode.closestViewController animated:YES completion:nil];
    }
}
%end

// ============================================================================
// PIVOT BAR / TABS
//   tab removal, Explore re-add, indicators/labels, long-press manage, startup tab
// ============================================================================

// Remove Tabs
%hook YTPivotBarView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer { YTLFIRE("YTPivotBarView", "setRenderer:");
    NSMutableArray <YTIPivotBarSupportedRenderers *> *items = [renderer itemsArray];

    NSDictionary *identifiersToRemove = @{
        @"FEshorts": @[@(ytlBool(@"removeShorts")), @(ytlBool(@"reExplore"))],
        @"FEsubscriptions": @[@(ytlBool(@"removeSubscriptions"))],
        @"FEuploads": @[@(ytlBool(@"removeUploads"))],
        @"FElibrary": @[@(ytlBool(@"removeLibrary"))]
    };

    for (NSString *identifier in identifiersToRemove) {
        NSArray *removeValues = identifiersToRemove[identifier];
        BOOL shouldRemoveItem = [removeValues containsObject:@(YES)];

        NSUInteger index = [items indexOfObjectPassingTest:^BOOL(YTIPivotBarSupportedRenderers *renderer, NSUInteger idx, BOOL *stop) {
            if ([identifier isEqualToString:@"FEuploads"]) {
                return shouldRemoveItem && [[[renderer pivotBarIconOnlyItemRenderer] pivotIdentifier] isEqualToString:identifier];
            } else {
                return shouldRemoveItem && [[[renderer pivotBarItemRenderer] pivotIdentifier] isEqualToString:identifier];
            }
        }];

        if (index != NSNotFound) {
            [items removeObjectAtIndex:index];
        }
    }
    
    NSUInteger exploreIndex = [items indexOfObjectPassingTest:^BOOL(YTIPivotBarSupportedRenderers *renderers, NSUInteger idx, BOOL *stop) {
        return [[[renderers pivotBarItemRenderer] pivotIdentifier] isEqualToString:[%c(YTIBrowseRequest) browseIDForExploreTab]];
    }];

    if (exploreIndex == NSNotFound && (ytlBool(@"reExplore") || ytlBool(@"addExplore"))) {
        YTIPivotBarSupportedRenderers *exploreTab = [%c(YTIPivotBarRenderer) pivotSupportedRenderersWithBrowseId:[%c(YTIBrowseRequest) browseIDForExploreTab] title:LOC(@"Explore") iconType:292];
        [items insertObject:exploreTab atIndex:1];
    }

    %orig;
}
%end

// Hide Tab Bar Indicators
%hook YTPivotBarIndicatorView
- (void)setFillColor:(id)arg1 { YTLFIRE("YTPivotBarIndicatorView", "setFillColor:"); %orig(ytlBool(@"removeIndicators") ? [UIColor clearColor] : arg1); }
- (void)setBorderColor:(id)arg1 { YTLFIRE("YTPivotBarIndicatorView", "setBorderColor:"); %orig(ytlBool(@"removeIndicators") ? [UIColor clearColor] : arg1); }
%end

// Hide Tab Labels
%hook YTPivotBarItemView
- (void)setRenderer:(YTIPivotBarRenderer *)renderer { YTLFIRE("YTPivotBarItemView", "setRenderer:");
    %orig;

    if (ytlBool(@"removeLabels")) {
        [self.navigationButton setTitle:@"" forState:UIControlStateNormal];
        [self.navigationButton setSizeWithPaddingAndInsets:NO];
    }

    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(manageTab:)];
    longPress.minimumPressDuration = 0.3;
    if ([self.renderer.pivotIdentifier isEqualToString:@"FEwhat_to_watch"]) [self addGestureRecognizer:longPress];
}

%new
- (void)manageTab:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        ytlBool(@"removeLibrary") ? ytlSetBool(NO, @"removeLibrary") : ytlSetBool(YES, @"removeLibrary");
        [[[%c(YTHeaderContentComboViewController) alloc] init] refreshPivotBar];
        [[%c(YTToastResponderEvent) eventWithMessage:ytlBool(@"removeLibrary") ? LOC(@"LibraryRemoved") : LOC(@"LibraryAdded") firstResponder:self.delegate] send];
    }
}
%end

// Startup Tab
// Select a pivot tab, and SAY SO when it does not work. selectItemWithPivotIdentifier: returns
// void and fails silently on an identifier with no tab, so without this a retired browse ID
// presents as "the startup-tab setting does nothing" and nothing anywhere names the cause.
// Both verifying selectors were checked against the 21.36.6 method map before being used here.
static void ytlSelectPivot(YTPivotBarViewController *bar, NSString *want, NSString *why) {
    if (!want) return;
    if ([bar respondsToSelector:@selector(pivotBarItemForIdentifier:)] && ![bar pivotBarItemForIdentifier:want]) {
        YTLLogW(YTLCatCore, @"DRIFT %@: no pivot tab '%@' on this build -- YouTube retired or "
                            @"renamed that browse ID; the tab setting will appear to do nothing", why, want);
        return;                       // selecting it would be a no-op anyway
    }
    [bar selectItemWithPivotIdentifier:want];
    if ([bar respondsToSelector:@selector(selectedPivotIdentifier)]) {
        NSString *got = [bar selectedPivotIdentifier];
        if (got && ![got isEqualToString:want])
            YTLLogW(YTLCatCore, @"%@: asked for '%@' but the bar settled on '%@'", why, want, got);
        else
            YTLLogI(YTLCatCore, @"%@: selected '%@'", why, want);
    }
}

BOOL isTabSelected = NO;
%hook YTPivotBarViewController
- (void)viewDidAppear:(BOOL)animated { YTLFIRE("YTPivotBarViewController", "viewDidAppear:");
    %orig;

    if (!isTabSelected && !ytlBool(@"shortsOnlyMode")) {
        // Server browse IDs. All five are present in 21.36.6, but YouTube does retire tabs
        // (FElibrary became "You" on some builds) and the selection call is fire-and-forget:
        // hand it an identifier with no matching tab and it silently does nothing, which looks
        // exactly like "the startup-tab setting is broken" with nothing naming the cause.
        NSArray *pivotIdentifiers = @[@"FEwhat_to_watch", @"FEexplore", @"FEshorts", @"FEsubscriptions", @"FElibrary"];
        NSString *want = pivotIdentifiers[ytlClampIndex(ytlInt(@"pivotIndex"), pivotIdentifiers.count)];
        ytlSelectPivot(self, want, @"startup tab");
        isTabSelected = YES;
    }

    if (ytlBool(@"shortsOnlyMode")) {
        ytlSelectPivot(self, @"FEshorts", @"shorts-only mode");
        [self.parentViewController hidePivotBar];
    }
}
%end

%hook YTAppViewControllerImpl
- (void)showPivotBar { YTLFIRE("YTAppViewControllerImpl", "showPivotBar");
    if (!ytlBool(@"shortsOnlyMode")) {
        %orig;

        isOverlayShown = YES;
    }
}
%end

%hook YTReelWatchRootViewController
- (void)viewDidAppear:(BOOL)animated { YTLFIRE("YTReelWatchRootViewController", "viewDidAppear:");
    %orig;

    if (ytlBool(@"shortsOnlyMode")) {
        [self.navigationController.parentViewController hidePivotBar];
    }
}
%end

// ============================================================================
// ENGAGEMENT PANEL: COPY VIDEO INFO BUTTON
// ============================================================================

%hook YTEngagementPanelView
- (void)layoutSubviews { YTLFIRE("YTEngagementPanelView", "layoutSubviews");
    %orig;

    if (ytlBool(@"copyVideoInfo") && [self.panelIdentifier.identifierString isEqualToString:@"video-description-ep-identifier"]) {
        YTQTMButton *copyInfoButton = [%c(YTQTMButton) iconButton];
        copyInfoButton.accessibilityLabel = LOC(@"CopyVideoInfo");
        [copyInfoButton setTag:999];
        [copyInfoButton enableNewTouchFeedback];
        [copyInfoButton setImage:YTImageNamed(@"yt_outline_copy_24pt") forState:UIControlStateNormal];
        [copyInfoButton setTintColor:[UIColor labelColor]];
        [copyInfoButton setTranslatesAutoresizingMaskIntoConstraints:false];
        [copyInfoButton addTarget:self action:@selector(didTapCopyInfoButton:) forControlEvents:UIControlEventTouchUpInside];

        if (self.headerView && ![self.headerView viewWithTag:999]) {
            [self.headerView addSubview:copyInfoButton];

            [NSLayoutConstraint activateConstraints:@[
                [copyInfoButton.trailingAnchor constraintEqualToAnchor:self.headerView.trailingAnchor constant:-48],
                [copyInfoButton.centerYAnchor constraintEqualToAnchor:self.headerView.centerYAnchor],
                [copyInfoButton.widthAnchor constraintEqualToConstant:40.0],
                [copyInfoButton.heightAnchor constraintEqualToConstant:40.0],
            ]];
        }
    }
}

%new
- (void)didTapCopyInfoButton:(UIButton *)sender {
    // Use the tracked live player instead of a hardcoded parentViewController chain -- that
    // chain changed on newer YouTube and walking it hit an object with no -playerViewController
    // (unrecognized selector -> crash).
    YTPlayerViewController *playerVC = gYTLPlayer;
    if (!playerVC) return;
    // -playerResponse is NOT on YTPlayerViewController either (class-dump: it lives on the
    // overlay controllers / endpoint protos). Unguarded this aborts as soon as copyVideoInfo is
    // used. Prefer the overlay; fall back to the player VC only if it really does respond.
    id responseHolder = nil;
    if ([playerVC.activeVideoPlayerOverlay respondsToSelector:@selector(playerResponse)])
        responseHolder = playerVC.activeVideoPlayerOverlay;
    else if (ytlSafeResponds(playerVC, @selector(playerResponse), @"copyVideoInfo", YTL_SITE))
        responseHolder = playerVC;
    if (!responseHolder) return;

    YTPlayerResponse *response = [responseHolder playerResponse];
    NSString *title = response.playerData.videoDetails.title;
    NSString *shortDescription = response.playerData.videoDetails.shortDescription;

    YTDefaultSheetController *sheetController = [%c(YTDefaultSheetController) sheetControllerWithParentResponder:nil];

    [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyTitle") iconImage:YTImageNamed(@"yt_outline_text_box_24pt") style:0 handler:^ {
        [UIPasteboard generalPasteboard].string = title;
        [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"Copied") firstResponder:self.resizeDelegate] send];
    }]];

    [sheetController addAction:[%c(YTActionSheetAction) actionWithTitle:LOC(@"CopyDescription") iconImage:YTImageNamed(@"yt_outline_message_bubble_right_24pt") style:0 handler:^ {
        [UIPasteboard generalPasteboard].string = shortDescription;
        [[%c(YTToastResponderEvent) eventWithMessage:LOC(@"Copied") firstResponder:self.resizeDelegate] send];
    }]];

    [sheetController presentFromViewController:self.resizeDelegate animated:YES completion:nil];
}
%end

// ============================================================================
// SPEEDMASTER (long-press to temporarily change playback speed)
// ============================================================================

CGFloat rateBeforeSpeedmaster = 1.0;

static void manageSpeedmasterYTLite(UILongPressGestureRecognizer *gesture, YTMainAppVideoPlayerOverlayViewController *delegate, YTInlinePlayerScrubUserEducationView *edu) {
    NSArray *speedLabels = @[@0, @2.0, @0.25, @0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0, @3.0, @4.0, @5.0];

    // Every object below is reached through an interface WE declare (YTLite.h) on a private
    // YouTube class, so each send compiles against any build and may be missing on this one.
    // This runs from a UIGestureRecognizer target, so an unguarded miss aborts the app from the
    // gesture machinery with nothing of ours obviously at fault in the report.
    if (!ytlSafeResponds(delegate, @selector(setPlaybackRate:), @"speedIndex", YTL_SITE)) return;

    YTLabel *label = ytlSafeValueForKey(edu, @"_userEducationLabel", @"speedIndex", YTL_SITE);
    if (ytlSafeResponds(edu, @selector(setLabelType:), @"speedIndex", YTL_SITE)) edu.labelType = 1;
    ytlSafeSetValue(label, [NSString stringWithFormat:@"%@: %@×", LOC(@"PlaybackSpeed"), speedLabels[ytlClampIndex(ytlInt(@"speedIndex"), speedLabels.count)]], @"text", @"speedIndex", YTL_SITE);

    BOOL canToggleEdu = ytlSafeResponds(edu, @selector(setVisible:), @"speedIndex", YTL_SITE);

    if (gesture.state == UIGestureRecognizerStateBegan) {
        rateBeforeSpeedmaster = ytlSafeResponds(delegate, @selector(currentPlaybackRate), @"speedIndex", YTL_SITE)
            ? delegate.currentPlaybackRate : 1.0;
        [delegate setPlaybackRate:[speedLabels[ytlClampIndex(ytlInt(@"speedIndex"), speedLabels.count)] floatValue]];
        if (canToggleEdu) [edu setVisible:YES];
    }

    else if (gesture.state == UIGestureRecognizerStateEnded) {
        [delegate setPlaybackRate:rateBeforeSpeedmaster];
        if (canToggleEdu) [edu setVisible:NO];
    }
}

%hook YTMainAppVideoPlayerOverlayView
- (void)setSeekAnywherePanGestureRecognizer:(id)arg1 { YTLFIRE("YTMainAppVideoPlayerOverlayView", "setSeekAnywherePanGestureRecognizer:");
    if (ytlInt(@"speedIndex") == 0) return %orig;

    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(speedmasterYtLite:)];
    longPress.minimumPressDuration = 0.3;
    if (ytlInt(@"speedIndex") != 0) [self addGestureRecognizer:longPress];
}

%new
- (void)speedmasterYtLite:(UILongPressGestureRecognizer *)gesture {
    YTInlinePlayerScrubUserEducationView *edu =
        ytlSafeResponds(self, @selector(scrubUserEducationView), @"speedIndex", YTL_SITE)
            ? self.scrubUserEducationView : nil;
    manageSpeedmasterYTLite(gesture, self.delegate, edu);
}
%end

%hook YTSpeedmasterController
- (void)speedmasterDidLongPressWithRecognizer:(UILongPressGestureRecognizer *)gesture { YTLFIRE("YTSpeedmasterController", "speedmasterDidLongPressWithRecognizer:");
    if (ytlInt(@"speedIndex") == 0) return;
    if (ytlInt(@"speedIndex") == 1) return %orig;

    YTMainAppVideoPlayerOverlayViewController *delegate = ytlSafeValueForKey(self, @"_delegate", @"speedIndex", YTL_SITE);
    id overlayView = ytlSafeResponds(delegate, @selector(videoPlayerOverlayView), @"speedIndex", YTL_SITE)
        ? delegate.videoPlayerOverlayView : nil;
    YTInlinePlayerScrubUserEducationView *edu =
        ytlSafeResponds(overlayView, @selector(scrubUserEducationView), @"speedIndex", YTL_SITE)
            ? (YTInlinePlayerScrubUserEducationView *)[overlayView scrubUserEducationView] : nil;
    manageSpeedmasterYTLite(gesture, delegate, edu);
}
%end

// ============================================================================
// SHARE LINK PRIVACY (strip YouTube's "si=" tracking identifier)
// ============================================================================
// YouTube stamps a per-share "si=" source identifier onto the links its own
// share sheet hands out. It ties the shared link back to the sharing account/
// session, so we drop it. This is the keep-YouTube's-share-sheet counterpart to
// nativeShare -- that option sidesteps the sheet entirely by rebuilding clean
// URLs from the share entity; this one leaves the sheet alone and scrubs the
// outbound link.
//
// There is no single choke point in YT 21.x -- the share paths diverged:
//   * "Copy link" is ELM-driven (ELMPBCopyToClipboardCommand) and lands the URL
//     on UIPasteboard as a plain STRING, so an NSURL-typed sharer hook never sees
//     it. We scrub it right at the clipboard, gated tightly to youtube links that
//     actually carry an "si" so nothing else on the pasteboard is disturbed.
//   * Messages / Mail still go through the legacy YT*Sharer composers, which hand
//     us the link as an NSURL argument -- we clean that too.
// Stripping an already-clean link is a no-op, so the overlapping coverage is safe.

@interface YTBaseSharer : NSObject @end
@interface YTCopyLinkSharer : YTBaseSharer @end
@interface YTEmailSharer : YTBaseSharer @end
@interface YTSystemActivityDialogSharer : YTBaseSharer @end
@interface YTTextMessageSharer : YTBaseSharer @end

// Core: drop the "si" query item from an NSURL. Pure -- no toggle/host gate.
static NSURL *ytlURLDropSi(NSURL *url) {
    NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSArray<NSURLQueryItem *> *items = comps.queryItems;
    if (items.count == 0) return url;
    NSMutableArray<NSURLQueryItem *> *kept = [NSMutableArray arrayWithCapacity:items.count];
    for (NSURLQueryItem *item in items)
        if ([item.name caseInsensitiveCompare:@"si"] != NSOrderedSame) [kept addObject:item];
    if (kept.count == items.count) return url;   // no "si" present -- leave it untouched
    comps.queryItems = kept.count ? kept : nil;  // nil drops the now-empty trailing "?"
    return comps.URL ?: url;
}

// Gated NSURL wrapper used by the legacy composer sharers.
static NSURL *ytlStrippedShareURL(NSURL *url) {
    return (ytlBool(@"noShareChunk") && url) ? ytlURLDropSi(url) : url;
}

// Gated string scrubber for the clipboard path. Touches only youtube links that
// carry an "si" param; handles it as first-and-only, first-of-many, or a later
// param so no stray "?"/"&" is left behind.
// AUDIT (privacy, not complexity): the pasteboard hooks used to log the full value they were
// handed. That is EVERY clipboard write in the app, not just the share links we care about --
// comment drafts, search text, whatever the user copies -- written to a file we later pull off
// the device. Instrumented builds only, but we already learned this lesson the expensive way
// when a sweep screenshotted a private conversation: collect the SHAPE, not the content.
//
// The one line that still prints a value is here, where we have established the string is a
// YouTube link carrying an si= token, and it prints only what changed.
static NSString *ytlStringStripSi(NSString *s) {
    if (!ytlBool(@"noShareChunk") || s.length == 0) return s;
    if ([s rangeOfString:@"si=" options:NSCaseInsensitiveSearch].location == NSNotFound) return s;
    if ([s rangeOfString:@"youtu" options:NSCaseInsensitiveSearch].location == NSNotFound) return s;
    static NSRegularExpression *reLead, *reAny; static dispatch_once_t once;
    dispatch_once(&once, ^{
        reLead = [NSRegularExpression regularExpressionWithPattern:@"\\?si=[^&#\\s]*&" options:NSRegularExpressionCaseInsensitive error:nil];
        reAny  = [NSRegularExpression regularExpressionWithPattern:@"[?&]si=[^&#\\s]*"  options:NSRegularExpressionCaseInsensitive error:nil];
    });
    NSMutableString *m = [s mutableCopy];
    [reLead replaceMatchesInString:m options:0 range:NSMakeRange(0, m.length) withTemplate:@"?"];  // "?si=x&rest" -> "?rest"
    [reAny  replaceMatchesInString:m options:0 range:NSMakeRange(0, m.length) withTemplate:@""];    // "?si=x" / "&si=x" -> ""
    if (m.length != s.length)
        YTLLogI(YTLCatShare, @"stripped si= from a youtube link (%lu -> %lu chars)",
                (unsigned long)s.length, (unsigned long)m.length);
    return [m copy];
}

// --- clipboard path (Copy link) ---
// The copy lands on UIPasteboard, but which setter YouTube uses isn't fixed, so
// we cover every write path that can carry a URL: plain string, url, their array
// forms, the typed value/data setters, and setItems:(options:). A pasteboard value
// can also be UTF-8 NSData rather than an NSString/NSURL, so ytlCleanPasteboardValue
// handles all three. All scrubbing routes through ytlStringStripSi, which no-ops on
// anything that isn't a youtube link carrying an "si" param.
static id ytlCleanPasteboardValue(id v) {
    if ([v isKindOfClass:[NSString class]]) {
        NSString *c = ytlStringStripSi(v);
        return [c isEqualToString:v] ? v : c;
    }
    if ([v isKindOfClass:[NSURL class]]) {
        NSString *abs = ((NSURL *)v).absoluteString;
        NSString *c = ytlStringStripSi(abs);
        return [c isEqualToString:abs] ? v : ([NSURL URLWithString:c] ?: v);
    }
    if ([v isKindOfClass:[NSData class]]) {
        NSString *s = [[NSString alloc] initWithData:v encoding:NSUTF8StringEncoding];
        if (!s) return v;
        NSString *c = ytlStringStripSi(s);
        return [c isEqualToString:s] ? v : ([c dataUsingEncoding:NSUTF8StringEncoding] ?: v);
    }
    return v;
}

static NSArray *ytlCleanPasteboardItems(NSArray<NSDictionary<NSString *, id> *> *items) {
    if (!ytlBool(@"noShareChunk") || items.count == 0) return items;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:items.count];
    BOOL changed = NO;
    for (NSDictionary<NSString *, id> *item in items) {
        NSMutableDictionary *d = [item mutableCopy];
        for (NSString *type in item) {
            id nv = ytlCleanPasteboardValue(item[type]);
            if (nv != item[type]) { d[type] = nv; changed = YES; }
        }
        [out addObject:d];
    }
    return changed ? out : items;
}

// UIPasteboard is a CLASS CLUSTER: [UIPasteboard generalPasteboard] returns a
// private _UIConcretePasteboard whose setters override the public class's, so
// instance hooks on UIPasteboard itself never fire for the real object (confirmed
// on YT 21.25.5 via the generalPasteboard class probe). Hook the concrete class.
@interface _UIConcretePasteboard : UIPasteboard @end

%hook _UIConcretePasteboard
- (void)setString:(NSString *)string { YTLFIRE("_UIConcretePasteboard", "setString:");
    YTLLogT(YTLCatShare, @"PB setString: %lu chars", (unsigned long)string.length);
    %orig(ytlStringStripSi(string));
}
- (void)setObjects:(NSArray *)objects { YTLFIRE("_UIConcretePasteboard", "setObjects:");
    YTLLogT(YTLCatShare, @"PB setObjects: %lu item(s)", (unsigned long)objects.count);
    if (!ytlBool(@"noShareChunk") || objects.count == 0) return %orig;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:objects.count];
    for (id o in objects) [out addObject:ytlCleanPasteboardValue(o)];
    %orig(out);
}
- (void)setStrings:(NSArray<NSString *> *)strings { YTLFIRE("_UIConcretePasteboard", "setStrings:");
    YTLLogT(YTLCatShare, @"PB setStrings: %lu item(s)", (unsigned long)strings.count);
    if (!ytlBool(@"noShareChunk") || strings.count == 0) return %orig;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:strings.count];
    for (NSString *s in strings) [out addObject:ytlStringStripSi(s)];
    %orig(out);
}
- (void)setURL:(NSURL *)url { YTLFIRE("_UIConcretePasteboard", "setURL:");
    YTLLogT(YTLCatShare, @"PB setURL: %@", url.host);          // host only -- the path can carry anything
    %orig((NSURL *)ytlCleanPasteboardValue(url));
}
- (void)setURLs:(NSArray<NSURL *> *)urls { YTLFIRE("_UIConcretePasteboard", "setURLs:");
    YTLLogT(YTLCatShare, @"PB setURLs: %lu item(s)", (unsigned long)urls.count);
    if (!ytlBool(@"noShareChunk") || urls.count == 0) return %orig;
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) [out addObject:ytlCleanPasteboardValue(u)];
    %orig(out);
}
- (void)setValue:(id)value forPasteboardType:(NSString *)pasteboardType { YTLFIRE("_UIConcretePasteboard", "setValue:forPasteboardType:");
    // Type only, never the value: this is whatever the user copied. The audit that fixed the
    // other setters missed these three; same rule applies.
    YTLLogT(YTLCatShare, @"PB setValue: forType:%@", pasteboardType);
    %orig(ytlCleanPasteboardValue(value), pasteboardType);
}
- (void)setData:(NSData *)data forPasteboardType:(NSString *)pasteboardType { YTLFIRE("_UIConcretePasteboard", "setData:forPasteboardType:");
    YTLLogT(YTLCatShare, @"PB setData(len=%lu) forType:%@", (unsigned long)data.length, pasteboardType);
    %orig((NSData *)ytlCleanPasteboardValue(data), pasteboardType);
}
- (void)setItems:(NSArray<NSDictionary<NSString *, id> *> *)items { YTLFIRE("_UIConcretePasteboard", "setItems:");
    YTLLogT(YTLCatShare, @"PB setItems: %lu item(s)", (unsigned long)items.count);
    %orig(ytlCleanPasteboardItems(items));
}
- (void)setItems:(NSArray<NSDictionary<NSString *, id> *> *)items options:(NSDictionary *)options { YTLFIRE("_UIConcretePasteboard", "setItems:options:");
    YTLLogT(YTLCatShare, @"PB setItems:options: %lu item(s)", (unsigned long)items.count);
    %orig(ytlCleanPasteboardItems(items), options);
}
%end

// --- composer / system-sheet path (Messages, Mail, iOS share sheet) ---
// These concrete sharers each carry their own IMP of shareObjectWithID:...:URL:...
// and may not call super, so we clean the URL arg on the base AND every subclass.
%hook YTBaseSharer
- (void)shareObjectWithID:(id)objectID shareType:(NSInteger)shareType URL:(NSURL *)url title:(NSString *)title successBlock:(id)successBlock errorBlock:(id)errorBlock { YTLFIRE("YTBaseSharer", "shareObjectWithID:shareType:URL:title:successBlock:errorBlock:");
    %orig(objectID, shareType, ytlStrippedShareURL(url), title, successBlock, errorBlock);
}
%end

%hook YTCopyLinkSharer
- (void)shareObjectWithID:(id)objectID shareType:(NSInteger)shareType URL:(NSURL *)url title:(NSString *)title successBlock:(id)successBlock errorBlock:(id)errorBlock { YTLFIRE("YTCopyLinkSharer", "shareObjectWithID:shareType:URL:title:successBlock:errorBlock:");
    %orig(objectID, shareType, ytlStrippedShareURL(url), title, successBlock, errorBlock);
}
%end

%hook YTEmailSharer
- (void)shareObjectWithID:(id)objectID shareType:(NSInteger)shareType URL:(NSURL *)url title:(NSString *)title successBlock:(id)successBlock errorBlock:(id)errorBlock { YTLFIRE("YTEmailSharer", "shareObjectWithID:shareType:URL:title:successBlock:errorBlock:");
    %orig(objectID, shareType, ytlStrippedShareURL(url), title, successBlock, errorBlock);
}
%end

%hook YTSystemActivityDialogSharer
- (void)shareObjectWithID:(id)objectID shareType:(NSInteger)shareType URL:(NSURL *)url title:(NSString *)title successBlock:(id)successBlock errorBlock:(id)errorBlock { YTLFIRE("YTSystemActivityDialogSharer", "shareObjectWithID:shareType:URL:title:successBlock:errorBlock:");
    %orig(objectID, shareType, ytlStrippedShareURL(url), title, successBlock, errorBlock);
}
%end

%hook YTTextMessageSharer
- (void)shareObjectWithID:(id)objectID shareType:(NSInteger)shareType URL:(NSURL *)url title:(NSString *)title successBlock:(id)successBlock errorBlock:(id)errorBlock { YTLFIRE("YTTextMessageSharer", "shareObjectWithID:shareType:URL:title:successBlock:errorBlock:");
    %orig(objectID, shareType, ytlStrippedShareURL(url), title, successBlock, errorBlock);
}
%end

// ============================================================================
// MISCELLANEOUS (RTL formatting fix, album-cover CDN host fix)
// ============================================================================

// Disable Right-To-Left Formatting
%hook NSParagraphStyle
+ (NSWritingDirection)defaultWritingDirectionForLanguage:(id)lang { YTLFIRE("NSParagraphStyle", "defaultWritingDirectionForLanguage:"); return ytlBool(@"disableRTL") ? NSWritingDirectionLeftToRight : %orig; }
+ (NSWritingDirection)_defaultWritingDirection { YTLFIRE("NSParagraphStyle", "_defaultWritingDirection"); return ytlBool(@"disableRTL") ? NSWritingDirectionLeftToRight : %orig; }
%end

// Fix Albums For Russian Users
static NSURL *newCoverURL(NSURL *originalURL) {
    NSDictionary <NSString *, NSString *> *hostsToReplace = @{
        @"yt3.ggpht.com": @"yt4.ggpht.com",
        @"yt3.googleusercontent.com": @"yt4.googleusercontent.com",
    };

    NSString *const replacement = hostsToReplace[originalURL.host];
    if (ytlBool(@"fixAlbums") && replacement) {
        NSURLComponents *components = [NSURLComponents componentsWithURL:originalURL resolvingAgainstBaseURL:NO];
        components.host = replacement;
        return components.URL;
    }
    return originalURL;
}

%hook YTImageSelectionStrategyImageURLs
- (id)initWithSelectedImageURL:(NSURL *)selectedImageURL updatedImageURL:(NSURL *)updatedImageURL { YTLFIRE("YTImageSelectionStrategyImageURLs", "initWithSelectedImageURL:updatedImageURL:");
    return %orig(newCoverURL(selectedImageURL), newCoverURL(updatedImageURL));
}
%end

// ============================================================================
// DYNAMIC-ANALYSIS TRACE (debug-only logging; see AGENTS.md §8)
// ============================================================================
// Standing harness for the recurring "what actually fires?" question. Modern YouTube
// funnels most user actions through a couple of central dispatchers -- ELM commands and
// command-responder events -- so tracing THOSE shows, in one log, which PATH a
// tap/copy/share/navigation takes (the exact thing that cost multiple round-trips on
// share, copy-link, and the queue). Note the ELM `command` is an opaque C++ pointer here,
// so this only proves the path fired; for the concrete command OBJECT and the ELM menu/
// touch machinery, use the dedicated ELM RE harness in ELMTrace.x (-DYTL_ELM_RE) and its
// map in ELM_RE.md. Each hook is a plain passthrough whose only effect is a YTLDBG line;
// YTLDBG compiles to nothing in release, so shipped builds get an inert passthrough and
// zero [YTLITE] output. Build with -DYTL_POST_DEBUG and read the `TRACE` lines.
//
// Deliberately NOT in a %group: a named group in this file disables the auto-%init of
// the ~100 ungrouped hooks (needs a matching bare %init;), and bricking the whole tweak
// isn't worth it for a diagnostic. Ungrouped passthroughs cost a negligible objc hop.

@interface ELMController : NSObject
// NB: `command` crosses the C++/ObjC boundary as a raw pointer (const void *), NOT an id —
// verified via `ipsw class-dump`. Introspecting it as an object here crashes.
- (void)handleCommand:(const void *)command;
- (void)handleCommand:(const void *)command additionalSenderState:(void *)state;
@end
@interface YTAccountScopedCommandResponderEvent : NSObject @end

// ELMController is a PROTOCOL, not a class -- re/ELM_RE.md said so on line 79 and we hooked it
// as a class anyway. There is no ELMController among the binary's 33406 classes, so Logos emitted
// a hook that could never bind and the entire step-0 ELM trace sat dead, looking correct in
// source the whole time. Exactly what AGENTS.md section 8 means by "it compiled, so nobody asked".
//
// Four classes implement the protocol and all four carry both selectors, so trace all four and
// name which one fired -- one global choke point does not exist here.
// The command crosses the C++/ObjC boundary as a const void *: declaring it (id) and messaging
// it crashes. Do not "fix" the type.
%hook ELMComponent
- (void)handleCommand:(const void *)command { YTLFIRE("ELMComponent", "handleCommand:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand ELMComponent"); %orig; }
- (void)handleCommand:(const void *)command additionalSenderState:(void *)state { YTLFIRE("ELMComponent", "handleCommand:additionalSenderState:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand+state ELMComponent"); %orig; }
%end

%hook ELMNodeController
- (void)handleCommand:(const void *)command { YTLFIRE("ELMNodeController", "handleCommand:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand ELMNodeController"); %orig; }
- (void)handleCommand:(const void *)command additionalSenderState:(void *)state { YTLFIRE("ELMNodeController", "handleCommand:additionalSenderState:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand+state ELMNodeController"); %orig; }
%end

%hook ELMReference
- (void)handleCommand:(const void *)command { YTLFIRE("ELMReference", "handleCommand:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand ELMReference"); %orig; }
- (void)handleCommand:(const void *)command additionalSenderState:(void *)state { YTLFIRE("ELMReference", "handleCommand:additionalSenderState:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand+state ELMReference"); %orig; }
%end

%hook ELMViewHostController
- (void)handleCommand:(const void *)command { YTLFIRE("ELMViewHostController", "handleCommand:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand ELMViewHostController"); %orig; }
- (void)handleCommand:(const void *)command additionalSenderState:(void *)state { YTLFIRE("ELMViewHostController", "handleCommand:additionalSenderState:"); YTLLogT(YTLCatCore, @"TRACE elm.handleCommand+state ELMViewHostController"); %orig; }
%end

%hook YTCommandResponderEvent
- (void)send { YTLFIRE("YTCommandResponderEvent", "send"); YTLLogT(YTLCatCore, @"TRACE responder.send  %@", [self class]); %orig; }
%end

%hook YTAccountScopedCommandResponderEvent
- (void)send { YTLFIRE("YTAccountScopedCommandResponderEvent", "send"); YTLLogT(YTLCatCore, @"TRACE responder.send(acct)  %@", [self class]); %orig; }
%end

%ctor {
    // Read logLevel/logCats before anything else can log. ytlLogEnabled() self-initialises too,
    // but doing it here means the very first line of a launch is already correctly gated rather
    // than relying on whichever hook happens to fire first.
    ytlLogRefreshSettings();
    YTLLogI(YTLCatCore, @"LibreYTLite %@ loaded", @(OS_STRINGIFY(TWEAK_VERSION)));

    // Start the QPATH tally ticker. No-op in release (the macro is ((void)0) there).
    ytlQPathStartReporting();

#if defined(YTL_FLAG_DEBUG)
    // Arm the flag-crash diagnostics BEFORE any hook runs: installs the uncaught-exception
    // handler (so an NSUnknownKeyException records which flag-gated paths had run) and loads
    // the sweep control file that lets the harness isolate one flag per launch.
    ytlFlagDiagStart();
#endif

    // PiP diagnostic: mark app background/foreground in the PiP log so the failure signature --
    // "APP -> background" with no following "didStart" -- is visible in the exported file.
    // ytlPipEvent no-ops the file write unless `pipDiagLog` is on.
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        // Snapshot PiP state at the moment of the home swipe. A "background (possible=1 active=0)"
        // NOT followed by a `didStart` = PiP failed to auto-start despite being possible -- the
        // residual failure (re-arming possible isn't enough). possible=0 here = the fix didn't
        // re-arm in time (a race). This is the line that pins a real failure.
        // Report BOTH handles. If these ever disagree while PiP is up, the re-arm was aiming at the
        // wrong object -- that disagreement is the whole reason the pointers are logged.
        // Read the globals inline: locals here would be "set but not used" in release, where Info
        // compiles to nothing (AGENTS.md section 9).
        YTLLogI(YTLCatPiP, @"════ APP → background ════ (possible=%d active=%d) touched=%p live=%p",
                gYTLPipController ? [gYTLPipController pictureInPicturePossible] : -1,
                gYTLPipController ? [gYTLPipController pictureInPictureActive] : -1,
                (void *)gYTLPipController, (void *)gYTLPipLive);
    }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationWillEnterForegroundNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        YTLLogI(YTLCatPiP, @"════ APP → foreground ════ (LibreYT %@)", @(OS_STRINGIFY(TWEAK_VERSION)));
        ytlPipRearm(gYTLPipController, @"app-foreground");   // automate the "return to the app" recovery: re-arm if stuck
    }];

    if (ytlBool(@"shortsOnlyMode") && (ytlBool(@"removeShorts") || ytlBool(@"reExplore"))) {
        ytlSetBool(NO, @"removeShorts");
        ytlSetBool(NO, @"reExplore");
    }

    if (!ytlBool(@"advancedMode") && !ytlBool(@"advancedModeReminder")) {
        ytlSetBool(YES, @"advancedModeReminder");

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            YTAlertView *alertView = [%c(YTAlertView) confirmationDialogWithAction:^{
                ytlSetBool(YES, @"advancedMode");
            }
            actionTitle:LOC(@"Yes")
            cancelTitle:LOC(@"No")];
            alertView.title = @"YTLite";
            alertView.subtitle = [NSString stringWithFormat:LOC(@"AdvancedModeReminder"), @"YTLite", LOC(@"Version"), LOC(@"Advanced")];
            [alertView show];
        });
    }
}
