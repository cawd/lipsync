#import "LSEgressHooks.h"
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

static Class lsProtocol;
static LSURLCheck lsWebSocketAllowed, lsMediaAllowed, lsLinkAllowed;
static BOOL (^lsShareAllowed)(void);
static IMP lsDefault, lsEphemeral, lsSocketInit, lsPlayerItem, lsLink, lsPresent;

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

// AVFoundation loads media outside URL loading.
static id lsPlayer(id self, SEL _cmd, NSURL *url) {
  if (!lsMediaAllowed(url)) url = [NSURL fileURLWithPath:@"/dev/null"];
  return ((id (*)(id, SEL, id))lsPlayerItem)(self, _cmd, url);
}

static void lsOpenLink(id self, SEL _cmd, NSString *text, void (^resolve)(id), void (^reject)(NSString *, NSString *, NSError *)) {
  NSURL *url = [text isKindOfClass:[NSString class]] ? [NSURL URLWithString:text] : nil;
  if (!lsLinkAllowed(url)) {
    reject(@"E_BLOCKED", @"Opening a link needs https and a recent touch.", nil);
    return;
  }
  ((void (*)(id, SEL, id, id, id))lsLink)(self, _cmd, text, resolve, reject);
}

static void lsPresentController(id self, SEL _cmd, UIViewController *controller, BOOL animated, void (^done)(void)) {
  if ([controller isKindOfClass:[UIActivityViewController class]] && !lsShareAllowed()) {
    if (done) done();
    return;
  }
  ((void (*)(id, SEL, id, BOOL, id))lsPresent)(self, _cmd, controller, animated, done);
}

static IMP lsReplace(Method method, IMP replacement, const char *name) {
  if (!method) {
    NSLog(@"LipSync: %s filter unavailable", name);
    return NULL;
  }
  return method_setImplementation(method, replacement);
}

static Method lsInstance(NSString *cls, NSString *sel) {
  Class c = NSClassFromString(cls);
  return c ? class_getInstanceMethod(c, NSSelectorFromString(sel)) : NULL;
}

@implementation LSEgressHooks

#if !DEBUG
+ (void)load {
  Class egress = NSClassFromString(@"LSEgress");
  [egress performSelector:NSSelectorFromString(@"install")];
}
#endif

+ (void)installProtocol:(Class)protocolClass
       webSocketAllowed:(LSURLCheck)webSocket
           mediaAllowed:(LSURLCheck)media
            linkAllowed:(LSURLCheck)link
           shareAllowed:(BOOL (^)(void))share {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    lsProtocol = protocolClass;
    lsWebSocketAllowed = [webSocket copy];
    lsMediaAllowed = [media copy];
    lsLinkAllowed = [link copy];
    lsShareAllowed = [share copy];
    [NSURLProtocol registerClass:protocolClass];
    Class config = [NSURLSessionConfiguration class];
    lsDefault = method_setImplementation(class_getClassMethod(config, @selector(defaultSessionConfiguration)), (IMP)lsDefaultConfig);
    lsEphemeral = method_setImplementation(class_getClassMethod(config, @selector(ephemeralSessionConfiguration)), (IMP)lsEphemeralConfig);
    method_setImplementation(class_getClassMethod(config, @selector(backgroundSessionConfigurationWithIdentifier:)), (IMP)lsBackgroundConfig);
    lsSocketInit = lsReplace(lsInstance(@"SRWebSocket", @"initWithURLRequest:protocols:securityPolicy:"), (IMP)lsSocket, "WebSocket");
    Class player = NSClassFromString(@"AVPlayerItem");
    lsPlayerItem = lsReplace(player ? class_getClassMethod(player, NSSelectorFromString(@"playerItemWithURL:")) : NULL, (IMP)lsPlayer, "media");
    lsLink = lsReplace(lsInstance(@"RCTLinkingManager", @"openURL:resolve:reject:"), (IMP)lsOpenLink, "link");
    lsPresent = lsReplace(class_getInstanceMethod([UIViewController class], @selector(presentViewController:animated:completion:)), (IMP)lsPresentController, "share");
  });
}

@end
