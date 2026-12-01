// SiriAI - routes the questions Siri hands off to web search to an OpenAI-compatible model.
// Designed for rootless jailbreaks (ElleKit / Dopamine), iOS 15 - 16.x.
//
// Hook points are resolved at runtime, so an unexpected OS layout degrades to "do nothing"
// instead of crashing Siri. Everything notable is written to /var/mobile/Library/Logs/SiriAI.log
// when "debug" is enabled in the preference plist.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <pthread.h>
#import <sys/time.h>
#import <string.h>
#import <stdlib.h>
#import <stdio.h>
#import <unistd.h>

#import "SAIConfig.h"
#import "SAIClient.h"

#pragma mark - state

#define SA_IDLE    0
#define SA_RUNNING 1
#define SA_DONE    2
#define SA_FAILED  3

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  gCond = PTHREAD_COND_INITIALIZER;
static int      gState = SA_IDLE;
static unsigned gGen = 0;
static char     gAnswer[8192];
static char     gError[512];
static char     gQuestion[1024];

static void sa_copy(char *dst, const char *src, size_t len) {
    if (!dst || !len) return;
    if (!src) src = "";
    strncpy(dst, src, len - 1);
    dst[len - 1] = '\0';
}

struct sa_job {
    unsigned gen;
    char question[1024];
};

static void *sa_worker(void *arg) {
    struct sa_job *job = (struct sa_job *)arg;
    @autoreleasepool {
        NSError *err = nil;
        NSString *q = [NSString stringWithUTF8String:job->question];
        NSString *answer = SAIAsk(q, &err);

        pthread_mutex_lock(&gLock);
        if (job->gen == gGen) {
            if (answer.length) {
                sa_copy(gAnswer, answer.UTF8String, sizeof(gAnswer));
                gState = SA_DONE;
            } else {
                sa_copy(gError, err.localizedDescription.UTF8String, sizeof(gError));
                gState = SA_FAILED;
            }
            pthread_cond_broadcast(&gCond);
        }
        pthread_mutex_unlock(&gLock);
    }
    free(job);
    return NULL;
}

static void sa_start(const char *question) {
    if (!question || !*question) return;

    struct sa_job *job = calloc(1, sizeof(struct sa_job));
    if (!job) return;
    sa_copy(job->question, question, sizeof(job->question));

    pthread_mutex_lock(&gLock);
    job->gen = ++gGen;
    gState = SA_RUNNING;
    gAnswer[0] = '\0';
    gError[0] = '\0';
    pthread_mutex_unlock(&gLock);

    pthread_t t;
    if (pthread_create(&t, NULL, sa_worker, job) != 0) {
        pthread_mutex_lock(&gLock);
        gState = SA_FAILED;
        sa_copy(gError, "could not start worker", sizeof(gError));
        pthread_cond_broadcast(&gCond);
        pthread_mutex_unlock(&gLock);
        free(job);
        return;
    }
    pthread_detach(t);
    SAILog(@"asked model: %@", [NSString stringWithUTF8String:question ?: ""]);
}

static BOOL sa_collect(char *out, size_t outlen, double seconds) {
    struct timeval now;
    gettimeofday(&now, NULL);

    long whole = (long)seconds;
    long nsec = now.tv_usec * 1000 + (long)((seconds - (double)whole) * 1e9);

    struct timespec deadline;
    deadline.tv_sec = now.tv_sec + whole + nsec / 1000000000;
    deadline.tv_nsec = nsec % 1000000000;

    pthread_mutex_lock(&gLock);
    while (gState == SA_RUNNING) {
        if (pthread_cond_timedwait(&gCond, &gLock, &deadline) != 0) break;
    }
    if (gState == SA_RUNNING) {
        gGen++;
        gState = SA_FAILED;
        snprintf(gError, sizeof(gError), "no answer within %.0f seconds", seconds);
    }
    BOOL ok = (gState == SA_DONE && gAnswer[0] != '\0');
    sa_copy(out, ok ? gAnswer : (gState == SA_FAILED ? gError : ""), outlen);
    pthread_mutex_unlock(&gLock);
    return ok;
}

#pragma mark - runtime helpers

