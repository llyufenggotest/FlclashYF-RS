#import "NECoreBridge.h"

#import <os/log.h>
#import <stdbool.h>
#import <stdint.h>
#import <string.h>
#import <unistd.h>

// The C ABI of libconcord_ios.a: concord/bins/ios/src/abi.rs and concord/crates/ffi/src.
typedef struct {
  uint32_t worker_threads;
  uint64_t memory_limit;
  uint64_t memory_safety_margin;
} ConcordIosOptions;

extern int32_t concord_start(const ConcordIosOptions *options);
extern void concord_memory_pressure(int32_t level);
extern uint64_t concord_open_callback(bool (*deliver)(void *context, const uint8_t *data, size_t len),
                                      void *context, void (*release)(void *context));
extern int32_t concord_send(uint64_t session, const uint8_t *data, size_t len);
extern void concord_close(uint64_t session);
extern uint64_t concord_adopt_fd(int32_t fd);
extern int32_t concord_listen(const char *path, const char *token);

typedef void (^NECoreReply)(NSDictionary *_Nullable reply);

static NSLock *NECoreLock(void) {
  static NSLock *lock;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ lock = [NSLock new]; });
  return lock;
}

static NSMutableDictionary<NSString *, NECoreReply> *NECorePending(void) {
  static NSMutableDictionary *pending;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ pending = [NSMutableDictionary new]; });
  return pending;
}

static uint64_t NECoreSession = 0;
static uint64_t NECoreNextId = 0;
static BOOL NECoreHelloDone = NO;

static os_log_t NECoreLogger(void) {
  static os_log_t logger;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    logger = os_log_create(NSBundle.mainBundle.bundleIdentifier.UTF8String, "Concord");
  });
  return logger;
}

static void NECoreRecordPhase(NSString *record) {
  Class diagnostics = NSClassFromString(@"SwitchDiagnostics");
  SEL selector = @selector(recordCorePhase:);
  if ([diagnostics respondsToSelector:selector]) {
    void (*recordCorePhase)(id, SEL, NSString *) =
        (void (*)(id, SEL, NSString *))[diagnostics methodForSelector:selector];
    recordCorePhase(diagnostics, selector, record);
  }
}

// One message out of the core, on a core thread: the answer to a pending call, or an event.
static bool NECoreDeliver(void *context, const uint8_t *data, size_t len) {
  @autoreleasepool {
    NSData *bytes = [NSData dataWithBytes:data length:len];
    NSDictionary *message = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
    if (![message isKindOfClass:NSDictionary.class]) {
      return true;
    }
    id rawId = message[@"id"];
    if (![rawId isKindOfClass:NSString.class]) {
      return true;
    }
    [NECoreLock() lock];
    NECoreReply reply = NECorePending()[rawId];
    [NECorePending() removeObjectForKey:rawId];
    [NECoreLock() unlock];
    if (reply != nil) {
      reply(message);
    }
  }
  return true;
}

static void NECoreSessionReleased(void *context) {
  [NECoreLock() lock];
  NECoreSession = 0;
  NECoreHelloDone = NO;
  NSArray<NECoreReply> *orphans = NECorePending().allValues;
  [NECorePending() removeAllObjects];
  [NECoreLock() unlock];
  for (NECoreReply reply in orphans) {
    reply(nil);
  }
}

static NSString *NECoreAppGroupPath(void) {
  NSString *bundle = NSBundle.mainBundle.bundleIdentifier ?: @"";
  NSString *base = [bundle hasSuffix:@".NECore"]
      ? [bundle substringToIndex:bundle.length - @".NECore".length]
      : bundle;
  NSString *group = [@"group." stringByAppendingString:base];
  return [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group].path;
}

