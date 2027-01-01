#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
typedef BOOL (^LSURLCheck)(NSURL *_Nullable url);

/// Installs process-wide network filtering. Call once, before any URL session exists.
@interface LSEgressHooks : NSObject
+ (void)installProtocol:(Class)protocolClass
       webSocketAllowed:(LSURLCheck)webSocket
           mediaAllowed:(LSURLCheck)media
            linkAllowed:(LSURLCheck)link
           shareAllowed:(BOOL (^)(void))share;
@end
NS_ASSUME_NONNULL_END