static id sa_get(id obj, const char *name) {
    if (!obj) return nil;
    SEL sel = sel_registerName(name);
    if (![obj respondsToSelector:sel]) return nil;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) return nil;
    char *t = method_copyReturnType(m);
    BOOL isObj = (t && t[0] == '@');
    free(t);
    if (!isObj) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
}

static BOOL sa_set(id obj, const char *name, id value) {
    if (!obj) return NO;
    SEL sel = sel_registerName(name);
    if (![obj respondsToSelector:sel]) return NO;
    Method m = class_getInstanceMethod(object_getClass(obj), sel);
    if (!m) return NO;
    if (method_getNumberOfArguments(m) != 3) return NO;
    char *t = method_copyArgumentType(m, 2);
    BOOL isObj = (t && t[0] == '@');
    free(t);
    if (!isObj) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(obj, sel, value);
    return YES;
}

static void sa_hook(Class cls, SEL sel, IMP replacement, IMP *original) {
    if (!cls || !sel) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;

    char *ret = method_copyReturnType(m);
    BOOL returnsVoid = (ret && ret[0] == 'v');
    free(ret);
    if (!returnsVoid) {
        SAILog(@"skip hook %s on %s: non-void return", sel_getName(sel), class_getName(cls));
        return;
    }

    if (original) *original = method_getImplementation(m);
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) {
        method_setImplementation(m, replacement);
    }
    SAILogAlways(@"hooked -[%s %s]", class_getName(cls), sel_getName(sel));
}

#pragma mark - question extraction

// Tries a chain of getters on an object until one yields text.
static NSString *sa_text_of(id obj, int depth) {
    if (!obj || depth > 4) return nil;
    if ([obj isKindOfClass:[NSString class]]) return (NSString *)obj;

    static const char *textGetters[] = {
        "af_bestTextInterpretation", "formattedString", "text", "utterance",
        "recognitionString", "bestTranscription", "speech", "description",
        NULL,
    };
    for (int i = 0; textGetters[i]; i++) {
        id v = sa_get(obj, textGetters[i]);
        if (!v || v == obj) continue;
        if ([v isKindOfClass:[NSString class]] && [v length]) return v;
        if (v != obj) {
            NSString *s = sa_text_of(v, depth + 1);
            if (s.length) return s;
        }
    }
    return nil;
}

static NSString *sa_question_from_command(id command) {
    if (!command) return nil;

    NSString *s = sa_text_of(sa_get(command, "af_bestTextInterpretation"), 0);
    if (!s.length) s = sa_text_of(sa_get(command, "recognition"), 0);
    if (!s.length) s = sa_text_of(sa_get(command, "aceObject"), 0);
    if (!s.length) s = sa_text_of(command, 0);

    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length > 900) s = [s substringToIndex:900];
    return s.length ? s : nil;
}

#pragma mark - ACE interception

static BOOL gQuestionLooksLikeQuestion = NO;

static BOOL sa_looks_like_question(NSString *q) {
    if (!q.length) return NO;
    static const char *words[] = {
        "？", "?", "吗", "呢", "什么", "为什么", "怎么", "怎样", "如何", "谁",
        "哪里", "哪个", "多少", "几点", "何时", "多久", "哪天", "几号", "是否",
        "是不是", "有没有", "能不能", "可不可以", "通车", "开通", "票价",
        "介绍", "解释", "区别", "意思", "新闻", "最新", "为什么", "啥",
        NULL,
    };
    for (int i = 0; words[i]; i++) {
        if ([q containsString:[NSString stringWithUTF8String:words[i]]]) return YES;
    }
    return NO;
}

static BOOL sa_looks_like_action(NSString *q) {
    static const char *verbs[] = {
        "打开", "关闭", "设置", "播放", "暂停", "拨打", "发短信", "发微信", "提醒我",
        "叫我", "导航", "定个", "设个", "开始", "停止", "静音", "截图", "锁屏",
        NULL,
    };
    for (int i = 0; verbs[i]; i++) {
        if ([q containsString:[NSString stringWithUTF8String:verbs[i]]]) return YES;
    }
    return NO;
}

