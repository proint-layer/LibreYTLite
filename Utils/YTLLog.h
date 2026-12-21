// YTLLog — one logger, levels and categories, for the whole tweak.
//
// WHY THIS EXISTS
// ---------------
// Before this there were three logging mechanisms with three different gates and three different
// sinks, and picking one decided which *harness* could see your output:
//
//   YTLDBG       54 sites   compile-gated YTL_POST_DEBUG   -> os_log      (read with log stream)
//   ytlPipEvent  36 sites   RUNTIME-gated pipDiagLog       -> PiP file    (pulled by tools/pipcold)
//   YTL_NOTE      9 sites   compile-gated YTL_FLAG_DEBUG   -> diag file   (pulled by wdadrive)
//
// That is backwards: the question "how important is this line?" should pick the level, not the
// transport. And it meant every new investigation began by hand-adding log calls, then removing
// or rewriting them -- the surgical-instrumentation treadmill this replaces.
//
// THE CONTRACT (AGENTS.md §9)
// ---------------------------
// Every new feature, hook or non-trivial function gets at least one log line, at a level chosen by
// what the line MEANS, not by how interesting it felt while debugging:
//
//   Error   we are broken. A feature cannot work: a selector vanished, a cast failed, a required
//           object was nil. Someone must fix code.
//   Warn    drift. It still works, but something about YouTube's data or shape is not what we
//           expect -- a heuristic that stopped matching, a fallback that had to be taken. This is
//           the level that catches a server-side change BEFORE a user reports a dead feature.
//   Info    a user-visible action happened: queued a video, suppressed a row, saved an image.
//           One line per user action, not per frame.
//   Debug   the branch taken and the values behind it. The "why did it do that" level.
//   Trace   hot paths: per-element, per-frame, per-cell. Assume thousands per minute.
//
// RELEASE
// -------
// Release compiles in Error and Warn ONLY, and they are silent until the `logLevel` setting is
// raised -- so a shipped build can be asked for diagnostics without a reinstall. That capability
// is not theoretical: the PiP freeze was a release-only intermittent that no debug build ever
// reproduced, and ytlPipEvent's runtime gate is the only reason it was ever captured.
// Info/Debug/Trace are compiled out of release entirely.
//
// ZERO BYTES, NOT "PROBABLY OPTIMISED AWAY"
// -----------------------------------------
// Each level has its own macro, switched by #if at the floor. Above the floor the macro expands to
// ((void)0), so the format string and its arguments never reach the compiler at all. Writing this
// as `if (0 && ...)` would leave the literals in the binary at the optimiser's discretion, and
// "0 diagnostic strings in the shipped dylib" is a rule this project actually checks.
#import <Foundation/Foundation.h>
#include <stdatomic.h>   // YTLFIRE's one-shot: see the re-entrancy trap below

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint8_t, YTLLogLevel) {
    YTLLogLevelOff   = 0,
    YTLLogLevelError = 1,
    YTLLogLevelWarn  = 2,
    YTLLogLevelInfo  = 3,
    YTLLogLevelDebug = 4,
    YTLLogLevelTrace = 5,
};

// Categories exist so a sweep can ask "show me only ads" without rebuilding. Keep this list and
// kYTLLogCatNames in YTLLog.m in sync -- the names are what appear in the log and what the
// settings screen offers.
typedef NS_ENUM(uint8_t, YTLLogCat) {
    YTLCatCore = 0,
    YTLCatAds,
    YTLCatQueue,
    YTLCatPiP,
    YTLCatPost,
    YTLCatMenu,
    YTLCatShare,
    YTLCatShorts,
    YTLCatPlayer,
    YTLCatSettings,
    YTLCatSideload,
    YTLCatHooks,
    YTLCatCount
};

