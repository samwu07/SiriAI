#import "SAIClient.h"
#import "SAIConfig.h"
#import <Foundation/Foundation.h>
#import <pthread.h>

#pragma mark - helpers

static NSString *SAITrim(NSString *s) {
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

// Models love Markdown; Siri shows raw text, so strip it before display/speech.
static NSString *SAIStripMarkdown(NSString *text) {
    if (!text.length) return text;

    NSMutableString *s = [text mutableCopy];

    // Fenced code and inline code: keep the words, drop the fences.
    [s replaceOccurrencesOfString:@"```" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    while ([s containsString:@"`"]) {
        NSRange a = [s rangeOfString:@"`"];
        NSRange rest = NSMakeRange(a.location + a.length, s.length - a.location - a.length);
        NSRange b = [s rangeOfString:@"`" options:0 range:rest];
        if (b.location == NSNotFound) {
            [s deleteCharactersInRange:a];
            break;
        }
        [s deleteCharactersInRange:b];
        [s deleteCharactersInRange:a];
    }

    // Links [text](url) -> text.
    NSRegularExpression *link = [NSRegularExpression regularExpressionWithPattern:
        @"\\[([^\\]]*)\\]\\([^)]*\\)" options:0 error:NULL];
    [link replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"$1"];

    // Headings, quotes, bullets, table pipes.
    for (NSString *prefix in @[@"#", @">", @"- ", @"* ", @"+ "]) {
        if ([prefix isEqualToString:@"#"]) continue;
        [s replaceOccurrencesOfString:[@"\n" stringByAppendingString:prefix]
                           withString:@"\n" options:0 range:NSMakeRange(0, s.length)];
    }
    while ([s hasPrefix:@"#"] || [s hasPrefix:@">"]) {
        if ([s hasPrefix:@"#"]) [s deleteCharactersInRange:NSMakeRange(0, 1)];
        else [s deleteCharactersInRange:NSMakeRange(0, 1)];
        if ([s hasPrefix:@" "]) [s deleteCharactersInRange:NSMakeRange(0, 1)];
    }
    [s replaceOccurrencesOfString:@"|" withString:@" " options:0 range:NSMakeRange(0, s.length)];

    // Emphasis markers.
    for (NSString *m in @[@"**", @"__", @"*", @"_", @"~~"]) {
        [s replaceOccurrencesOfString:m withString:@"" options:0 range:NSMakeRange(0, s.length)];
    }

    // Collapse whitespace into a single speakable paragraph.
    NSRegularExpression *space = [NSRegularExpression regularExpressionWithPattern:
        @"[ \\t]+" options:0 error:NULL];
    [space replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@" "];
    NSRegularExpression *blank = [NSRegularExpression regularExpressionWithPattern:
        @"\\n{2,}" options:0 error:NULL];
    [blank replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n"];
    [s replaceOccurrencesOfString:@"\n" withString:@" " options:0 range:NSMakeRange(0, s.length)];

    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}
static NSString *SAIStripReasoning(NSString *s) {
    NSString *out = s;
    NSRange open = [out rangeOfString:@"<think"];
    if (open.location != NSNotFound) {
        NSRange close = [out rangeOfString:@"<｜end▁of▁thinking｜>" options:0
                                     range:NSMakeRange(open.location, out.length - open.location)];
        if (close.location != NSNotFound) {
            out = [out substringFromIndex:close.location + close.length];
        } else {
            NSRange end = [out rangeOfString:@"</" options:0
                                       range:NSMakeRange(open.location, out.length - open.location)];
            if (end.location != NSNotFound) out = [out substringFromIndex:end.location];
        }
    }
    return SAITrim(out);
}

static NSString *SAIPickContent(NSDictionary *json) {
    id choices = json[@"choices"];
    if (![choices isKindOfClass:[NSArray class]] || ![choices count]) return nil;

    id first = [choices objectAtIndex:0];
    if (![first isKindOfClass:[NSDictionary class]]) return nil;

    id msg = first[@"message"];
    if ([msg isKindOfClass:[NSDictionary class]]) {
        id c = msg[@"content"];
        if ([c isKindOfClass:[NSString class]] && [c length]) return c;
        if ([c isKindOfClass:[NSArray class]]) {
            NSMutableString *acc = [NSMutableString string];
            for (id part in c) {
                if ([part isKindOfClass:[NSDictionary class]]) {
                    id t = part[@"text"];
                    if ([t isKindOfClass:[NSString class]]) [acc appendString:t];
                }
            }
            if (acc.length) return acc;
        }
    }
    id text = first[@"text"];
    if ([text isKindOfClass:[NSString class]] && [text length]) return text;
    return nil;
}

static NSString *SAIFail(NSError **outErr, NSString *reason, NSInteger code) {
    if (outErr) {
        *outErr = [NSError errorWithDomain:@"SiriAI" code:code
                                  userInfo:@{NSLocalizedDescriptionKey: reason ?: @"unknown error"}];
    }
    return nil;
}

static id SAIJSONObjectFromData(NSData *data) {
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (json) return json;

    // DeepSeek may prefix a non-streaming body with a newline.
    const unsigned char *bytes = data.bytes;
    NSUInteger i = 0;
    while (i < data.length && (bytes[i] == '\n' || bytes[i] == '\r' || bytes[i] == ' ' ||
                               bytes[i] == '\t' || bytes[i] == 0xEF || bytes[i] == 0xBB ||
                               bytes[i] == 0xBF)) {
        i++;
    }
    if (i == 0 || i >= data.length) return nil;
    NSData *trimmed = [data subdataWithRange:NSMakeRange(i, data.length - i)];
    return [NSJSONSerialization JSONObjectWithData:trimmed options:0 error:NULL];
}

// Synchronous JSON POST. Returns the parsed body, or nil with *outErr set.
static id SAIJSONPost(NSString *urlStr, NSDictionary *headers, NSDictionary *body,
                      double timeout, NSError **outErr) {
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { SAIFail(outErr, @"bad URL", 2); return nil; }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    for (NSString *k in headers) [req setValue:headers[k] forHTTPHeaderField:k];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    req.timeoutInterval = timeout;

    __block NSData *data = nil;
    __block NSHTTPURLResponse *http = nil;
    __block NSError *netErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    NSURLSessionConfiguration *conf = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    conf.timeoutIntervalForRequest = timeout;
    conf.timeoutIntervalForResource = timeout + 5;
    conf.HTTPAdditionalHeaders = @{@"User-Agent": @"SiriAI/1.0 (iOS)"};
    NSURLSession *session = [NSURLSession sessionWithConfiguration:conf];

    NSURLSessionDataTask *task =
        [session dataTaskWithRequest:req
                  completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            data = d;
            http = (NSHTTPURLResponse *)r;
            netErr = e;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];

    BOOL timedOut = dispatch_semaphore_wait(
        sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 1.0) * NSEC_PER_SEC))) != 0;
    [session finishTasksAndInvalidate];

    if (timedOut) { SAIFail(outErr, @"request timed out", 3); return nil; }
    if (netErr) {
        SAILog(@"net error %@ (%ld) url=%@ body=%lu", netErr.domain, (long)netErr.code, urlStr,
               (unsigned long)req.HTTPBody.length);
        if (outErr) *outErr = netErr;
        return nil;
    }

    if (http.statusCode / 100 != 2) {
        NSString *raw = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
        if (raw.length > 300) raw = [raw substringToIndex:300];
        SAIFail(outErr, [NSString stringWithFormat:@"HTTP %ld: %@", (long)http.statusCode, raw],
                http.statusCode);
        return nil;
    }

    id json = SAIJSONObjectFromData(data);
    if (![json isKindOfClass:[NSDictionary class]]) {
        SAIFail(outErr, @"response is not JSON", 4);
        return nil;
    }
    return json;
}

