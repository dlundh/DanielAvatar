#import "ObjCCatch.h"

NSError * _Nullable DACatchObjC(NS_NOESCAPE void (^block)(void)) {
    @try {
        block();
        return nil;
    } @catch (NSException *e) {
        return [NSError errorWithDomain:e.name code:1
                               userInfo:@{NSLocalizedDescriptionKey: e.reason ?: e.name}];
    }
}
