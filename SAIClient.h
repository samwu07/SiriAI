#import <Foundation/Foundation.h>

NSString *SAIAsk(NSString *question, NSError **outErr);
NSString *SAIAskModel(NSString *question, NSString *model, NSError **outErr);
void SAIForgetConversation(void);
