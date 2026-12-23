#import "YTLLog.h"
#import <os/log.h>
#import <stdatomic.h>

static NSString *const kDefaultsSuiteName = @"com.dvntm.ytlite";

// Keep in sync with YTLLogCat. Short and lowercase so a line stays greppable and the common case
// ("show me only ads") is one obvious filter.
static const char *const kYTLLogCatNames[YTLCatCount] = {
    "core", "ads", "queue", "pip", "post",
    "menu", "share", "shorts", "player", "settings", "sideload", "hooks",
};

static const char *const kYTLLogLevelNames[] = { "OFF", "ERR", "WRN", "INF", "DBG", "TRC" };

// Cached gate. Read on EVERY log call including Trace, so it must not touch NSUserDefaults --
// a Trace site runs per feed element, and a defaults hit there would be a real cost for something
// that is usually switched off. ytlLogRefreshSettings() is what makes these change.
static _Atomic(uint8_t)  gLevel = YTLLogLevelOff;
static _Atomic(uint32_t) gCatMask = 0xFFFFFFFFu;
// The file sink runs on its own serial queue, and nothing else touches these two.
//
// It used to be a pthread mutex held across Foundation file I/O, with an open-seek-write-close
// per LINE. Two problems, one of them severe:
//
//  1. Cost. At Debug with every hook firing, that is thousands of synchronous file syscalls, each
//     one blocking whichever thread happened to log -- including the main thread, inside a hook,
//     inside YouTube's own call stack. On a slow target it stops looking like logging overhead
//     and starts looking like the app has hung, at near-zero CPU, because everything is parked in
//     I/O rather than burning cycles.
//  2. A lock held across Foundation calls is the classic deadlock shape: anything that file I/O
//     waits on which in turn logs is a cycle. The re-entry guard in ytlLogEmit stops the
//     SAME-thread case, and cannot stop the cross-thread one.
//
// A serial queue fixes both: callers never block, writes stay ordered, no lock is held across
// anything, and the handle is opened once instead of per line.
//
// The trade: lines still queued when the process dies are lost. That is acceptable precisely
// because os_log is emitted SYNCHRONOUSLY on the calling thread before we ever get here -- a live
// `log stream` still sees every line, including the last one before a crash. The file is the
// harness-pull convenience, not the crash-forensics path.
static dispatch_queue_t  gLogQ;
static NSFileHandle     *gLogFH;

static dispatch_queue_t ytlLogQueue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLogQ = dispatch_queue_create("com.dvntm.ytlite.log", DISPATCH_QUEUE_SERIAL); });
    return gLogQ;
}

static os_log_t ytlLogHandle(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.dvntm.ytlite", "ytlite"); });
    return log;
}

NSString *ytlLogFilePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        path = [docs stringByAppendingPathComponent:@"YTLite.log"];
    });
    return path;
}

void ytlLogRefreshSettings(void) {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kDefaultsSuiteName];
    // YTL_LOG_DEFAULT_LEVEL (YTLLog.h) is Off in release -- the levels are compiled in so a shipped
    // build CAN talk, but it stays quiet until asked -- and Trace in a debug build, so the existing
    // "build with -DYTL_POST_DEBUG and just read the log" workflow needs no setting flipped first.
    // registerDefaults registers the same macro, so whichever of the two paths answers first, the
    // answer matches.
    NSInteger fallback = YTL_LOG_DEFAULT_LEVEL;
    id raw = [d objectForKey:@"logLevel"];
    NSInteger level = raw ? [raw integerValue] : fallback;
    if (level < YTLLogLevelOff) level = YTLLogLevelOff;
    if (level > YTLLogLevelTrace) level = YTLLogLevelTrace;
    atomic_store(&gLevel, (uint8_t)level);

    id rawMask = [d objectForKey:@"logCats"];
    atomic_store(&gCatMask, rawMask ? (uint32_t)[rawMask unsignedIntValue] : 0xFFFFFFFFu);
}

BOOL ytlLogEnabled(YTLLogLevel level, YTLLogCat cat) {
    // One-shot init rather than requiring every entry point to remember to call refresh. %ctor
    // calls it too, but a hook can fire before that in an unlucky load order.
    //
    // NOT dispatch_once, and unlike YTLFIRE this one matters in RELEASE too. The refresh below
    // builds an NSUserDefaults suite, which consults the main bundle -- and Sideloading.x hooks
    // -[NSBundle bundleIdentifier] / -infoDictionary. If anything on that path logs, we re-enter
    // ytlLogEnabled with this same predicate still running, and dispatch_once traps on recursion.
    // The gate is the one function every single log call goes through, so making it unsafe to
    // re-enter makes the whole logger unsafe to call from any hook the logger itself depends on.
    //
    // Seed the compile-time default BEFORE reading, so a re-entrant line during the read is
    // judged against the right level instead of the Off that the static initialiser holds.
    //
    // This hazard was found by reading, not by observing it fire. See the honesty note on
    // YTLFIRE in YTLLog.h: the census-build launch crash that prompted the change is NOT fixed
    // by it and is still open.
    static atomic_flag inited = ATOMIC_FLAG_INIT;
    if (!atomic_flag_test_and_set(&inited)) {
        atomic_store(&gLevel, (uint8_t)YTL_LOG_DEFAULT_LEVEL);
        ytlLogRefreshSettings();
    }
    if (level > atomic_load(&gLevel)) return NO;
    if (cat >= YTLCatCount) return YES;              // unknown category: never silently swallow
    return (atomic_load(&gCatMask) & (1u << cat)) != 0;
}

