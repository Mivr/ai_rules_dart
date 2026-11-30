#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The Objective-C half of the plugin, called from its Swift half.
@interface RdfObjcGreeting : NSObject
+ (NSString *)line;
@end

NS_ASSUME_NONNULL_END
