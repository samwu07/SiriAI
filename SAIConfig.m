#import "SAIConfig.h"
#include <stdlib.h>

// Tests may point the tweak at a throwaway config file.
static NSString *SAIEnvPrefPath(void) {
    const char *p = getenv("SIRIAI_PREFS");
    return (p && *p) ? [NSString stringWithUTF8String:p] : nil;
}

static NSString *const kPrefCandidates[] = {
    @"/var/mobile/Library/Preferences/com.siriai.plist",
    @"/var/jb/var/mobile/Library/Preferences/com.siriai.plist",
    @"/var/jb/usr/lib/TweakInject/com.siriai.plist",
    @"/var/jb/tmp/com.siriai.plist",
};

@implementation SAIConfig {
    NSDictionary *_dict;
    NSString     *_source;
}

+ (instancetype)shared {
    static SAIConfig *cfg;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cfg = [[SAIConfig alloc] init]; });
    return cfg;
}

- (instancetype)init {
    if ((self = [super init])) { [self reload]; }
    return self;
}

- (void)reload {
    _dict = @{};
    _source = nil;

    NSString *override = SAIEnvPrefPath();
    if (override.length) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:override];
        if ([d isKindOfClass:[NSDictionary class]] && d.count) { _dict = d; _source = override; return; }
    }

    for (size_t i = 0; i < sizeof(kPrefCandidates) / sizeof(kPrefCandidates[0]); i++) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:kPrefCandidates[i]];
        if ([d isKindOfClass:[NSDictionary class]] && d.count) {
            _dict = d;
            _source = kPrefCandidates[i];
            break;
        }
    }

    // Last resort: the preference daemon (works even when direct file reads are sandboxed).
    if (!_dict.count) {
        CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("enabled"), CFSTR("com.siriai"));
        if (v) {
            CFRelease(v);
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            NSArray *keys = @[ @"enabled", @"debug", @"baseURL", @"apiKey", @"model",
                               @"fallbackModel", @"systemPrompt", @"timeout",
                               @"interceptWiki", @"speakErrors" ];
            for (NSString *k in keys) {
                CFPropertyListRef val = CFPreferencesCopyAppValue((__bridge CFStringRef)k,
                                                                  CFSTR("com.siriai"));
                if (val) {
                    d[k] = (__bridge_transfer id)val;
                }
            }
            _dict = d;
            _source = @"cfprefsd";
        }
    }
}

- (NSString *)source { return _source; }

- (id)_obj:(NSString *)key {
    id v = _dict[key];
    return v ?: nil;
}

- (BOOL)boolFor:(NSString *)key def:(BOOL)def {
    id v = _dict[key];
    return v ? [v boolValue] : def;
}

- (BOOL)enabled      { return [self boolFor:@"enabled" def:YES]; }
- (BOOL)debug        { return [self boolFor:@"debug" def:NO]; }
- (BOOL)interceptWiki{ return [self boolFor:@"interceptWiki" def:YES]; }
- (BOOL)interceptCanned{ return [self boolFor:@"interceptCanned" def:YES]; }
- (BOOL)speakErrors  { return [self boolFor:@"speakErrors" def:NO]; }
- (NSInteger)historyTurns { id v = _dict[@"historyTurns"]; NSInteger n = v ? [v integerValue] : 3; if (n < 0) n = 0; if (n > 20) n = 20; return n; }
- (double)historyIdleMinutes { id v = _dict[@"historyIdleMinutes"]; double d = v ? [v doubleValue] : 10.0; if (d < 1) d = 1; if (d > 180) d = 180; return d; }
- (BOOL)webSearch { id v = _dict[@"webSearch"]; if (v) return [v boolValue]; return [[self baseURL] containsString:@"deepseek.com"]; }
- (NSString *)thinking { NSString *s = [self _obj:@"thinking"]; return s.length ? s.lowercaseString : @"off"; }
- (NSString *)webSearchMode { NSString *s = [self _obj:@"webSearchMode"]; return s.length ? s.lowercaseString : @"always"; }
- (BOOL)readLinks { id v = _dict[@"readLinks"]; if (v) return [v boolValue]; return [[self baseURL] containsString:@"deepseek.com"]; }
- (NSInteger)maxTokens { id v = _dict[@"maxTokens"]; NSInteger n = v ? [v integerValue] : 500; if (n < 100) n = 100; if (n > 4000) n = 4000; return n; }
- (double)displayWait { id v = _dict[@"displayWait"]; double d = v ? [v doubleValue] : 12.0; if (d < 2) d = 2; if (d > 25) d = 25; return d; }
- (NSString *)cardMode {
    id v = _dict[@"cardMode"];
    if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    id legacy = _dict[@"hideCard"];
    if (legacy && ![legacy boolValue]) return @"keep";
    return @"hide";
}
- (BOOL)interceptAllQuestions { return [self boolFor:@"interceptAllQuestions" def:YES]; }
- (BOOL)stripMarkdown { return [self boolFor:@"stripMarkdown" def:YES]; }

- (NSString *)baseURL {
    NSString *s = [self _obj:@"baseURL"];
    if (!s.length) s = @"https://api.openai.com/v1";
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    return s;
}

- (NSString *)apiKey      { NSString *s = [self _obj:@"apiKey"]; return s.length ? s : @""; }
- (NSString *)model       { NSString *s = [self _obj:@"model"]; return s.length ? s : @"gpt-4o-mini"; }
- (NSString *)fallbackModel {
    NSString *s = [self _obj:@"fallbackModel"];
    return s.length ? s : @"";
}

- (NSString *)systemPrompt {
    NSString *s = [self _obj:@"systemPrompt"];
    if (s.length) return s;
    return @"你是 Siri。用简洁、自然、口语化的方式回答，直接给出结论，不要使用 Markdown、列表或链接，"
            "通常不超过三句话，除非用户明确要求更详细。回答会被朗读出来。";
}

- (double)timeout {
    id v = _dict[@"timeout"];
    double t = v ? [v doubleValue] : 20.0;
    if (t < 3.0)  t = 3.0;
    if (t > 60.0) t = 60.0;
    return t;
}

@end

#pragma mark - logging

static NSString *gLogPath = nil;

static NSArray *SAILogCandidates(void) {
    NSMutableArray *a = [NSMutableArray array];
    [a addObject:@"/var/mobile/Library/Logs/SiriAI.log"];
    NSString *tmp = NSTemporaryDirectory();
    if (tmp.length) [a addObject:[tmp stringByAppendingPathComponent:@"SiriAI.log"]];
    [a addObject:@"/var/jb/tmp/SiriAI.log"];
    [a addObject:@"/tmp/SiriAI.log"];
    return a;
}

static void SAILogTo(BOOL force, NSString *fmt, va_list ap) {
    if (!force && ![SAIConfig shared].debug) return;

    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";

    NSString *line = [NSString stringWithFormat:@"[%@] [%d] %@\n",
                      [df stringFromDate:[NSDate date]], getpid(), msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];

    if (!gLogPath) {
        for (NSString *path in SAILogCandidates()) {
            NSString *dir = [path stringByDeletingLastPathComponent];
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:NULL];
            if ([[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil] ||
                [[NSFileManager defaultManager] fileExistsAtPath:path]) {
                gLogPath = path;
                break;
            }
        }
    }
    if (!gLogPath) return;

    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:gLogPath];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
    } @catch (__unused NSException *e) {}
}

void SAILog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    SAILogTo(NO, fmt, ap);
    va_end(ap);
}

void SAILogAlways(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    SAILogTo(YES, fmt, ap);
    va_end(ap);
}

NSString *SAILogPath(void) {
    return gLogPath;
}
