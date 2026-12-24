#import <Foundation/Foundation.h>
#import "sherpa-onnx/c-api/c-api.h"

/// Runs `block` and returns the text of an Objective-C exception, or nil.
/// AVFoundation throws these for a wrong camera setting; Swift cannot catch them and would crash.
static inline NSString *_Nullable PRTry(void (NS_NOESCAPE ^_Nonnull block)(void)) {
    @try { block(); return nil; }
    @catch (NSException *e) { return [NSString stringWithFormat:@"%@: %@", e.name, e.reason]; }
}