#pragma mark - conversation history

static NSMutableArray *gHistory;          // @[@{@"role":…, @"content":…}]
static NSTimeInterval gLastTurnTime;
static pthread_mutex_t gHistLock = PTHREAD_MUTEX_INITIALIZER;

static void SAIHistoryReset(void) {
    gHistory = [NSMutableArray array];
    gLastTurnTime = 0;
}

static NSArray *SAIHistorySnapshot(NSUInteger turns) {
    pthread_mutex_lock(&gHistLock);
    NSTimeInterval idle = [SAIConfig shared].historyIdleMinutes * 60.0;
    if (gLastTurnTime > 0 && [NSDate timeIntervalSinceReferenceDate] - gLastTurnTime > idle) {
        SAIHistoryReset();
    }
    NSMutableArray *msgs = [NSMutableArray array];
    NSUInteger keep = turns * 2;
    NSUInteger start = gHistory.count > keep ? gHistory.count - keep : 0;
    for (NSUInteger i = start; i < gHistory.count; i++) [msgs addObject:gHistory[i]];
    pthread_mutex_unlock(&gHistLock);
    return msgs;
}

static void SAIHistoryAppend(NSString *question, NSString *answer) {
    pthread_mutex_lock(&gHistLock);
    if (!gHistory) SAIHistoryReset();
    [gHistory addObject:@{@"role": @"user", @"content": question ?: @""}];
    [gHistory addObject:@{@"role": @"assistant", @"content": answer ?: @""}];

    NSUInteger keep = [SAIConfig shared].historyTurns * 2;
    if (keep && gHistory.count > keep + 4) {
        [gHistory removeObjectsInRange:NSMakeRange(0, gHistory.count - keep)];
    }
    gLastTurnTime = [NSDate timeIntervalSinceReferenceDate];
    pthread_mutex_unlock(&gHistLock);
}

