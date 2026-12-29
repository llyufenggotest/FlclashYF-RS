#import "IOSCoreBridge.h"

#import <os/log.h>
#import <stdint.h>

// The C ABI of libconcord_ios.a (concord/bins/ios/src/abi.rs). Dart reaches the in-app core
// itself over concord_open/concord_send through DynamicLibrary.process(); this bridge only
// starts it and answers the few App-process calls the Swift side still makes.
typedef struct {
  uint32_t worker_threads;
  uint64_t memory_limit;
  uint64_t memory_safety_margin;
} ConcordIosOptions;

extern int32_t concord_start(const ConcordIosOptions *options);
extern void concord_memory_pressure(int32_t level);

@implementation IOSCoreBridge

+ (BOOL)startCore {
  static BOOL started = NO;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    // Zero fields keep the core's iOS profile; the App is not under the extension's budget.
    ConcordIosOptions options = {.worker_threads = 2, .memory_limit = 0, .memory_safety_margin = 0};
    started = concord_start(&options) == 0;
    os_log(OS_LOG_DEFAULT, "concord_start (app) ok=%d", started);
  });
  return started;
}

+ (void)memoryPressure:(int32_t)level {
  concord_memory_pressure(level);
}

// The Go method-call ABI is gone. The App's core never runs listeners (the VPN extension
// does), so suspending/resuming its DNS listener and shutdown succeed as no-ops, and
// releaseConfig asks the core to shed memory; anything else is answered with an error in
// the Go response shape.
+ (void)invokeMethod:(NSString *)methodCall result:(IOSCoreResultHandler)result {
  NSData *data = [methodCall dataUsingEncoding:NSUTF8StringEncoding];
  NSDictionary *call = data == nil ? nil : [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  NSString *method = [call isKindOfClass:NSDictionary.class] ? call[@"method"] : nil;
  NSMutableDictionary *answer = [NSMutableDictionary new];
  if ([call isKindOfClass:NSDictionary.class] && call[@"id"] != nil) {
    answer[@"id"] = call[@"id"];
  }
  NSSet *noOps = [NSSet setWithArray:@[ @"suspendDnsListener", @"resumeDnsListener", @"shutdown" ]];
  if ([method isKindOfClass:NSString.class] && [noOps containsObject:method]) {
    answer[@"result"] = @YES;
  } else if ([method isEqual:@"releaseConfig"]) {
    concord_memory_pressure(2);
    answer[@"result"] = @"";
  } else {
    answer[@"result"] = NSNull.null;
    answer[@"error"] = @{
      @"code" : @"unsupported",
      @"message" : [NSString stringWithFormat:@"%@ is not handled by the concord App core bridge",
                                              method ?: @"(no method)"],
      @"details" : NSNull.null,
    };
  }
  NSData *bytes = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
  result(bytes == nil ? nil : [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding]);
}

// concord events reach Dart on its own sessions.
+ (void)setEventListener:(IOSCoreResultHandler _Nullable)listener {
}

@end