static BOOL sa_should_intercept(id ace) {
    NSString *ident = sa_get(ace, "dialogIdentifier");
    if (![ident isKindOfClass:[NSString class]] || !ident.length) {
        // No identifier: only take it over when the utterance was a question.
        return gQuestionLooksLikeQuestion;
    }

    SAIConfig *cfg = [SAIConfig shared];

    // Siri gave up parsing, but we may still hold the recognised text; answer it when it
    // looks like a real question (e.g. "河北段呢" after a previous answer).
    if ([ident hasPrefix:@"gibberish#"]) return gQuestionLooksLikeQuestion;

    // Siri asking "which one?" usually means it wants to show a map/list; we already have
    // the recognised question, so answer it instead of bouncing the user through choices.
    if ([ident hasPrefix:@"COMMON#"] || [ident hasPrefix:@"Disambiguation"]) return gQuestion[0] != 0;

    // Web fallback and encyclopedia summaries.
    if ([ident hasPrefix:@"WEBINDEX#"]) return YES;
    if ([ident hasPrefix:@"KG#"]) return cfg.interceptWiki;

    // Siri's scripted small talk ("你好" -> dalHello): the natural place for a model.
    if ([ident hasPrefix:@"dynamicCannedDucs#"]) return cfg.interceptCanned;
    if ([ident hasPrefix:@"SocialConversation#"]) return cfg.interceptCanned;
    if ([ident hasPrefix:@"canned$"]) return cfg.interceptCanned;

    // Any other answer to a question (clock#, weather#, ...) goes to the model too.
    if (cfg.interceptAllQuestions && gQuestionLooksLikeQuestion) return YES;

    return NO;
}

static void sa_describe(id item) {
    id ace = sa_get(item, "aceObject");
    NSString *cls = NSStringFromClass([item class]);
    NSString *aceCls = ace ? NSStringFromClass([ace class]) : @"-";
    NSString *ident = ace ? sa_get(ace, "dialogIdentifier") : nil;
    SAILog(@"item %s ace=%s id=%s", cls.UTF8String, aceCls.UTF8String,
           [ident isKindOfClass:[NSString class]] ? ident.UTF8String : "-");
}

// Rewrites one item (conversation item or bare ACE object). Returns YES when it changed.
static BOOL sa_rewrite_item(id item, const char *answer) {
    id ace = sa_get(item, "aceObject");
    if (!ace) ace = item;
    if (!sa_should_intercept(ace)) return NO;

    NSString *spoken = [NSString stringWithUTF8String:answer];
    NSString *shown = spoken;

    // Web cards read better with the plain sentence and no source attribution.
    sa_set(ace, "setText:", shown);
    sa_set(ace, "setSpeakableText:", spoken);
    sa_set(ace, "setRedactedText:", shown);
    sa_set(ace, "setRedactedSpeakableText:", spoken);
    sa_set(ace, "setDialogIdentifier:", @"");
    SAILog(@"rewrote %s (%lu chars)", NSStringFromClass([ace class]).UTF8String,
           (unsigned long)spoken.length);
    return YES;
}

