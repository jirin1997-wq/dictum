#import "ObjCExceptions.h"
#import <objc/objc-exception.h>

NSException *DictumCatchException(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *exception) {
        return exception;
    }
}

static void (^loggerBlock)(NSString *) = nil;
static NSInteger remaining = 0;
static objc_exception_preprocessor previousPreprocessor = NULL;

static id logException(id object) {
    // Atomic counter: exceptions may be thrown on any thread.
    if (loggerBlock && __atomic_fetch_sub(&remaining, 1, __ATOMIC_RELAXED) > 0) {
        NSString *line;
        if ([object isKindOfClass:[NSException class]]) {
            NSException *exception = object;
            line = [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason ?: @"-"];
        } else {
            line = [NSString stringWithFormat:@"%@", object];
        }
        // The preprocessor runs before unwinding, so this is the stack of the code that threw.
        NSArray<NSString *> *stack = [NSThread callStackSymbols];
        NSRange range = NSMakeRange(0, MIN(stack.count, (NSUInteger)30));
        NSString *text = [NSString stringWithFormat:@"%@ | vlákno=%@\n%@", line,
                          NSThread.isMainThread ? @"hlavní" : @"jiné",
                          [[stack subarrayWithRange:range] componentsJoinedByString:@"\n"]];
        loggerBlock(text);
    }
    return previousPreprocessor ? previousPreprocessor(object) : object;
}

void DictumInstallExceptionLogger(NSInteger limit, void (^logger)(NSString *line)) {
    loggerBlock = [logger copy];
    remaining = limit;
    previousPreprocessor = objc_setExceptionPreprocessor(logException);
}
