#import <Foundation/Foundation.h>

// All callbacks and public methods run on the main queue.
@interface TabletServer : NSObject
@property(copy) NSDictionary* (^snapshot)(void);
@property(copy) BOOL (^busy)(void);
@property(copy) void (^command)(NSDictionary*);
@property(copy) void (^failure)(NSString*);
@property(copy) void (^statusChanged)(void);
@property(readonly) NSString* statusText;
@property(readonly) BOOL connected;
@property(readonly) NSString* transport;
@property(readonly) BOOL running;
- (NSString*)statusTextInPolish:(BOOL)polish;
- (void)start;
- (void)stop;
- (void)publish;
@end
