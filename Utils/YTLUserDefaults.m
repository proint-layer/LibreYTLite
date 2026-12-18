#import "YTLUserDefaults.h"
#import "YTLLog.h"

@implementation YTLUserDefaults

static NSString *const kDefaultsSuiteName = @"com.dvntm.ytlite";

+ (YTLUserDefaults *)standardUserDefaults {
    static dispatch_once_t onceToken;
    static YTLUserDefaults *defaults = nil;

    dispatch_once(&onceToken, ^{
        defaults = [[self alloc] initWithSuiteName:kDefaultsSuiteName];
        [defaults registerDefaults];
    });

    return defaults;
}

- (void)reset {
    [self removePersistentDomainForName:kDefaultsSuiteName];
}

- (void)registerDefaults {
    [self registerDefaults:@{
        @"noAds": @YES,
        @"backgroundPlayback": @YES,
        @"removeUploads": @YES,
        @"speedIndex": @1,
        @"autoSpeedIndex": @3,
        @"wiFiQualityIndex": @0,
        @"cellQualityIndex": @0,
        @"pivotIndex": @0,
        @"postManager": @YES,
        @"enableQueue": @YES,
        @"queuePaddles": @YES,
        @"replaceNativeQueue": @YES,
        // Spike: route queue adds to YouTube's OWN queue as well as ours. Off until the
        // on-device log says the native append is accepted -- see ytlNativeQueueAppend.
        @"nativeQueue": @NO,
        // AUDIT 6: take over YouTube's own queue rows (keep its label/icon/position, swap the
        // handler) instead of hiding them and rebuilding ours. Off until a device run shows the
        // trackingParams join matching -- if it misses, YouTube's upsell rows are simply there.
        @"adoptNativeQueueRows": @NO,
        // 0=off 1=error 2=warn 3=info 4=debug 5=trace. The macro -- not a literal -- because
        // ytlLogRefreshSettings() falls back to the same one when the key is missing, and the two
        // disagreeing is how a debug build ends up compiling every log level in and then saying
        // nothing. See YTL_LOG_DEFAULT_LEVEL in Utils/YTLLog.h.
        @"logLevel": @(YTL_LOG_DEFAULT_LEVEL),
        // Bitmask over YTLLogCat: all categories on. Narrowed from the settings screen when a
        // sweep wants only one area's lines.
        @"logCats": @0xFFFFFFFF,
        @"pipDiagLog": @NO,
        @"pipReentryFix": @YES,
        @"noFeedRotation": @NO
    }];
}

+ (void)resetUserDefaults {
    [[self standardUserDefaults] reset];
}

@end