void SAIForgetConversation(void) {
    pthread_mutex_lock(&gHistLock);
    SAIHistoryReset();
    pthread_mutex_unlock(&gHistLock);
}

#pragma mark - completion

static BOOL SAISupportsServerTools(void) {
    SAIConfig *cfg = [SAIConfig shared];
    NSString *base = cfg.baseURL.lowercaseString;
    return [base containsString:@"deepseek.com"];
}

static NSString *SAISystemPrompt(SAIConfig *cfg) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm EEEE";
    df.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    return [cfg.systemPrompt stringByAppendingFormat:
            @"\n\n当前时间：%@（与时间、日期相关的问题以此为准）。"
            @"回答只输出纯文本，不要使用 Markdown（星号、井号、反引号、表格、链接语法）。",
            [df stringFromDate:[NSDate date]]];
}

static BOOL SAIQuestionWantsFreshInfo(NSString *q) {
    if (!q.length) return NO;
    static const char *keywords[] = {
        "最新", "最近", "今天", "今日", "现在", "目前", "新闻", "实时", "刚刚",
        "价格", "股价", "汇率", "天气", "比分", "赛况", "上映", "发布", "版本",
        "多少钱", "谁是", "现任", "排行", "票房", "股价",
        "latest", "today", "now", "news", "price", "weather", "score", "current",
        NULL,
    };
    NSString *lower = [q lowercaseString];
    for (int i = 0; keywords[i]; i++) {
        if ([lower containsString:[NSString stringWithUTF8String:keywords[i]]]) return YES;
    }
    return NO;
}

// One CSV line per request so cost is visible after the fact.
static BOOL SAIDidSearch(NSDictionary *json) {
    id choices = json[@"choices"];
    if ([choices isKindOfClass:[NSArray class]] && [choices count]) {
        id msg = [choices[0] objectForKey:@"message"];
        if ([msg isKindOfClass:[NSDictionary class]]) {
            id calls = msg[@"server_tool_calls"];
            if ([calls isKindOfClass:[NSArray class]] && [calls count]) return YES;
            id annot = msg[@"annotations"];
            if ([annot isKindOfClass:[NSArray class]] && [annot count]) return YES;
        }
    }
    id usage = json[@"usage"];
    if ([usage isKindOfClass:[NSDictionary class]]) {
        id st = usage[@"server_tool_use"];
        if ([st isKindOfClass:[NSDictionary class]]) {
            id ts = st[@"tool_search"];
            if ([ts respondsToSelector:@selector(integerValue)] && [ts integerValue] > 0) return YES;
        }
    }
    return NO;
}

