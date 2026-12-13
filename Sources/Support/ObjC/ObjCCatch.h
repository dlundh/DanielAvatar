#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Runs `block`, turning an Objective-C exception (which Swift can't catch) into a returned error.
/// AVAudioEngine throws these, e.g. when a player is started while its engine has stopped.
NSError * _Nullable DACatchObjC(NS_NOESCAPE void (^block)(void));
NS_ASSUME_NONNULL_END
