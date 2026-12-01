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
                    "  saircfg test [question]\n"
                    "  saircfg usage\n");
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
            printf("webSearch  : %s (mode=%s)\n", c.webSearch ? "on" : "off", c.webSearchMode.UTF8String);
            printf("readLinks  : %s\n", c.readLinks ? "on (deepseek_read_url)" : "off");
            printf("thinking   : %s\n", c.thinking.UTF8String);
            printf("maxTokens  : %ld\n", (long)c.maxTokens);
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

        if ([cmd isEqualToString:@"usage"]) {
            NSMutableString *body = [NSMutableString string];
            NSArray *files = @[@"/var/mobile/Library/Logs/SiriAI-usage.csv",
                               @"/var/jb/tmp/SiriAI-usage.csv"];
            for (NSString *f in files) {
                NSString *t = [NSString stringWithContentsOfFile:f
                                                        encoding:NSUTF8StringEncoding error:NULL];
                if (t.length) [body appendString:t];
            }
            // Siri.app 沙盒里会写到自己的容器 tmp
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *apps = @"/var/mobile/Containers/Data/Application";
            for (NSString *d in [fm contentsOfDirectoryAtPath:apps error:NULL]) {
                NSString *p = [NSString stringWithFormat:@"%@/%@/tmp/SiriAI-usage.csv", apps, d];
                NSString *t = [NSString stringWithContentsOfFile:p
                                                        encoding:NSUTF8StringEncoding error:NULL];
                if (t.length) [body appendString:t];
            }
            if (!body.length) {
                fprintf(stderr, "no usage log found (looked in Logs, /var/jb/tmp and app containers)\n");
                return 1;
            }
            NSDateFormatter *day = [[NSDateFormatter alloc] init];
            day.dateFormat = @"yyyy-MM-dd";
            NSString *today = [day stringFromDate:[NSDate date]];

            long long inMiss = 0, inHit = 0, out = 0, reqs = 0, searched = 0;
            double cost = 0;
            NSArray *lines = [body componentsSeparatedByString:@"\n"];
            for (NSString *line in lines) {
                NSArray *f = [line componentsSeparatedByString:@","];
                if (f.count < 6) continue;
                if (![f[0] hasPrefix:today]) continue;
                long long i = [f[2] longLongValue];
                long long o = [f[3] longLongValue];
                long long h = [f[4] longLongValue];
                BOOL tools = [f[5] intValue] != 0;
                reqs++;
                if (tools) searched++;
                inHit += h;
                inMiss += (i - h);
                out += o;

                // 高峰：周一至周五 9:00-12:00 / 14:00-18:00（北京时间）
                NSArray *hm = [f[0] componentsSeparatedByString:@" "];
                int hour = 0;
                if (hm.count == 2) hour = [[[hm[1] componentsSeparatedByString:@":"] firstObject] intValue];
                BOOL peak = (hour >= 9 && hour < 12) || (hour >= 14 && hour < 18);
                double pIn = peak ? 2.0 : 1.0, pHit = peak ? 0.04 : 0.02, pOut = peak ? 8.0 : 4.0;
                cost += (double)inMiss / 1e6 * pIn + (double)h / 1e6 * pHit + (double)o / 1e6 * pOut;
            }
            printf("date       : %s\n", today.UTF8String);
            printf("requests   : %lld (with search %lld)\n", reqs, searched);
            printf("input      : %lld tokens (cache hit %lld)\n", inMiss + inHit, inHit);
            printf("output     : %lld tokens\n", out);
            printf("est. cost  : ¥%.4f  (deepseek-flash 刊例价，按请求时刻的高峰/空闲计算)\n", cost);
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