// The core in this process, started once with the extension's memory budget, listening on
// <App Group>/concord.sock for the App (token in concord.token beside it).
static BOOL NECoreEnsureStarted(void) {
  static BOOL started = NO;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    ConcordIosOptions options = {
        .worker_threads = 2,
        // Sheds caches at 44 MiB and closes connections at 46; the system kills near 48-50.
        .memory_limit = 48ull << 20,
        .memory_safety_margin = 2ull << 20,
    };
    started = concord_start(&options) == 0;
    NECoreRecordPhase([NSString stringWithFormat:@"concord_start ok=%d", started]);
    if (!started) {
      return;
    }
    NSString *group = NECoreAppGroupPath();
    if (group.length == 0) {
      return;
    }
    uint8_t random[16];
    arc4random_buf(random, sizeof(random));
    NSMutableString *token = [NSMutableString stringWithCapacity:32];
    for (size_t i = 0; i < sizeof(random); i++) {
      [token appendFormat:@"%02x", random[i]];
    }
    NSString *socket = [group stringByAppendingPathComponent:@"concord.sock"];
    NSString *tokenFile = [group stringByAppendingPathComponent:@"concord.token"];
    [NSFileManager.defaultManager removeItemAtPath:socket error:nil];
    int32_t listened = concord_listen(socket.fileSystemRepresentation, token.UTF8String);
    if (listened == 0) {
      [token writeToFile:tokenFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
      [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions : @0600}
                                     ofItemAtPath:tokenFile
                                            error:nil];
    }
    NECoreRecordPhase([NSString stringWithFormat:@"concord_listen result=%d", listened]);
  });
  return started;
}

// Sends one request on the bridge's session, opening it (and saying hello) first.
static void NECoreSendFrame(NSMutableDictionary *frame, NECoreReply reply);

static uint64_t NECoreOpenSession(void) {
  [NECoreLock() lock];
  uint64_t session = NECoreSession;
  if (session == 0) {
    session = concord_open_callback(&NECoreDeliver, NULL, &NECoreSessionReleased);
    NECoreSession = session;
  }
  [NECoreLock() unlock];
  return session;
}

static void NECoreSendOn(uint64_t session, NSMutableDictionary *frame, NECoreReply reply) {
  [NECoreLock() lock];
  NSString *callId = [NSString stringWithFormat:@"ne-%llu", ++NECoreNextId];
  NECorePending()[callId] = [reply copy];
  [NECoreLock() unlock];
  frame[@"jsonrpc"] = @"2.0";
  frame[@"id"] = callId;
  NSData *bytes = [NSJSONSerialization dataWithJSONObject:frame options:0 error:nil];
  if (bytes == nil || concord_send(session, bytes.bytes, bytes.length) == 0) {
    [NECoreLock() lock];
    NECoreReply pending = NECorePending()[callId];
    [NECorePending() removeObjectForKey:callId];
    [NECoreLock() unlock];
    if (pending != nil) {
      pending(nil);
    }
  }
}

static void NECoreSendFrame(NSMutableDictionary *frame, NECoreReply reply) {
  if (!NECoreEnsureStarted()) {
    reply(nil);
    return;
  }
  uint64_t session = NECoreOpenSession();
  if (session == 0) {
    reply(nil);
    return;
  }
  [NECoreLock() lock];
  BOOL greeted = NECoreHelloDone;
  // Calls made while the greeting is in flight wait for it, so the session says hello once.
  static NSMutableArray<dispatch_block_t> *waiting;
  if (waiting == nil) {
    waiting = [NSMutableArray new];
  }
  BOOL greeting = !greeted && waiting.count > 0;
  if (!greeted) {
    NSMutableDictionary *queued = frame;
    NECoreReply queuedReply = [reply copy];
    [waiting addObject:^{
      NECoreSendOn(session, queued, queuedReply);
    }];
  }
  [NECoreLock() unlock];
  if (greeted) {
    NECoreSendOn(session, frame, reply);
    return;
  }
  if (greeting) {
    return;
  }
  NSMutableDictionary *hello = [@{
    @"method" : @"core.hello",
    @"params" : @{
      @"protocol" : @{@"min" : @1, @"max" : @1},
      @"client" : @{@"name" : @"flclash-ne", @"version" : @""},
    },
  } mutableCopy];
  NECoreSendOn(session, hello, ^(NSDictionary *answer) {
    BOOL ok = answer != nil && (answer[@"error"] == nil || answer[@"error"] == NSNull.null);
    [NECoreLock() lock];
    NECoreHelloDone = ok;
    NSArray<dispatch_block_t> *ready = [waiting copy];
    [waiting removeAllObjects];
    [NECoreLock() unlock];
    for (dispatch_block_t send in ready) {
      send();
    }
  });
}

static void NECoreCall(NSString *method, id _Nullable params, NECoreReply reply) {
  NSMutableDictionary *frame = [@{@"method" : method} mutableCopy];
  if (params != nil) {
    frame[@"params"] = params;
  }
  NECoreSendFrame(frame, reply);
}