static void sa_handle_items(id self, id items, const char *origAnswerPrefix) {
    SAIConfig *cfg = [SAIConfig shared];
    if (!cfg.enabled) return;

    BOOL arrayLike = [items respondsToSelector:sel_registerName("count")] &&
                     [items respondsToSelector:sel_registerName("objectAtIndex:")];

    NSArray *list = arrayLike ? (NSArray *)items : (items ? @[items] : @[]);
    NSUInteger n = [list count];
    if (!n) return;

    if (cfg.debug) SAILog(@"add %lu item(s), state=%d", (unsigned long)n, gState);

    // 1. Learn the question if it was not seen earlier, and start the request early.
    BOOL hasInterceptable = NO;
    for (id item in list) {
        sa_describe(item);
        id ace = sa_get(item, "aceObject");
        if (ace && sa_should_intercept(ace)) hasInterceptable = YES;

        if (gQuestion[0] == '\0') {
            NSString *cls = NSStringFromClass([item class]);
            id candidate = ace ?: item;
            NSString *candCls = NSStringFromClass([candidate class]);
            if ((cls && [cls containsString:@"SpeechRecognized"]) ||
                (candCls && [candCls containsString:@"SpeechRecognized"])) {
                NSString *q = sa_question_from_command(candidate);
                if (q.length) {
                    pthread_mutex_lock(&gLock);
                    sa_copy(gQuestion, q.UTF8String, sizeof(gQuestion));
                    int gen = ++gGen;
                    gState = SA_IDLE;
                    pthread_mutex_unlock(&gLock);
                    (void)gen;
                    SAILog(@"question from item: %@", q);
                    sa_start(q.UTF8String);
                }
            }
        }
    }

    if (!hasInterceptable) return;

    // 2. Block briefly for the model answer, then swap the card contents.
    char answer[8192];
    double wait = cfg.displayWait;

    if (gQuestion[0] == '\0') {
        SAILog(@"interceptable item but no question captured; leaving Siri alone");
        return;
    }

    if (!sa_collect(answer, sizeof(answer), wait)) {
        if (cfg.speakErrors && answer[0]) {
            SAILog(@"no answer (%s); speaking the reason", answer);
        } else {
            SAILog(@"no answer (%s); keeping Siri's result", answer);
            return;
        }
    }

    BOOL changed = NO;
    for (id item in list) {
        if (sa_rewrite_item(item, answer)) changed = YES;
    }
    (void)origAnswerPrefix;
    if (!changed) SAILog(@"nothing rewritten");
}

#pragma mark - hooks

// iOS 15/16 conversation store: cards are added as ACE views, not conversation items.
static BOOL sa_is_snippet(id v);

