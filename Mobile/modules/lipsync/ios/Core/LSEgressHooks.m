#import "LSEgressHooks.h"
#import <objc/runtime.h>

static Class lsProtocol;
static BOOL (^lsWebSocketAllowed)(NSURL *);
static IMP lsDefault, lsEphemeral, lsSocketInit;

static NSURLSessionConfiguration *lsFiltered(NSURLSessionConfiguration *config) {
  NSArray *existing = config.protocolClasses ?: @[];
  if (![existing containsObject:lsProtocol]) {
    config.protocolClasses = [@[lsProtocol] arrayByAddingObjectsFromArray:existing];
  }
  return config;
}

static id lsDefaultConfig(id self, SEL _cmd) {
  return lsFiltered(((id (*)(id, SEL))lsDefault)(self, _cmd));
}

static id lsEphemeralConfig(id self, SEL _cmd) {
  return lsFiltered(((id (*)(id, SEL))lsEphemeral)(self, _cmd));
}

// Background sessions ignore custom protocols, so run them in process.
static id lsBackgroundConfig(id self, SEL _cmd, NSString *identifier) {
  return [NSURLSessionConfiguration defaultSessionConfiguration];
}

static id lsSocket(id self, SEL _cmd, NSURLRequest *request, NSArray *protocols, id policy) {
  if (!lsWebSocketAllowed(request.URL)) {
    // Nothing listens on the discard port, so the socket fails to open.
    request = [NSURLRequest requestWithURL:[NSURL URLWithString:@"ws://127.0.0.1:9/"]];
  }
  return ((id (*)(id, SEL, id, id, id))lsSocketInit)(self, _cmd, request, protocols, policy);
}

@implementation LSEgressHooks

#if !DEBUG
+ (void)load {
  Class egress = NSClassFromString(@"LSEgress");
  [egress performSelector:NSSelectorFromString(@"install")];
}
#endif

+ (void)installProtocol:(Class)protocolClass webSocketAllowed:(BOOL (^)(NSURL *))allowed {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    lsProtocol = protocolClass;
    lsWebSocketAllowed = [allowed copy];
    [NSURLProtocol registerClass:protocolClass];
    Class config = [NSURLSessionConfiguration class];
    lsDefault = method_setImplementation(class_getClassMethod(config, @selector(defaultSessionConfiguration)), (IMP)lsDefaultConfig);
    lsEphemeral = method_setImplementation(class_getClassMethod(config, @selector(ephemeralSessionConfiguration)), (IMP)lsEphemeralConfig);
    method_setImplementation(class_getClassMethod(config, @selector(backgroundSessionConfigurationWithIdentifier:)), (IMP)lsBackgroundConfig);
    Class socket = NSClassFromString(@"SRWebSocket");
    Method init = socket ? class_getInstanceMethod(socket, NSSelectorFromString(@"initWithURLRequest:protocols:securityPolicy:")) : NULL;
    if (init) {
      lsSocketInit = method_setImplementation(init, (IMP)lsSocket);
    } else {
      NSLog(@"LipSync: WebSocket filter unavailable");
    }
  });
}

@end
