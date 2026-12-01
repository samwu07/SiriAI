// End-to-end smoke test for SiriAI.dylib without Siri:
// fakes AFConversation / ACE objects, serves a canned OpenAI response on 127.0.0.1,
// dlopens the tweak and checks that the card text got replaced.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <unistd.h>
#import <pthread.h>

#pragma mark - fake Siri model objects

@interface FakeCommand : NSObject
@end
@implementation FakeCommand
- (id)af_bestTextInterpretation { return @"量子纠缠是什么"; }
@end

@interface FakeACE : NSObject
@property (nonatomic, copy) NSString *dialogIdentifier;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, copy) NSString *speakableText;
@end
@implementation FakeACE
@end

@interface AFConversationItem : NSObject
@property (nonatomic, strong) id aceObject;
@end
@implementation AFConversationItem
@end
static NSArray *gLastViews = nil;

@interface SACardSnippet : NSObject
@property (nonatomic, copy) NSString *title;
@end
@implementation SACardSnippet
@end

@interface AFConversation : NSObject
- (void)addItemForSpeechRecognizedCommand:(id)command;
- (void)addItems:(id)items;
- (void)addItemsForAceViews:(id)v withDialogPhase:(id)p atIndexPaths:(id)i;
@end
@implementation AFConversation
- (void)addItemForSpeechRecognizedCommand:(id)command { (void)command; }
- (void)addItems:(id)items { (void)items; }
- (void)addItemsForAceViews:(id)v withDialogPhase:(id)p atIndexPaths:(id)i {
    gLastViews = [v copy];
    (void)p; (void)i;
}
@end
static const char *kBody =
    "{\"choices\":[{\"message\":{\"role\":\"assistant\","
    "\"content\":\"**量子纠缠**是两个粒子共享同一量子态，测量一个会立刻影响另一个。\\n\\n- 参考：[维基](https://zh.wikipedia.org/wiki/量子纠缠)\\n- `EPR` 佯谬\"}}]}";

static void *serve(void *arg) {
    int fd = (int)(long)arg;
    char buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    if (n > 0) {
        buf[n] = 0;
        fprintf(stderr, "[server] %.*s\n", (int)(strchr(buf, '\r') ? strchr(buf, '\r') - buf : 40), buf);
    }
    char resp[1024];
    int len = snprintf(resp, sizeof(resp),
                       "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                       "Content-Length: %zu\r\nConnection: close\r\n\r\n%s",
                       strlen(kBody), kBody);
    write(fd, resp, len);
    close(fd);
    return NULL;
}

static int start_server(void) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_port = htons(18081);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) { perror("bind"); return -1; }
    listen(s, 4);
    return s;
}

static void *accept_loop(void *arg);

int main(int argc, char **argv) {
    @autoreleasepool {
        int srv = start_server();
        if (srv < 0) return 1;

        NSString *prefs = @"/var/jb/tmp/test-siriai.plist";
        setenv("SIRIAI_PREFS", prefs.UTF8String, 1);
        NSDictionary *cfg = @{
            @"enabled": @YES,
            @"debug": @YES,
            @"baseURL": @"http://127.0.0.1:18081/v1",
            @"apiKey": @"test-key",
            @"model": @"test-model",
            @"timeout": @8.0,
            @"cardMode": @"auto",
        };
        [cfg writeToFile:prefs atomically:YES];

        // Accept connections in the background while the tweak talks to us.
        pthread_t at;
        pthread_create(&at, NULL, accept_loop, (void *)(long)srv);
        pthread_detach(at);

        void *h = dlopen("/var/jb/tmp/SiriAI.dylib", RTLD_NOW);
        if (!h) { fprintf(stderr, "dlopen failed: %s\n", dlerror()); return 1; }
        fprintf(stderr, "[test] tweak loaded\n");

        AFConversation *conv = [[AFConversation alloc] init];
        [conv addItemForSpeechRecognizedCommand:[[FakeCommand alloc] init]];

        FakeACE *ace = [[FakeACE alloc] init];
        ace.dialogIdentifier = @"WEBINDEX#1";
        ace.text = @"Siri 的原始网页结果";

        AFConversationItem *item = [[AFConversationItem alloc] init];
        item.aceObject = ace;

        [conv addItems:@[item]];

        fprintf(stderr, "[test] text      = %s\n", ace.text.UTF8String);
        fprintf(stderr, "[test] speakable = %s\n", ace.speakableText.UTF8String);
        fprintf(stderr, "[test] dialogId  = %s\n", ace.dialogIdentifier.UTF8String ?: "(nil)");

        FakeACE *ace2 = [[FakeACE alloc] init];
        ace2.dialogIdentifier = @"clock#answerTodayOrTomorrow";
        ace2.text = @"Siri 的原始网页结果 2";
        [conv addItemForSpeechRecognizedCommand:[[FakeCommand alloc] init]];
        [conv addItemsForAceViews:@[ace2, [[SACardSnippet alloc] init]] withDialogPhase:nil atIndexPaths:nil];
        fprintf(stderr, "[test] ace2 text = %s\n", ace2.text.UTF8String);
        fprintf(stderr, "[test] kept views = %lu (expect 1)\n", (unsigned long)gLastViews.count);
        fprintf(stderr, "[test] markdown-free = %d\n", ![ace2.text containsString:@"*"] && ![ace2.text containsString:@"["]);
        NSUInteger keptAfterHiddenCard = gLastViews.count;

        FakeACE *ace3 = [[FakeACE alloc] init];
        ace3.dialogIdentifier = @"WEBINDEX#default3";
        ace3.text = @"原始网页结果 3";
        SACardSnippet *titled = [[SACardSnippet alloc] init];
        titled.title = @"量子纠缠 - 维基百科";
        [conv addItemForSpeechRecognizedCommand:[[FakeCommand alloc] init]];
        [conv addItemsForAceViews:@[ace3, titled] withDialogPhase:nil atIndexPaths:nil];
        NSUInteger keptAfterRelevantCard = gLastViews.count;
        fprintf(stderr, "[test] auto: hidden-card=%lu relevant-card=%lu (expect 1 / 2)\n",
                (unsigned long)keptAfterHiddenCard, (unsigned long)keptAfterRelevantCard);
        BOOL ok = [ace.text containsString:@"量子纠缠是两个粒子"] &&
                  ![ace2.text containsString:@"*"] &&
                  [ace2.text containsString:@"量子纠缠是两个粒子"] &&
                  keptAfterHiddenCard == 1 && keptAfterRelevantCard == 2 && [ace3.text containsString:@"量子纠缠"];


        fprintf(stderr, "[test] result: %s\n", ok ? "PASS" : "FAIL");
        return ok ? 0 : 1;
    }
}

static void *accept_loop(void *arg) {
    int srv = (int)(long)arg;
    for (int i = 0; i < 4; i++) {
        struct sockaddr_in c;
        socklen_t cl = sizeof(c);
        int fd = accept(srv, (struct sockaddr *)&c, &cl);
        if (fd < 0) break;
        pthread_t t;
        pthread_create(&t, NULL, serve, (void *)(long)fd);
        pthread_detach(t);
    }
    return NULL;
}