// Light normalisation so TTS does not spell symbols out loud ("百分号", "摄氏度").
static NSString *sa_speech_text(NSString *text) {
    if (!text.length) return text;
    NSMutableString *s = [text mutableCopy];

    NSRegularExpression *url = [NSRegularExpression regularExpressionWithPattern:
        @"(https?://|www\\.)\\S+" options:0 error:NULL];
    [url replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];

    NSArray *pairs = @[
        @[@"km/h", @"公里每小时"], @[@"km", @"公里"], @[@"kg", @"公斤"],
        @[@"cm", @"厘米"], @[@"mm", @"毫米"], @[@"℃", @"摄氏度"], @[@"°C", @"摄氏度"],
        @[@"%", @"百分之"], @[@"→", @"到"], @[@"≈", @"约"], @[@"±", @"正负"],
        @[@"×", @"乘"], @[@"÷", @"除以"], @[@"=", @"等于"], @[@"&", @"和"],
        @[@"·", @" "], @[@"…", @"，"], @[@"~", @"大约"],
    ];
    for (NSArray *p in pairs) {
        [s replaceOccurrencesOfString:p[0] withString:p[1] options:0
                                range:NSMakeRange(0, s.length)];
    }

    NSRegularExpression *spaces = [NSRegularExpression regularExpressionWithPattern:
        @"[ \\t]{2,}" options:0 error:NULL];
    [spaces replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@" "];

    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

// First sentences for speech; the bubble keeps the whole answer.
static NSString *sa_speech_excerpt(NSString *text, NSUInteger maxChars) {
    if (text.length <= maxChars) return text;
    NSRange stop = [text rangeOfString:@"。" options:0
                                 range:NSMakeRange(0, MIN(text.length, maxChars + 60))];
    if (stop.location != NSNotFound) return [text substringToIndex:stop.location + 1];
    return [[text substringToIndex:maxChars] stringByAppendingString:@"…"];
}
static BOOL sa_rewrite_ace_view(id view, const char *answer) {
    if (!view) return NO;
    if (sa_is_snippet(view)) return NO;   // result cards are hidden, not rewritten

    if ([view isKindOfClass:[NSArray class]]) {
        BOOL any = NO;
        for (id v in (NSArray *)view) {
            if (sa_rewrite_ace_view(v, answer)) any = YES;
        }
        return any;
    }

    if (sa_should_intercept(view)) {
        NSString *spoken = [NSString stringWithUTF8String:answer];
        NSString *speech = sa_speech_excerpt(sa_speech_text(spoken), 140);
        int applied = 0;
        applied += sa_set(view, "setText:", spoken) ? 1 : 0;
        applied += sa_set(view, "setSpeakableText:", speech) ? 1 : 0;
        applied += sa_set(view, "setRedactedText:", spoken) ? 1 : 0;
        applied += sa_set(view, "setRedactedSpeakableText:", speech) ? 1 : 0;
        sa_set(view, "setDialogIdentifier:", @"");
        SAILog(@"rewrote ACE %s (%d fields, %lu chars)", class_getName(object_getClass(view)),
               applied, (unsigned long)spoken.length);
        SAILog(@"answer: %@", spoken.length > 80 ? [spoken substringToIndex:80] : spoken);
        return applied > 0;
    }

    id nested = sa_get(view, "views");
    if ([nested isKindOfClass:[NSArray class]]) {
        BOOL any = NO;
        for (id child in (NSArray *)nested) {
            if (sa_rewrite_ace_view(child, answer)) any = YES;
        }
        return any;
    }
    return NO;
}

static BOOL sa_any_interceptable(id views) {
    if (!views) return NO;
    if (![views isKindOfClass:[NSArray class]]) {
        if (sa_should_intercept(views)) return YES;
        id nested = sa_get(views, "views");
        return nested ? sa_any_interceptable(nested) : NO;
    }
    for (id v in (NSArray *)views) {
        if (sa_should_intercept(v)) return YES;
        id nested = sa_get(v, "views");
        if (nested && sa_any_interceptable(nested)) return YES;
    }
    return NO;
}

static void sa_describe_views(id views) {
    if (![SAIConfig shared].debug || !views) return;
    if (![views isKindOfClass:[NSArray class]]) views = @[views];
    for (id v in (NSArray *)views) {
        NSString *ident = sa_get(v, "dialogIdentifier");
        SAILog(@"ace %s id=%s text=%s", class_getName(object_getClass(v)),
               [ident isKindOfClass:[NSString class]] ? ident.UTF8String : "-",
               [(sa_get(v, "text") ?: @"-") description].UTF8String);
        id nested = sa_get(v, "views");
        if ([nested isKindOfClass:[NSArray class]]) sa_describe_views(nested);
    }
}

static BOOL sa_is_snippet(id v) {
    const char *n = class_getName(object_getClass(v));
    return n && strstr(n, "Snippet") != NULL;
}

// Rewrites the spoken line and, when configured, drops the supplementary web/百科 card so
// Siri shows the model's answer instead of a page of search results.
static NSString *sa_card_text(id view, int depth) {
    if (!view || depth > 3) return nil;
    if ([view isKindOfClass:[NSString class]]) return view;
    if ([view isKindOfClass:[NSArray class]]) {
        NSMutableString *acc = [NSMutableString string];
        for (id v in (NSArray *)view) {
            NSString *t = sa_card_text(v, depth + 1);
            if (t.length) [acc appendFormat:@" %@", t];
        }
        return acc.length ? acc : nil;
    }
    static const char *getters[] = { "title", "text", "snippet", "subtitle", "desc", NULL };
    for (int i = 0; getters[i]; i++) {
        id v = sa_get(view, getters[i]);
        if ([v isKindOfClass:[NSString class]] && [v length]) return v;
    }
    id nested = sa_get(view, "views");
    if (nested) return sa_card_text(nested, depth + 1);
    return nil;
}

// "auto" keeps the card only when its text plausibly matches what was asked.
static BOOL sa_card_relevant(id card, NSString *question) {
    if (!question.length) return NO;
    NSString *text = sa_card_text(card, 0);
    if (!text.length) return NO;

    // Whole words work for latin text; CJK needs sliding windows (no spaces in Chinese).
    for (NSString *raw in [question componentsSeparatedByCharactersInSet:
             [NSCharacterSet whitespaceAndNewlineCharacterSet]]) {
        NSString *t = [raw stringByTrimmingCharactersInSet:[NSCharacterSet punctuationCharacterSet]];
        if (t.length >= 2 && [text rangeOfString:t].location != NSNotFound) return YES;
    }

    NSUInteger n = question.length;
    for (NSUInteger len = 2; len <= 6 && len <= n; len++) {
        for (NSUInteger i = 0; i + len <= n; i++) {
            NSString *sub = [question substringWithRange:NSMakeRange(i, len)];
            if ([sub rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location
                != NSNotFound) {
                continue;
            }
            if ([text rangeOfString:sub].location != NSNotFound) return YES;
        }
    }
    return NO;
}
static void sa_process_views(id views, id paths, id *outViews, id *outPaths) {
    SAIConfig *cfg = [SAIConfig shared];
    *outViews = views;
    *outPaths = paths;
    if (!cfg.enabled || !views) return;

    sa_describe_views(views);
    if (!sa_any_interceptable(views)) return;

    if (gQuestion[0] == '\0') {
        SAILog(@"interceptable ACE views but no question captured");
        return;
    }

    char answer[8192];
    if (!sa_collect(answer, sizeof(answer), cfg.displayWait)) {
        SAILog(@"no answer (%s); keeping Siri's result", answer);
        return;
    }
    if (!sa_rewrite_ace_view(views, answer)) {
        SAILog(@"ACE views not rewritten");
        return;
    }
    if (![views isKindOfClass:[NSArray class]]) return;
    if ([[SAIConfig shared].cardMode.lowercaseString isEqualToString:@"keep"]) return;

    NSArray *arr = views;
    NSMutableArray *kept = [NSMutableArray array];
    NSMutableArray *keptPaths = [NSMutableArray array];
    BOOL pathsAlign = [paths isKindOfClass:[NSArray class]] &&
                      [(NSArray *)paths count] == arr.count;

    NSString *mode = [SAIConfig shared].cardMode.lowercaseString;
    NSString *question = gQuestion[0] ? [NSString stringWithUTF8String:gQuestion] : nil;

    for (NSUInteger i = 0; i < arr.count; i++) {
        id v = arr[i];
        NSString *ident = sa_get(v, "dialogIdentifier");
        BOOL snippet = sa_is_snippet(v) && ![ident isKindOfClass:[NSString class]];
        BOOL drop = NO;
        if (snippet) {
            if ([mode isEqualToString:@"keep"]) drop = NO;
            else if ([mode isEqualToString:@"hide"]) drop = YES;
            else drop = !sa_card_relevant(v, question);   // auto
        }
        if (drop) continue;
        [kept addObject:v];
        if (pathsAlign) [keptPaths addObject:((NSArray *)paths)[i]];
    }

    if (kept.count && kept.count != arr.count) {
        *outViews = kept;
        if (pathsAlign) *outPaths = keptPaths;
        SAILog(@"hid %lu result card(s)", (unsigned long)(arr.count - kept.count));
    }
}

#pragma mark - hooks v2 (per-class originals, own implementations only)

#define SA_MAX_HOOKS 64
typedef struct { Class cls; SEL sel; IMP imp; } SAHookSlot;
static SAHookSlot gHooks[SA_MAX_HOOKS];
static int gHookCount;
static _Thread_local int gDepth;

static BOOL sa_implements(Class cls, SEL sel) {
    if (!cls) return NO;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    BOOL found = NO;
    for (unsigned int i = 0; i < n; i++) {
        if (sel_isEqual(method_getName(ms[i]), sel)) { found = YES; break; }
    }
    free(ms);
    return found;
}

static IMP sa_orig(Class start, SEL sel) {
    for (Class c = start; c; c = class_getSuperclass(c)) {
        for (int i = 0; i < gHookCount; i++) {
            if (gHooks[i].cls == c && sel_isEqual(gHooks[i].sel, sel)) return gHooks[i].imp;
        }
    }
    return NULL;
}

static void sa_hook2(Class cls, SEL sel, IMP repl) {
    if (!cls || !sel || !sa_implements(cls, sel)) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    char *ret = method_copyReturnType(m);
    BOOL voidRet = (ret && ret[0] == 'v');
    free(ret);
    if (!voidRet) return;

    if (gHookCount < SA_MAX_HOOKS) {
        gHooks[gHookCount].cls = cls;
        gHooks[gHookCount].sel = sel;
        gHooks[gHookCount].imp = method_getImplementation(m);
        gHookCount++;
    }
    method_setImplementation(m, repl);
    SAILogAlways(@"hooked -[%s %s]", class_getName(cls), sel_getName(sel));
}

#define SA_ENTER() \
    IMP _o = sa_orig(object_getClass(self), _cmd); \
    BOOL _work = (gDepth == 0); \
    if (_work) gDepth++

#define SA_LEAVE(...) \
    if (_work) gDepth--

static void h2_addRecognized(id self, SEL _cmd, id command) {
    SA_ENTER();
    if (_work) {
        @autoreleasepool {
            if ([SAIConfig shared].enabled) {
                NSString *q = sa_question_from_command(command);
                if (q.length) {
                    pthread_mutex_lock(&gLock);
                    sa_copy(gQuestion, q.UTF8String, sizeof(gQuestion));
                    gGen++;
                    gState = SA_IDLE;
                    gAnswer[0] = '\0';
                    gError[0] = '\0';
                    pthread_mutex_unlock(&gLock);
                    gQuestionLooksLikeQuestion = sa_looks_like_question(q) && !sa_looks_like_action(q);
                    SAILog(@"question: %@ (question=%d)", q, gQuestionLooksLikeQuestion);
                    sa_start(q.UTF8String);
                } else {
                    SAILog(@"recognized command yielded no text: %s",
                           class_getName(object_getClass(command)));
                }
            }
        }
    }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id))_o)(self, _cmd, command);
}