// The compile-time floor. A debug build takes everything; release stops at Warn.
//
// These are #defines, NOT the YTLLogLevel enum constants, and that is load-bearing. The
// preprocessor cannot see enum values: in an #if, an unknown identifier evaluates to 0, so a
// comparison against an enum constant silently becomes "0 >= 0" -- always true -- and every
// level compiles into release while the source looks perfectly correct. That exact bug shipped
// in the first draft of this file and was caught only because the release binary still contained
// an Info-level format string. Keep the floor arithmetic in plain integers.
#define YTL_LVL_ERROR 1
#define YTL_LVL_WARN  2
#define YTL_LVL_INFO  3
#define YTL_LVL_DEBUG 4
#define YTL_LVL_TRACE 5

#if defined(YTL_POST_DEBUG) || defined(YTL_FLAG_DEBUG)
#define YTL_LOG_FLOOR YTL_LVL_TRACE
#else
#define YTL_LOG_FLOOR YTL_LVL_WARN
#endif

// The level a build STARTS at, before anyone touches the setting. Separate from the floor: the
// floor decides what is compiled in, this decides what is switched on.
//
// It has to live here because two places need the same answer and must not disagree:
// -[YTLUserDefaults registerDefaults] registers it, and ytlLogRefreshSettings() falls back to it
// when the key is absent (a hook can fire before the defaults are registered). An earlier draft
// hardcoded 0 in registerDefaults and Trace in the fallback -- so a -DYTL_POST_DEBUG build
// compiled every level in and then sat silent, because the registered 0 won. The whole promised
// workflow ("build with POST_DEBUG, read the log") was dead and the compile-time check could not
// see it: the strings were all present in the binary.
#if defined(YTL_POST_DEBUG) || defined(YTL_FLAG_DEBUG)
#define YTL_LOG_DEFAULT_LEVEL YTL_LVL_TRACE
#else
#define YTL_LOG_DEFAULT_LEVEL 0
#endif

// Basename only. __FILE__ can be an absolute build path, which would bloat the shipped binary with
// one long string per compiled-in site; __FILE_NAME__ is clang's basename builtin.
#if defined(__FILE_NAME__)
#define YTL_LOG_FILE __FILE_NAME__
#else
#define YTL_LOG_FILE __FILE__
#endif

/// Runtime gate. Cheap enough for Trace sites: the level and mask are cached, not re-read from
/// NSUserDefaults per call. Returns NO fast when logging is off, which is the release default.
BOOL ytlLogEnabled(YTLLogLevel level, YTLLogCat cat);

/// Emit one already-formatted line. Call through the macros; this is not a call site you want to
/// write by hand, because doing so skips the gate and formats the string unconditionally.
void ytlLogEmit(YTLLogLevel level, YTLLogCat cat, const char *file, int line, NSString *message);

/// Re-read `logLevel` / `logCats` from defaults. Called at startup and whenever the settings
/// screen changes either, so a level change takes effect without relaunching.
void ytlLogRefreshSettings(void);

/// Absolute path of the log file, for the harnesses that pull it off the device.
NSString *ytlLogFilePath(void);

/// Truncate the log. Used by a sweep before a run so the file holds exactly one run.
void ytlLogReset(void);

/// Display names, so the settings screen renders the same words the log file does instead of
/// keeping a second copy of the tables that drifts from these.
NSString *ytlLogLevelName(YTLLogLevel level);
NSString *ytlLogCategoryName(YTLLogCat cat);

/// Highest level this build can emit. The settings screen offers only levels up to this -- a row
/// for a level that was compiled out would be a switch wired to nothing.
YTLLogLevel ytlLogCompiledCeiling(void);

