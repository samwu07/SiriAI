// saircfg - configure SiriAI from a terminal.
//   saircfg status
//   saircfg set baseURL https://api.deepseek.com
//   saircfg set apiKey sk-xxxx
//   saircfg set model deepseek-chat
//   saircfg unset apiKey
//   saircfg test "你好，用一句话介绍你自己"

#import <Foundation/Foundation.h>
#import "SAIConfig.h"
#import "SAIClient.h"

static NSMutableDictionary *load(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:SAI_PREFS_PATH];
    return [d isKindOfClass:[NSDictionary class]] ? [d mutableCopy] : [NSMutableDictionary dictionary];
}

static BOOL save(NSDictionary *d) {
    NSString *dir = [SAI_PREFS_PATH stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:NULL];
    BOOL ok = [d writeToFile:SAI_PREFS_PATH atomically:YES];
    [d writeToFile:@"/var/jb/usr/lib/TweakInject/com.siriai.plist" atomically:NO];
    return ok;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr,
                    "usage:\n"
                    "  saircfg status\n"
                    "  saircfg set <key> <value>\n"
                    "  saircfg unset <key>\n"
                    "  saircfg test [question]\n");
            return 2;
        }

        NSString *cmd = [NSString stringWithUTF8String:argv[1]];

        if ([cmd isEqualToString:@"status"]) {
            SAIConfig *c = [SAIConfig shared];
            printf("plist      : %s\n", SAI_PREFS_PATH.UTF8String);
            printf("enabled    : %s\n", c.enabled ? "yes" : "no");
            printf("debug      : %s\n", c.debug ? "yes" : "no");
            printf("baseURL    : %s\n", c.baseURL.UTF8String);
            printf("model      : %s\n", c.model.UTF8String);
            printf("fallback   : %s\n", c.fallbackModel.length ? c.fallbackModel.UTF8String : "(none)");
            NSString *key = c.apiKey;
            printf("apiKey     : %s\n", key.length ? [[NSString stringWithFormat:@"%lu chars (%@...)",
                    (unsigned long)key.length, [key substringToIndex:MIN((NSUInteger)6, key.length)]] UTF8String]
                    : "(missing)");
            printf("timeout    : %.0fs\n", c.timeout);
            printf("history    : %ld turns, reset after %.0f min idle\n", (long)c.historyTurns, c.historyIdleMinutes);
            printf("webSearch  : %s\n", c.webSearch ? "on (deepseek_web_search)" : "off");
            printf("readLinks  : %s\n", c.readLinks ? "on (deepseek_read_url)" : "off");
            return 0;
        }

        if ([cmd isEqualToString:@"set"] && argc >= 4) {
            NSString *key = [NSString stringWithUTF8String:argv[2]];
            NSString *val = [NSString stringWithUTF8String:argv[3]];
            NSMutableDictionary *d = load();
            if ([key isEqualToString:@"enabled"] || [key isEqualToString:@"debug"] ||
                [key isEqualToString:@"interceptWiki"] || [key isEqualToString:@"speakErrors"]) {
                d[key] = @([val boolValue]);
            } else if ([key isEqualToString:@"timeout"]) {
                d[key] = @([val doubleValue]);
            } else {
                d[key] = val;
            }
            if (!save(d)) { fprintf(stderr, "cannot write %s\n", SAI_PREFS_PATH.UTF8String); return 1; }
            printf("%s = %s\n", key.UTF8String, val.UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"unset"] && argc >= 3) {
            NSString *key = [NSString stringWithUTF8String:argv[2]];
            NSMutableDictionary *d = load();
            [d removeObjectForKey:key];
            if (!save(d)) { fprintf(stderr, "cannot write plist\n"); return 1; }
            printf("removed %s\n", key.UTF8String);
            return 0;
        }

        if ([cmd isEqualToString:@"chat"]) {
            if (argc < 3) { fprintf(stderr, "usage: saircfg chat \"q1\" \"q2\" ...\n"); return 2; }
            SAIForgetConversation();
            for (int i = 2; i < argc; i++) {
                NSString *q = [NSString stringWithUTF8String:argv[i]];
                NSError *e = nil;
                NSDate *t0 = [NSDate date];
                NSString *a = SAIAsk(q, &e);
                printf("Q%d: %s\n", i - 1, q.UTF8String);
                if (a.length) printf("A%d (%.1fs): %s\n", i - 1, -[t0 timeIntervalSinceNow], a.UTF8String);
                else printf("A%d failed: %s\n", i - 1, e.localizedDescription.UTF8String);
                printf("\n");
            }
            return 0;
        }

        if ([cmd isEqualToString:@"test"]) {
            NSString *q = argc >= 3 ? [NSString stringWithUTF8String:argv[2]]
                                    : @"用一句话介绍你自己";
            NSDate *t0 = [NSDate date];
            NSError *err = nil;
            NSString *answer = SAIAsk(q, &err);
            double dt = -[t0 timeIntervalSinceNow];
            if (answer.length) {
                printf("took %.2fs\n%s\n", dt, answer.UTF8String);
                return 0;
            }
            fprintf(stderr, "failed after %.2fs: %s\n", dt, err.localizedDescription.UTF8String);
            return 1;
        }

        fprintf(stderr, "unknown command\n");
        return 2;
    }
}