// Append one line. Re-opened per write rather than holding a file handle: a closed file is a file
// that survives a hard crash, and the crash is usually the thing you wanted the log for.
static void ytlLogAppend(NSString *line) {
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return;
    // Hand off and return. The caller is inside a hook inside YouTube's call stack; it has no
    // business waiting on a disk.
    dispatch_async(ytlLogQueue(), ^{
        if (!gLogFH) {
            NSString *path = ytlLogFilePath();
            if (!path) return;
            if (![NSFileManager.defaultManager fileExistsAtPath:path])
                [[NSData data] writeToFile:path atomically:YES];
            gLogFH = [NSFileHandle fileHandleForWritingAtPath:path];
            [gLogFH seekToEndOfFile];
        }
        // Drop the handle on failure rather than wedging: the container can be replaced under a
        // running app (every reinstall gives a fresh one on the simulator), and a stale handle
        // would silently swallow every line from then on. Nil means "reopen next time".
        @try { [gLogFH writeData:data]; }
        @catch (__unused NSException *e) { gLogFH = nil; }
    });
}

void ytlLogEmit(YTLLogLevel level, YTLLogCat cat, const char *file, int line, NSString *message) {
    const char *lvl = (level <= YTLLogLevelTrace) ? kYTLLogLevelNames[level] : "???";
    const char *catName = (cat < YTLCatCount) ? kYTLLogCatNames[cat] : "?";

    // RE-ENTRY GUARD. This is a launch-crash fix, not tidiness.
    //
    // Everything below this point can call back into us. The NSDateFormatter dispatch_once runs
    // `[NSDateFormatter new]`, which resolves the current locale, which reads the MAIN BUNDLE's
    // infoDictionary -- and Sideloading.x hooks -[NSBundle infoDictionary]. That hook's YTLFIRE
    // then calls ytlLogEmit again, on this thread, while that very dispatch_once is still
    // running. dispatch_once traps on recursion, so the app dies with SIGILL at launch.
    //
    // The fingerprint is unmistakable once you know it: os_log shows exactly two lines --
    // `FIRE NSBundle bundleIdentifier`, then `FIRE NSBundle infoDictionary` -- and then nothing,
    // with Documents/YTLite.log never created. The os_log call happens BEFORE the formatter, so
    // both lines escape; the trap is between the second one and the first file write.
    //
    // Found the honest way: 4.9.26 (no YTLFIRE -- the macro arrives in 2799f94) runs fine on the
    // same phone that 4.9.31, 4.9.32 and 4.9.35 all die on. That is a debug-floor-only crash,
    // because YTLFIRE compiles out of release -- which is also why I twice blamed the census
    // build, then the simulator, and was wrong both times. Credit to the analysis-box session for
    // pinning it on the logger rather than on either.
    //
    // Guarding HERE rather than converting each once-site is deliberate: it covers the two sites
    // below, ytlLogFilePath's, and any added later. It matters in release too -- a Warn or Error
    // logged from any hook on the NSBundle / NSLocale / NSFileManager path reaches the same code.
    static __thread BOOL inLog;
    if (inLog) {
        // Do NOT take the normal path: the once-blocks above us are mid-flight on this thread.
        // OS_LOG_DEFAULT needs no handle, no formatter and no file, so the nested line survives
        // rather than vanishing -- which matters, because YTLFIRE fires once per hook and a
        // swallowed line would mean that hook is never recorded at all.
        os_log(OS_LOG_DEFAULT, "[YTL] %{public}s %{public}s %{public}s:%{public}d %{public}@ (nested)",
               lvl, catName, file, line, message);
        return;
    }
    inLog = YES;
    @try {
        // os_log for the live stream. %{public}@ because plain NSLog (and a non-public os_log
        // format) redacts dynamic values as <private>, turning every interesting line into noise.
        os_log(ytlLogHandle(), "[YTL] %{public}s %{public}s %{public}s:%{public}d %{public}@",
               lvl, catName, file, line, message);

        static NSDateFormatter *df;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            df = [NSDateFormatter new];
            df.dateFormat = @"MM-dd HH:mm:ss.SSS";
        });
        NSString *stamp;
        @synchronized (df) { stamp = [df stringFromDate:[NSDate date]]; }
        ytlLogAppend([NSString stringWithFormat:@"%@ %s %-8s %s:%d  %@\n",
                      stamp, lvl, catName, file, line, message]);
    } @finally {
        // @finally, not a plain assignment: one throw on the way through would otherwise leave
        // this thread permanently unable to log, which is a silent failure that looks exactly
        // like "the feature stopped firing".
        inLog = NO;
    }
}

NSString *ytlLogLevelName(YTLLogLevel level) {
    return @(level <= YTLLogLevelTrace ? kYTLLogLevelNames[level] : "???");
}

NSString *ytlLogCategoryName(YTLLogCat cat) {
    return @(cat < YTLCatCount ? kYTLLogCatNames[cat] : "?");
}

YTLLogLevel ytlLogCompiledCeiling(void) {
    return (YTLLogLevel)YTL_LOG_FLOOR;
}

void ytlLogReset(void) {
    // Synchronous: a harness clears the log and then expects the next line it reads to be from
    // the run it just started. Safe to block here because reset is called from setup paths, never
    // from inside a hook, and never from the log queue itself.
    dispatch_sync(ytlLogQueue(), ^{
        gLogFH = nil;                       // the file is about to be replaced underneath it
        [[NSData data] writeToFile:ytlLogFilePath() atomically:YES];
    });
}
