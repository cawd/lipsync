#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Installs process-wide network filtering. Call once, before any URL session exists.
@interface LSEgressHooks : NSObject
+ (void)installProtocol:(Class)protocolClass webSocketAllowed:(BOOL (^)(NSURL *_Nullable url))allowed;
@end
NS_ASSUME_NONNULL_END
