#import <Foundation/Foundation.h>

@interface PerformanceLog : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate>
@property(atomic, copy, readonly) NSString* status;
+ (BOOL)validProfile:(NSDictionary*)profile;
- (instancetype)initWithProfile:(NSDictionary*)profile directory:(NSString*)directory;
- (void)record:(NSDictionary*)sample;
- (void)stop;
@end
