#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>

// UI callbacks are on the main thread. Copying and indexing run on utility queues.
@interface LibraryTransfer : NSObject
@property(copy) NSArray<NSString*>* (^libraryPaths)(void);
@property(copy) void (^installed)(NSString* path, NSString* name);
- (instancetype)initWithOrganDirectory:(NSString*)directory;
- (void)show;
- (void)beginSharing;
- (void)stop;
@end
