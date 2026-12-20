#import "CEFBridge_Internal.h"
#include <time.h>

static NSString *const kCEFBridgeEvalErrorDomain = @"com.kelpie.browser.cef";
static NSString *const kCEFBridgeEvalConsolePrefix = @"__kelpie_eval__:";

static NSString *CEFBridgeCurrentISO8601Timestamp(void) {
    time_t now = time(NULL);
    struct tm utc_tm;
    gmtime_r(&now, &utc_tm);
    char buffer[32];
    size_t written = strftime(buffer, sizeof(buffer), "%Y-%m-%dT%H:%M:%SZ", &utc_tm);
    return written > 0
        ? [[NSString alloc] initWithBytes:buffer length:written encoding:NSASCIIStringEncoding]
        : @"";
}

static void FinishEval(CEFBridge *owner, NSString *identifier, NSString *result, NSError *error) {
    if (owner == nil || identifier.length == 0) {
        return;
    }
    [owner _finishEvalWithIdentifier:identifier result:result error:error];
}

@implementation CEFBridge (EvalConsole)

- (void)cefBridgeHandleConsoleMessage:(NSString *)message
                               source:(NSString *)source
                                 line:(NSInteger)line
                                level:(NSString *)level {
    if ([message hasPrefix:kCEFBridgeEvalConsolePrefix]) {
        NSString *payload = [message substringFromIndex:kCEFBridgeEvalConsolePrefix.length];
        NSData *data = [payload dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *decoded = data != nil ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *identifier = decoded[@"id"];
        if ([decoded[@"ok"] boolValue]) {
            FinishEval(self, identifier, CEFBridgeJSONStringForValue(decoded[@"value"]), nil);
        } else {
            NSString *messageText = decoded[@"error"] ?: @"JavaScript evaluation failed";
            NSError *error = [NSError errorWithDomain:kCEFBridgeEvalErrorDomain code:3 userInfo:@{NSLocalizedDescriptionKey: messageText}];
            FinishEval(self, identifier, nil, error);
        }
        return;
    }

    if (self.onConsoleMessage != nil) {
        NSString *boundedMessage = message ?: @"";
        if (boundedMessage.length > 8192) {
            NSRange seq = [boundedMessage rangeOfComposedCharacterSequenceAtIndex:8192];
            boundedMessage = [boundedMessage substringToIndex:seq.location];
        }
        NSDictionary *payload = @{
            @"text": boundedMessage,
            @"level": level ?: @"log",
            @"timestamp": CEFBridgeCurrentISO8601Timestamp(),
            @"source": source ?: @"",
            @"line": @(line),
        };
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onConsoleMessage != nil) {
                self.onConsoleMessage(payload);
            }
        });
    }
}

@end
