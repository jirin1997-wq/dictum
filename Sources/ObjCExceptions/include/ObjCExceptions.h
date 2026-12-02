#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Swift cannot catch Objective-C exceptions. When one is thrown through Swift code, it unwinds without cleanup.
/// On the main thread this left a dangling pointer to the current executor, and a later main-actor check crashed
/// (AVAudioEngine installTap after a microphone change, Nov 2026).

/// Runs `block` and returns the exception it threw, or nil.
NSException *_Nullable DictumCatchException(NS_NOESCAPE void (^block)(void));

/// Calls `logger` with a one-line description and the call stack for every Objective-C exception thrown in the
/// process, including those that AppKit catches and discards. Stops after `limit` exceptions.
void DictumInstallExceptionLogger(NSInteger limit, void (^logger)(NSString *line));

NS_ASSUME_NONNULL_END
