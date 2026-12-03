#import "Localization.h"
#import "PerformanceLog.h"
#import <Security/Security.h>

@interface PerformanceLog ()
@property(atomic, copy, readwrite) NSString* status;
@end

@implementation PerformanceLog {
    dispatch_queue_t worker;
    NSURLSession* transport;
    NSURL* endpoint;
    id receiverCA;
    NSString* token;
    NSString* folder;
    NSString* sessionID;
    NSMutableArray* rows;
    BOOL inFlight, stopped;
    NSTimeInterval retryAfter;
}
@synthesize status = _status;
+ (BOOL)validProfile:(NSDictionary*)profile {
    NSString* host = profile[@"host"], *key = profile[@"token"];
    NSData* cert = profile[@"certificate"];
    if (![host isKindOfClass:NSString.class] || ![key isKindOfClass:NSString.class] ||
        ![cert isKindOfClass:NSData.class] || cert.length > 16384 || !cert.length) return NO;
    NSPredicate* local = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"(?i)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.local"];
    NSPredicate* hex = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"[0-9a-f]{64}"];
    return [local evaluateWithObject:host] && [hex evaluateWithObject:key];
}
- (instancetype)initWithProfile:(NSDictionary*)profile directory:(NSString*)directory {
    if (![PerformanceLog validProfile:profile]) return nil;
    if ((self = [super init])) {
        endpoint = [NSURL URLWithString:[NSString stringWithFormat:@"https://%@:48180/v1/performance",profile[@"host"]]];
        token = [profile[@"token"] copy];
        receiverCA = CFBridgingRelease(SecCertificateCreateWithData(nullptr,(__bridge CFDataRef)profile[@"certificate"]));
        if (!receiverCA) return nil;
        sessionID = NSUUID.UUID.UUIDString;
        // Keep each pairing's backlog separate when a user changes receivers.
        folder = [[directory stringByAppendingPathComponent:@"Performance queue"] stringByAppendingPathComponent:[token substringToIndex:16]];
        rows = [NSMutableArray array];
        worker = dispatch_queue_create("local.quietorgan.performance",DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration* config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.connectionProxyDictionary = @{};
        config.timeoutIntervalForRequest = 5;
        config.timeoutIntervalForResource = 10;
        config.URLCredentialStorage = nil;
        transport = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];
        self.status = QOL(@"Recording · waiting for the first batch");
    }
    return self;
}
- (void)setStatus:(NSString*)value { @synchronized (self) { _status = [value copy]; } }
- (NSString*)status { @synchronized (self) { return _status; } }
- (void)URLSession:(NSURLSession*)session didReceiveChallenge:(NSURLAuthenticationChallenge*)challenge
    completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential*))reply {
    NSURLProtectionSpace* space = challenge.protectionSpace;
    SecTrustRef trust = space.serverTrust;
    if (trust && [space.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust] &&
        [space.host caseInsensitiveCompare:endpoint.host] == NSOrderedSame) {
        SecTrustSetNetworkFetchAllowed(trust,false);
        if (SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)@[receiverCA]) == errSecSuccess &&
            SecTrustSetAnchorCertificatesOnly(trust,true) == errSecSuccess && SecTrustEvaluateWithError(trust,nil)) {
            reply(NSURLSessionAuthChallengeUseCredential,[NSURLCredential credentialForTrust:trust]);
            return;
        }
    }
    reply(NSURLSessionAuthChallengeCancelAuthenticationChallenge,nil);
}
- (void)URLSession:(NSURLSession*)session task:(NSURLSessionTask*)task
    willPerformHTTPRedirection:(NSHTTPURLResponse*)response newRequest:(NSURLRequest*)request
    completionHandler:(void (^)(NSURLRequest*))reply { reply(nil); }

- (NSArray<NSString*>*)files {
    NSArray* names = [NSFileManager.defaultManager contentsOfDirectoryAtPath:folder error:nil];
    return [[names filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH '.json'"]]
            sortedArrayUsingSelector:@selector(compare:)];
}
- (void)flush {
    if (!rows.count) return;
    NSString* batch = NSUUID.UUID.UUIDString;
    NSDictionary* data = @{@"session":sessionID,@"id":batch,@"rows":rows};
    NSString* name = [NSString stringWithFormat:@"%013lld-%@.json",(long long)(NSDate.date.timeIntervalSince1970*1000),batch];
    NSError* error = nil;
    NSFileManager* fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions:@0700} error:&error];
    NSData* json = [NSJSONSerialization dataWithJSONObject:data options:0 error:&error];
    if (!json || ![json writeToFile:[folder stringByAppendingPathComponent:name] options:NSDataWritingAtomic error:&error]) {
        self.status = QOL(@"Local log could not be saved · check free disk space");
        return;
    }
    [rows removeAllObjects];
    // At one reading per second, retain roughly the last day of continuous offline playing.
    NSArray* files = [self files];
    for (NSUInteger i = 2880; i < files.count; ++i)
        [fm removeItemAtPath:[folder stringByAppendingPathComponent:files[i-2880]] error:nil];
}
- (void)sendPending {
    if (inFlight || stopped || NSProcessInfo.processInfo.systemUptime < retryAfter) return;
    NSArray* names = [self files];
    NSMutableArray* batches = [NSMutableArray array], *paths = [NSMutableArray array];
    for (NSString* name in names) {
        NSString* path = [folder stringByAppendingPathComponent:name];
        NSData* bytes = [NSData dataWithContentsOfFile:path];
        id batch = bytes ? [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil] : nil;
        if (![batch isKindOfClass:NSDictionary.class]) continue;
        [batches addObject:batch]; [paths addObject:path];
        if (batches.count == 8) break;
    }
    if (!batches.count) return;
    NSMutableURLRequest* request = [NSMutableURLRequest requestWithURL:endpoint];
    request.HTTPMethod = @"POST";
    [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:batches options:0 error:nil];
    inFlight = YES;
    [[transport dataTaskWithRequest:request completionHandler:^(NSData*, NSURLResponse* response, NSError* error) {
        dispatch_async(self->worker, ^{
            self->inFlight = NO;
            if (self->stopped) return;
            NSInteger code = [(NSHTTPURLResponse*)response statusCode];
            if (error || code != 204) {
                self->retryAfter = NSProcessInfo.processInfo.systemUptime + 30;
                if (code == 403) self.status = QOL(@"Pairing rejected · choose the current pairing file");
                else if (error) self.status = [QOL(@"Saved locally · ") stringByAppendingString:error.localizedDescription];
                else self.status = [NSString stringWithFormat:QOL(@"Saved locally · receiver returned %ld"),(long)code];
                return;
            }
            for (NSString* path in paths) [NSFileManager.defaultManager removeItemAtPath:path error:nil];
            self.status = [QOL(@"Last sent at ") stringByAppendingString:[NSDateFormatter localizedStringFromDate:NSDate.date dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterShortStyle]];
            [self sendPending];
        });
    }] resume];
}
- (void)record:(NSDictionary*)sample {
    dispatch_async(worker, ^{
        if (self->stopped) return;
        if (self->rows.count == 30) [self->rows removeObjectAtIndex:0]; // disk full
        [self->rows addObject:sample];
        if (self->rows.count == 30) [self flush];
        if (self->rows.count <= 1) [self sendPending];
    });
}
- (void)stop {
    dispatch_sync(worker, ^{
        self->stopped = YES;
        [self flush];
        [self->transport invalidateAndCancel];
    });
}
@end