static void h2_addRecogUpdate(id self, SEL _cmd, id phrases, id utterances, id refId) {
    SA_ENTER();
    if (_work && [SAIConfig shared].debug) {
        @autoreleasepool {
            NSString *u = [utterances description];
            NSString *p = [phrases description];
            if (u.length > 200) u = [u substringToIndex:200];
            if (p.length > 200) p = [p substringToIndex:200];
            SAILog(@"recognition update: utterances=%@ phrases=%@", u, p);
        }
    }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id, id, id))_o)(self, _cmd, phrases, utterances, refId);
}

static void h2_addItems(id self, SEL _cmd, id items) {
    SA_ENTER();
    if (_work) { @autoreleasepool { sa_handle_items(self, items, NULL); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id))_o)(self, _cmd, items);
}

static void h2_addItem(id self, SEL _cmd, id item) {
    SA_ENTER();
    if (_work) { @autoreleasepool { sa_handle_items(self, item, NULL); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id))_o)(self, _cmd, item);
}

static void h2_insertItem(id self, SEL _cmd, id item, unsigned long idx) {
    SA_ENTER();
    if (_work) { @autoreleasepool { sa_handle_items(self, item, NULL); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id, unsigned long))_o)(self, _cmd, item, idx);
}

static void h2_addAce3(id self, SEL _cmd, id views, id phase, id paths) {
    SA_ENTER();
    id keepV = views, keepP = paths;
    if (_work) { @autoreleasepool { sa_process_views(views, paths, &keepV, &keepP); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id, id, id))_o)(self, _cmd, keepV, phase, keepP);
}

