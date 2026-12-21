#import "YTLLog.h"
#import <os/log.h>
#import <pthread.h>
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
static pthread_mutex_t   gWriteLock = PTHREAD_MUTEX_INITIALIZER;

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
    NSString *path = ytlLogFilePath();
    pthread_mutex_lock(&gWriteLock);
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (fh) {
        @try { [fh seekToEndOfFile]; [fh writeData:data]; }
        @catch (__unused NSException *e) {}
        [fh closeFile];
    } else {
        [data writeToFile:path atomically:YES];
    }
    pthread_mutex_unlock(&gWriteLock);
}

void ytlLogEmit(YTLLogLevel level, YTLLogCat cat, const char *file, int line, NSString *message) {
    const char *lvl = (level <= YTLLogLevelTrace) ? kYTLLogLevelNames[level] : "???";
    const char *catName = (cat < YTLCatCount) ? kYTLLogCatNames[cat] : "?";

    // os_log for the live stream. %{public}@ because plain NSLog (and a non-public os_log format)
    // redacts dynamic values as <private>, which turns every interesting line into noise.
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
    pthread_mutex_lock(&gWriteLock);
    [[NSData data] writeToFile:ytlLogFilePath() atomically:YES];
    pthread_mutex_unlock(&gWriteLock);
}