#define YTL_LOG_EMIT(lvl, cat, fmt, ...)                                                   \
    do {                                                                                   \
        if (ytlLogEnabled((lvl), (cat)))                                                   \
            ytlLogEmit((lvl), (cat), YTL_LOG_FILE, __LINE__,                               \
                       [NSString stringWithFormat:(fmt), ##__VA_ARGS__]);                  \
    } while (0)

#if YTL_LOG_FLOOR >= YTL_LVL_ERROR
#define YTLLogE(cat, fmt, ...) YTL_LOG_EMIT(YTLLogLevelError, (cat), fmt, ##__VA_ARGS__)
#else
#define YTLLogE(cat, fmt, ...) ((void)0)
#endif

#if YTL_LOG_FLOOR >= YTL_LVL_WARN
#define YTLLogW(cat, fmt, ...) YTL_LOG_EMIT(YTLLogLevelWarn, (cat), fmt, ##__VA_ARGS__)
#else
#define YTLLogW(cat, fmt, ...) ((void)0)
#endif

#if YTL_LOG_FLOOR >= YTL_LVL_INFO
#define YTLLogI(cat, fmt, ...) YTL_LOG_EMIT(YTLLogLevelInfo, (cat), fmt, ##__VA_ARGS__)
#else
#define YTLLogI(cat, fmt, ...) ((void)0)
#endif

#if YTL_LOG_FLOOR >= YTL_LVL_DEBUG
#define YTLLogD(cat, fmt, ...) YTL_LOG_EMIT(YTLLogLevelDebug, (cat), fmt, ##__VA_ARGS__)
#else
#define YTLLogD(cat, fmt, ...) ((void)0)
#endif

#if YTL_LOG_FLOOR >= YTL_LVL_TRACE
#define YTLLogT(cat, fmt, ...) YTL_LOG_EMIT(YTLLogLevelTrace, (cat), fmt, ##__VA_ARGS__)
#else
#define YTLLogT(cat, fmt, ...) ((void)0)
#endif

NS_ASSUME_NONNULL_END

// Hook-fire census. One line the FIRST time a hook body runs, then never again -- so a sweep
// answers "which of our hooks actually ran" as a readable set instead of a Trace firehose.
//
// This exists because static checking has a blind spot that cost us: %hook ELMController passed
// every check a person would think to run and could never bind, because ELMController is a
// protocol, not a class. A census shows that as simply absent from the fired set.
//
// Compiled out of release entirely -- not merely silenced. If it expanded to a dispatch_once
// around a no-op log, release would still pay for 173 statics and 173 one-time blocks to
// produce nothing. Floor is compared with the plain-integer YTL_LVL_* macros, never the enum:
// the preprocessor cannot see enum values and would silently take every branch (see YTLLog.h's
// own trap note).
#if YTL_LOG_FLOOR >= YTL_LVL_DEBUG
// NOT dispatch_once, and the reason is a crash loop. dispatch_once traps if the same predicate
// is entered recursively ("BUG IN CLIENT OF LIBDISPATCH"), and this one re-enters itself through
// a path that is invisible at the call site:
//
//   YTLFIRE on -[NSBundle infoDictionary]   (Sideloading.x hooks it)
//     -> YTLLogD -> ytlLogEnabled -> ytlLogRefreshSettings
//       -> [[NSUserDefaults alloc] initWithSuiteName:]   consults the main bundle
//         -> -[NSBundle infoDictionary]  -- our hook again
//           -> YTLFIRE, SAME static predicate -> trap
//
// atomic_flag has no such rule: a re-entrant call simply sees the flag set and skips, which is
// exactly the wanted behaviour for "log once".
//
// HONESTY NOTE, because the first version of this comment asserted more than was true. The
// recursion above is real and was found by reading the code. It is NOT confirmed to be the cause
// of anything observed. It was written while chasing a census build that died at launch on
// x86sim having logged exactly two lines, both NSBundle hooks, with no crash report and
// "last exit: SIGILL" -- and switching to atomic_flag DID NOT FIX THAT. The launch crash remains
// unexplained as of 4.9.32. Do not read this comment as "the SIGILL was dispatch_once"; if you
// are here chasing that crash, it is still open and the next steps were a logCats=1 isolating
// run and a real backtrace under LLDB. Keep the change anyway: recursive dispatch_once is a
// genuine trap and this call site can genuinely re-enter.
#define YTLFIRE(cls, sel) \
    do { static atomic_flag _ytlFireOnce = ATOMIC_FLAG_INIT; \
         if (!atomic_flag_test_and_set(&_ytlFireOnce)) \
             YTLLogD(YTLCatHooks, @"FIRE %s %s", cls, sel); \
    } while (0)
#else
#define YTLFIRE(cls, sel) ((void)0)
#endif
