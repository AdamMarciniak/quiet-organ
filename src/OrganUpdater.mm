#import "Localization.h"
#import "OrganUpdater.h"
#import <Sparkle/Sparkle.h>

@interface OrganUpdater () <SPUUpdaterDelegate>
@end

@implementation OrganUpdater {
    SPUStandardUpdaterController* _controller;
    NSString* _feed;
}

- (NSString*)feedURLStringForUpdater:(SPUUpdater*)updater {
    return _feed ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"SUFeedURL"];
}

- (void)checkFromButton:(NSButton*)button {
    if (!_controller) {
        _controller = [[SPUStandardUpdaterController alloc] initWithStartingUpdater:NO updaterDelegate:self userDriverDelegate:nil];
        _controller.updater.automaticallyChecksForUpdates = NO;
        _controller.updater.automaticallyDownloadsUpdates = NO;
        [_controller startUpdater];
    }
    if (_controller.updater.sessionInProgress) { [_controller checkForUpdates:nil]; return; }
    button.enabled = NO;
    button.title = QOL(@"Checking…");
    NSURL* local = [NSURL URLWithString:[NSBundle.mainBundle objectForInfoDictionaryKey:@"QuietOrganLANFeed"]];
    NSMutableURLRequest* probe = [NSMutableURLRequest requestWithURL:local cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:2];
    probe.HTTPMethod = @"HEAD";
    [[NSURLSession.sharedSession dataTaskWithRequest:probe completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        (void)data;
        dispatch_async(dispatch_get_main_queue(), ^{
            button.title = QOL(@"Check for Updates…");
            button.enabled = YES;
            self->_feed = !error && [(NSHTTPURLResponse*)response statusCode] == 200 ? local.absoluteString : nil;
            [self->_controller checkForUpdates:nil];
        });
    }] resume];
}
@end