// The reason a reply failed, or nil when it succeeded.
static NSString *NECoreFailure(NSDictionary *_Nullable reply) {
  if (reply == nil) {
    return @"the concord core did not answer";
  }
  id error = reply[@"error"];
  if (error == nil || error == NSNull.null) {
    return nil;
  }
  if ([error isKindOfClass:NSDictionary.class] && [error[@"message"] isKindOfClass:NSString.class]) {
    return error[@"message"];
  }
  return [error description];
}

// Waits for one call; for the few bridge methods the provider calls synchronously.
static NSDictionary *_Nullable NECoreCallSync(NSString *method, id _Nullable params, NSTimeInterval timeout) {
  __block NSDictionary *result = nil;
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  NECoreCall(method, params, ^(NSDictionary *reply) {
    result = reply;
    dispatch_semaphore_signal(done);
  });
  dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
  return result;
}

static NSData *NECoreUTF8(NSString *text) {
  return [text dataUsingEncoding:NSUTF8StringEncoding];
}

static NSArray<NSString *> *NECoreCSV(id value) {
  if (![value isKindOfClass:NSString.class]) {
    return @[];
  }
  NSMutableArray *items = [NSMutableArray new];
  for (NSString *part in [(NSString *)value componentsSeparatedByString:@","]) {
    NSString *trimmed = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (trimmed.length > 0) {
      [items addObject:trimmed];
    }
  }
  return items;
}

static NSString *NECoreResolver = nil;

@implementation NECoreBridge

+ (void)setSystemResolver:(NSString *)address {
  NECoreResolver = [address copy];
}

+ (void)networkChanged:(BOOL)moved {
  NECoreCall(@"network.update", @{@"interfaceChanged" : @(moved)}, ^(NSDictionary *reply) {
    NSString *why = NECoreFailure(reply);
    if (why != nil) {
      os_log_error(NECoreLogger(), "network.update: %{public}@", why);
    }
  });
}

// A concord JSON-RPC frame ({"jsonrpc","method","params"}) is forwarded as is and answered
// with the core's reply. A Go-style {"method","arguments"} call has no Go core to reach:
// it is answered with an error in the Go response shape, so the App fails visibly.
+ (void)invokeMethod:(NSData *)methodCall result:(NECoreResultHandler)result {
  NECoreResultHandler handler = [result copy];
  NSDictionary *call = [NSJSONSerialization JSONObjectWithData:methodCall options:0 error:nil];
  if (![call isKindOfClass:NSDictionary.class] || ![call[@"method"] isKindOfClass:NSString.class]) {
    handler(nil);
    return;
  }
  if (call[@"jsonrpc"] != nil) {
    NSMutableDictionary *frame = [call mutableCopy];
    id callerId = frame[@"id"];
    NECoreSendFrame(frame, ^(NSDictionary *reply) {
      if (reply == nil) {
        handler(nil);
        return;
      }
      NSMutableDictionary *answer = [reply mutableCopy];
      if (callerId != nil) {
        answer[@"id"] = callerId;
      }
      handler([NSJSONSerialization dataWithJSONObject:answer options:0 error:nil]);
    });
    return;
  }
  NSMutableDictionary *answer = [@{
    @"result" : NSNull.null,
    @"error" : @{
      @"code" : @"unsupported",
      @"message" : [NSString stringWithFormat:@"%@ is not a concord core method", call[@"method"]],
      @"details" : NSNull.null,
    },
  } mutableCopy];
  if (call[@"id"] != nil) {
    answer[@"id"] = call[@"id"];
  }
  handler([NSJSONSerialization dataWithJSONObject:answer options:0 error:nil]);
}

// concord pushes events on watch sessions, which the App opens over concord.sock itself.
+ (void)setEventListener:(NECoreResultHandler _Nullable)listener {
}

