#import "CustomPluginRegistrant.h"

@implementation CustomPluginRegistrant
+ (void)registerWithRegistry:(NSObject<FlutterPluginRegistry> *)registry {
  // The app has no plugins; a real registrant registers each one here.
  NSLog(@"CustomPluginRegistrant registered");
}
@end