static void h2_addAce4(id self, SEL _cmd, id views, id phase, id cmdId, id paths) {
    SA_ENTER();
    id keepV = views, keepP = paths;
    if (_work) { @autoreleasepool { sa_process_views(views, paths, &keepV, &keepP); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id, id, id, id))_o)(self, _cmd, keepV, phase, cmdId, keepP);
}

static void h2_addAce6(id self, SEL _cmd, id views, id phase, id cmdId, id paths,
                       BOOL supplemental, BOOL immersive) {
    SA_ENTER();
    id keepV = views, keepP = paths;
    if (_work) { @autoreleasepool { sa_process_views(views, paths, &keepV, &keepP); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id, id, id, id, BOOL, BOOL))_o)(
        self, _cmd, keepV, phase, cmdId, keepP, supplemental, immersive);
}

static void h2_addAceChild(id self, SEL _cmd, id views, id phase, id cmdId, id parentId) {
    SA_ENTER();
    id keepV = views;
    if (_work) { @autoreleasepool { sa_process_views(views, nil, &keepV, NULL); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id, id, id, id))_o)(self, _cmd, keepV, phase, cmdId, parentId);
}

static void h2_addAceObjects(id self, SEL _cmd, id objects, id type, id phase, id parentId) {
    SA_ENTER();
    id keepV = objects;
    if (_work) { @autoreleasepool { sa_process_views(objects, nil, &keepV, NULL); } }
    SA_LEAVE();
    if (_o) ((void (*)(id, SEL, id, id, id, id))_o)(self, _cmd, keepV, type, phase, parentId);
}