// The Go {"home-dir"} init params and {"test-url","selected-map"} setup params as concord's
// core.init, a config.apply replay of what the home saved (else its config.yaml with this
// selection) and engine.start. `result` gets nil or "" on success and the reason otherwise.
+ (void)quickSetupWithInitParams:(NSString *)initParams
                     setupParams:(NSData *)setupParams
                          result:(NECoreResultHandler)result {
  NECoreResultHandler handler = [result copy];
  void (^fail)(NSString *) = ^(NSString *why) {
    os_log_error(NECoreLogger(), "quickSetup: %{public}@", why);
    NECoreRecordPhase([@"concord_quick_setup_failed " stringByAppendingString:why]);
    handler(NECoreUTF8(why));
  };
  NSDictionary *init = [NSJSONSerialization JSONObjectWithData:NECoreUTF8(initParams) options:0 error:nil];
  NSString *home = [init isKindOfClass:NSDictionary.class] ? init[@"home-dir"] : nil;
  if (![home isKindOfClass:NSString.class] || home.length == 0) {
    fail(@"init params have no home-dir");
    return;
  }
  NSDictionary *setup = [NSJSONSerialization JSONObjectWithData:setupParams options:0 error:nil];
  if (![setup isKindOfClass:NSDictionary.class]) {
    setup = @{};
  }
  id selection = [setup[@"selected-map"] isKindOfClass:NSDictionary.class] ? setup[@"selected-map"] : @{};
  id testUrl = [setup[@"test-url"] isKindOfClass:NSString.class] ? setup[@"test-url"] : @"";
  NSDictionary *apply = @{
    @"source" : @{
      @"replay" : @{
        @"platform" : @{},
        @"legacy" : @{@"selection" : selection, @"options" : @{@"testUrl" : testUrl}},
      },
    },
  };
  NECoreCall(@"core.init", @{@"home" : home}, ^(NSDictionary *initReply) {
    NSString *why = NECoreFailure(initReply);
    if (why != nil) {
      fail([@"core.init: " stringByAppendingString:why]);
      return;
    }
    NSString *resolver = NECoreResolver;
    if (resolver.length > 0) {
      NECoreCall(@"network.update", @{@"dnsServers" : @[ resolver ]}, ^(NSDictionary *reply) {
      });
    }
    NECoreCall(@"config.apply", apply, ^(NSDictionary *applyReply) {
      NSString *applyWhy = NECoreFailure(applyReply);
      if (applyWhy != nil) {
        fail([@"config.apply: " stringByAppendingString:applyWhy]);
        return;
      }
      NECoreCall(@"engine.start", @{}, ^(NSDictionary *startReply) {
        NSString *startWhy = NECoreFailure(startReply);
        if (startWhy != nil) {
          fail([@"engine.start: " stringByAppendingString:startWhy]);
          return;
        }
        NECoreRecordPhase(@"concord_quick_setup ok");
        handler(nil);
      });
    });
  });
}

// The descriptor stays the system's: the core adopts (and later closes) a duplicate.
+ (BOOL)startTunWithFileDescriptor:(int)fileDescriptor options:(NSData *)options {
  if (!NECoreEnsureStarted()) {
    return NO;
  }
  NSDictionary *tun = [NSJSONSerialization JSONObjectWithData:options options:0 error:nil];
  if (![tun isKindOfClass:NSDictionary.class]) {
    tun = @{};
  }
  int copy = dup(fileDescriptor);
  if (copy < 0) {
    return NO;
  }
  uint64_t handle = concord_adopt_fd(copy);
  if (handle == 0) {
    return NO;
  }
  NSMutableDictionary *params = [@{
    @"source" : @{@"kind" : @"inherited", @"handle" : @(handle)},
    @"address" : NECoreCSV(tun[@"address"]),
    @"dns" : NECoreCSV(tun[@"dns"]),
  } mutableCopy];
  if ([tun[@"mtu"] isKindOfClass:NSNumber.class] && [tun[@"mtu"] intValue] > 0) {
    params[@"mtu"] = tun[@"mtu"];
  }
  if ([tun[@"congestionController"] isKindOfClass:NSString.class] &&
      [tun[@"congestionController"] length] > 0) {
    params[@"congestionController"] = tun[@"congestionController"];
  }
  NSDictionary *reply = NECoreCallSync(@"tun.start", params, 15);
  NSString *why = NECoreFailure(reply);
  if (why != nil) {
    os_log_error(NECoreLogger(), "tun.start: %{public}@", why);
    NECoreRecordPhase([@"concord_tun_start_failed " stringByAppendingString:why]);
    return NO;
  }
  return YES;
}

+ (void)stopTun {
  NECoreCallSync(@"tun.stop", nil, 5);
  NECoreCallSync(@"engine.stop", nil, 5);
}

+ (void)releaseMemory {
  concord_memory_pressure(2);
  NECoreCall(@"core.releaseMemory", @{}, ^(NSDictionary *reply) {
  });
}

@end
