#import <Foundation/Foundation.h>

#define SAI_PREFS_PATH @"/var/mobile/Library/Preferences/com.siriai.plist"
#define SAI_LOG_PATH   @"/var/mobile/Library/Logs/SiriAI.log"

@interface SAIConfig : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL      enabled;
@property (nonatomic, readonly) BOOL      debug;
@property (nonatomic, readonly) NSString *baseURL;
@property (nonatomic, readonly) NSString *apiKey;
@property (nonatomic, readonly) NSString *model;
@property (nonatomic, readonly) NSString *fallbackModel;
@property (nonatomic, readonly) NSString *systemPrompt;
@property (nonatomic, readonly) double    timeout;
@property (nonatomic, readonly) BOOL      interceptWiki;
@property (nonatomic, readonly) BOOL      interceptCanned;
@property (nonatomic, readonly) BOOL      speakErrors;
@property (nonatomic, readonly) NSInteger historyTurns;
@property (nonatomic, readonly) NSString *thinking;
@property (nonatomic, readonly) NSString *webSearchMode;
@property (nonatomic, readonly) double    historyIdleMinutes;
@property (nonatomic, readonly) BOOL      webSearch;
@property (nonatomic, readonly) BOOL      readLinks;
@property (nonatomic, readonly) NSInteger maxTokens;
@property (nonatomic, readonly) double    displayWait;
@property (nonatomic, readonly) NSString *cardMode;
@property (nonatomic, readonly) BOOL      interceptAllQuestions;
@property (nonatomic, readonly) BOOL      stripMarkdown;

- (void)reload;
- (NSString *)source;

@end

void SAILog(NSString *fmt, ...);
void SAILogAlways(NSString *fmt, ...);
NSString *SAILogPath(void);