#pragma mark - entry

__attribute__((constructor)) static void SiriAIInit(void) {
    @autoreleasepool {
        SAIConfig *cfg = [SAIConfig shared];
        SAILogAlways(@"loaded into %@ (pid %d), enabled=%d, debug=%d, config=%@, key=%d chars",
                     [[NSProcessInfo processInfo] processName], getpid(), cfg.enabled, cfg.debug,
                     cfg.source ?: @"none", (int)cfg.apiKey.length);
        SAILogAlways(@"log file: %@", SAILogPath() ?: @"(none writable)");

        Class conv = objc_getClass("AFConversation");
        if (cfg.debug) {
            // Helps identify the right hook points on a new OS build.
            unsigned int total = 0;
            Class *all = objc_copyClassList(&total);
            int shown = 0;
            for (unsigned int i = 0; i < total && shown < 40; i++) {
                const char *n = class_getName(all[i]);
                if (!n) continue;
                if (strstr(n, "AFConversation") || strstr(n, "SiriShared") || strstr(n, "SRUIF")) {
                    SAILog(@"class: %s", n);
                    shown++;
                }
            }
            free(all);
        }
        if (!conv) {
            SAILog(@"AFConversation not present in this process; nothing to hook");
            return;
        }
        SAILog(@"AFConversation methods of interest:");
        if (cfg.debug) {
            unsigned int count = 0;
            Method *methods = class_copyMethodList(conv, &count);
            for (unsigned int i = 0; i < count; i++) {
                const char *n = sel_getName(method_getName(methods[i]));
                if (strstr(n, "add") || strstr(n, "insert") || strstr(n, "Item")) {
                    SAILog(@"  -%s", n);
                }
            }
            free(methods);
        }

        // iOS 15/16 keeps the conversation in AFConversation; SiriUI wraps it as
        // SRUIFConversation. Hook whichever classes actually implement the methods.
        const char *classNames[] = { "AFConversation", "SRUIFConversation", NULL };
        for (int i = 0; classNames[i]; i++) {
            Class klass = objc_getClass(classNames[i]);
            if (!klass) { SAILog(@"class %s absent in this process", classNames[i]); continue; }
            SAILogAlways(@"hooking %s", classNames[i]);

            sa_hook2(klass, sel_registerName("addItemForSpeechRecognizedCommand:"), (IMP)h2_addRecognized);
            sa_hook2(klass, sel_registerName("addRecognitionUpdateWithPhrases:utterances:refId:"), (IMP)h2_addRecogUpdate);
            sa_hook2(klass, sel_registerName("addItems:"), (IMP)h2_addItems);
            sa_hook2(klass, sel_registerName("addItem:"), (IMP)h2_addItem);
            sa_hook2(klass, sel_registerName("insertItem:atIndex:"), (IMP)h2_insertItem);
            sa_hook2(klass, sel_registerName("addItemsForAceViews:withDialogPhase:atIndexPaths:"), (IMP)h2_addAce3);
            sa_hook2(klass, sel_registerName("_addItemsForAceViews:withDialogPhase:fromCommandWithIdentifier:atIndexPaths:"), (IMP)h2_addAce4);
            sa_hook2(klass, sel_registerName("_addItemsForAceViews:withDialogPhase:fromCommandWithIdentifier:atIndexPaths:isSupplemental:isImmersiveExperience:"), (IMP)h2_addAce6);
            sa_hook2(klass, sel_registerName("_addItemsForAceViews:withDialogPhase:fromCommandWithIdentifier:asChildrenOfItemWithIdentifier:"), (IMP)h2_addAceChild);
            sa_hook2(klass, sel_registerName("addItemsForAceObjects:type:dialogPhase:asChildrenOfItemWithIdentifier:"), (IMP)h2_addAceObjects);
        }
    }
}