static void SAIUsageRecord(NSString *model, NSDictionary *json, BOOL searched) {
    if (![json isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *usage = json[@"usage"];
    if (![usage isKindOfClass:[NSDictionary class]]) return;

    NSNumber *in = usage[@"prompt_tokens"];
    NSNumber *out = usage[@"completion_tokens"];
    NSNumber *hit = usage[@"prompt_cache_hit_tokens"];
    if (!in) return;

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";

    NSString *line = [NSString stringWithFormat:@"%@,%@,%ld,%ld,%ld,%d\n",
                      [df stringFromDate:[NSDate date]], model ?: @"?",
                      (long)in.longValue, (long)(out ? out.longValue : 0),
                      (long)(hit ? hit.longValue : 0), searched ? 1 : 0];

    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSArray *paths = @[@"/var/mobile/Library/Logs/SiriAI-usage.csv",
                       [NSTemporaryDirectory() stringByAppendingPathComponent:@"SiriAI-usage.csv"],
                       @"/var/jb/tmp/SiriAI-usage.csv"];
    for (NSString *p in paths) {
        NSString *dir = [p stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:NULL];
        if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
            if (![[NSFileManager defaultManager] createFileAtPath:p contents:nil attributes:nil]) {
                continue;   // sandboxed: this location is not writable, try the next one
            }
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (!fh) continue;
        @try {
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } @catch (__unused NSException *e) {}
        return;
    }
}

static NSString *SAIComplete(NSArray *messages, NSString *model, BOOL wantTools, NSError **outErr) {
    SAIConfig *cfg = [SAIConfig shared];

    NSString *urlStr = [cfg.baseURL stringByAppendingString:@"/chat/completions"];
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    if (cfg.apiKey.length) headers[@"Authorization"] = [@"Bearer " stringByAppendingString:cfg.apiKey];

    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    body[@"model"] = model;
    body[@"messages"] = messages;
    body[@"max_tokens"] = @(cfg.maxTokens);
    body[@"stream"] = @NO;

    // Thinking is ON by default on DeepSeek and bills a long chain-of-thought as output.
    NSString *thinking = cfg.thinking;
    if ([thinking isEqualToString:@"off"] || [thinking isEqualToString:@"disabled"]) {
        body[@"thinking"] = @{@"type": @"disabled"};
    } else {
        body[@"thinking"] = @{@"type": @"enabled"};
        body[@"reasoning_effort"] = [thinking isEqualToString:@"max"] ? @"max" : thinking;
    }

    // temperature is ignored while thinking; harmless otherwise.
    body[@"temperature"] = @0.7;

    if (SAISupportsServerTools() && wantTools) {
        NSMutableArray *tools = [NSMutableArray array];
        if (cfg.webSearch) [tools addObject:@{@"type": @"deepseek_web_search"}];
        if (cfg.readLinks) [tools addObject:@{@"type": @"deepseek_read_url"}];
        if (tools.count) body[@"tools"] = tools;
    }

    NSDate *start = [NSDate date];
    id json = SAIJSONPost(urlStr, headers, body, cfg.timeout, outErr);
    double elapsed = -[start timeIntervalSinceNow];

    NSString *content = [json isKindOfClass:[NSDictionary class]] ? SAIPickContent(json) : nil;
    if (!content.length) {
        if (outErr && !*outErr) {
            *outErr = [NSError errorWithDomain:@"SiriAI" code:7
                                      userInfo:@{NSLocalizedDescriptionKey: @"no content in response"}];
        }
        return nil;
    }
    BOOL searched = body[@"tools"] != nil && SAIDidSearch(json);
    SAIUsageRecord(model, json, searched);
    SAILog(@"model %@ answered in %.1fs (%lu chars, tools=%@, search=%@, thinking=%@)", model,
           elapsed, (unsigned long)content.length, body[@"tools"] ? @"on" : @"off",
           searched ? @"YES" : @"no", cfg.thinking);
    NSString *clean = SAIStripReasoning(content);
    return [SAIConfig shared].stripMarkdown ? SAIStripMarkdown(clean) : clean;
}
NSString *SAIAskModel(NSString *question, NSString *model, NSError **outErr) {
    SAIConfig *cfg = [SAIConfig shared];
    NSMutableArray *msgs = [NSMutableArray array];
    [msgs addObject:@{@"role": @"system", @"content": SAISystemPrompt(cfg)}];
    for (NSDictionary *m in SAIHistorySnapshot(cfg.historyTurns)) [msgs addObject:m];
    [msgs addObject:@{@"role": @"user", @"content": question ?: @""}];
    return SAIComplete(msgs, model, SAIQuestionWantsFreshInfo(question), outErr);
}

NSString *SAIAsk(NSString *question, NSError **outErr) {
    SAIConfig *cfg = [SAIConfig shared];
    [cfg reload];   // pick up config changes without restarting Siri

    if (!cfg.enabled)     return SAIFail(outErr, @"disabled", 1);
    if (!question.length) return SAIFail(outErr, @"empty question", 1);
    if (!cfg.apiKey.length && ![cfg.baseURL containsString:@"127.0.0.1"] &&
        ![cfg.baseURL containsString:@"localhost"]) {
        return SAIFail(outErr, @"no API key configured", 1);
    }

    NSMutableArray *msgs = [NSMutableArray array];
    [msgs addObject:@{@"role": @"system", @"content": SAISystemPrompt(cfg)}];
    for (NSDictionary *m in SAIHistorySnapshot(cfg.historyTurns)) [msgs addObject:m];
    [msgs addObject:@{@"role": @"user", @"content": question}];
    SAILog(@"history: %lu message(s)", (unsigned long)(msgs.count - 2) > 0 ? (unsigned long)(msgs.count - 2) : 0);

    NSError *err = nil;
    BOOL wantTools = [cfg.webSearchMode isEqualToString:@"always"] ||
                    ([cfg.webSearchMode isEqualToString:@"auto"] && SAIQuestionWantsFreshInfo(question));
    if ([cfg.webSearchMode isEqualToString:@"off"]) wantTools = NO;
    NSString *answer = SAIComplete(msgs, cfg.model, wantTools, &err);
    if (!answer.length && cfg.fallbackModel.length) {
        SAILog(@"primary model failed (%@), trying %@", err.localizedDescription, cfg.fallbackModel);
        err = nil;
        answer = SAIComplete(msgs, cfg.fallbackModel, wantTools, &err);
    }
    if (!answer.length) return SAIFail(outErr, err.localizedDescription, 8);

    SAIHistoryAppend(question, answer);
    return answer;
}
