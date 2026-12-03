#import "Localization.h"
#import "TabletServer.h"
#import <Network/Network.h>
#import <netinet/in.h>

static NSString* networkIssue(NSString* context, nw_error_t error) {
    if (!error) return context;
    NSError* detail = CFBridgingRelease(nw_error_copy_cf_error(error));
    return [NSString stringWithFormat:@"%@ — %@", context, detail.localizedDescription];
}

// Reverse forwarding reaches the listener from the Mac's loopback interface.
static BOOL isLoopbackPeer(nw_connection_t connection) {
    nw_endpoint_t endpoint=nw_connection_copy_endpoint(connection);
    if(nw_endpoint_get_type(endpoint)!=nw_endpoint_type_address) return NO;
    const sockaddr* addr=nw_endpoint_get_address(endpoint);
    if(addr->sa_family==AF_INET)
        return IN_LOOPBACK(ntohl(((const sockaddr_in*)addr)->sin_addr.s_addr));
    if(addr->sa_family==AF_INET6) {
        const in6_addr* ip=&((const sockaddr_in6*)addr)->sin6_addr;
        return IN6_IS_ADDR_LOOPBACK(ip) || (IN6_IS_ADDR_V4MAPPED(ip) && ip->s6_addr[12]==127);
    }
    return NO;
}

@implementation TabletServer {
    nw_listener_t listener;
    nw_connection_t peer, usbProbe, usbCandidate;
    dispatch_source_t usbTimer;
    NSTask* adbStartup;
    NSDate* lastAdbStart;
    NSString* usbIssue;
    BOOL paired, sending, dirty, applyingCommand;
    NSInteger acknowledged, retryRequest;
    dispatch_source_t heartbeatTimer;
    NSTimeInterval lastMessage;
    NSString* status;
    NSString* lastIssue;
}
- (BOOL)connected { return paired; }
- (NSString*)statusText { return [self statusTextInPolish:QOPolish()]; }
- (NSString*)statusTextInPolish:(BOOL)polish {
    NSString* text=QOText(status ?: @"Tablet Remote is off.",polish);
    if (paired && self.transport)
        text=[NSString stringWithFormat:QOText(@"Tablet connected via %@.",polish),self.transport];
    if (!paired && usbIssue.length)
        text=[text stringByAppendingFormat:@"\nUSB: %@",QODiagnostic(usbIssue,polish)];
    return lastIssue.length ? [text stringByAppendingFormat:QOText(@"\nLast connection error: %@",polish),QODiagnostic(lastIssue,polish)] : text;
}
- (void)report:(NSString*)text {
    status=text;
    if (self.statusChanged) self.statusChanged();
}
- (void)lost:(NSString*)issue {
    if (issue) lastIssue=issue;
    [self disconnect];
    [self report:@"Tablet disconnected. Waiting for reconnection."];
}
- (BOOL)running { return listener != nil; }
- (void)disconnect {
    if (heartbeatTimer) { dispatch_source_cancel(heartbeatTimer); heartbeatTimer=nil; }
    if (peer) nw_connection_cancel(peer);
    acknowledged = retryRequest = 0;
    _transport=nil;
    peer = nil; paired = sending = dirty = NO;
}
- (void)stop {
    if(usbTimer){dispatch_source_cancel(usbTimer);usbTimer=nil;}
    if(usbProbe){nw_connection_cancel(usbProbe);usbProbe=nil;}
    if(usbCandidate){nw_connection_cancel(usbCandidate);usbCandidate=nil;}
    usbIssue=nil;
    [self disconnect]; if (listener) nw_listener_cancel(listener); listener = nil; lastIssue=nil; [self report:@"Tablet Remote is off."];
}
- (void)start {
    if (listener) return;
    lastIssue=nil; [self report:@"Starting Tablet Remote…"];
    auto params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, ^(nw_protocol_options_t tcp){
        nw_tcp_options_set_no_delay(tcp,true);
        // Release the single tablet slot if Wi-Fi disappears without a TCP close.
        nw_tcp_options_set_enable_keepalive(tcp,true);
        nw_tcp_options_set_keepalive_idle_time(tcp,5);
        nw_tcp_options_set_keepalive_interval(tcp,2);
        nw_tcp_options_set_keepalive_count(tcp,3);
    });
    listener = nw_listener_create_with_port("48173",params);
    if (!listener) { lastIssue=@"Could not open tablet port 48173."; [self report:@"Tablet Remote is unavailable."]; self.failure(lastIssue); return; }
    nw_listener_set_advertise_descriptor(listener,
        nw_advertise_descriptor_create_bonjour_service("Quiet Organ Console","_quietorgan._tcp",nullptr));
    nw_listener_t current = listener;
    nw_listener_set_queue(current,dispatch_get_main_queue());
    nw_listener_set_state_changed_handler(current, ^(nw_listener_state_t state,nw_error_t error){
        if (self->listener!=current) return;
        if (state==nw_listener_state_failed) {
            [self stop]; self->lastIssue=networkIssue(@"Could not listen on port 48173",error);
            [self report:@"Tablet Remote is unavailable."]; self.failure(self->lastIssue);
        } else if (state==nw_listener_state_ready && !self->peer) {
            [self report:@"Tablet Remote is ready. Waiting for the tablet."];
        } else if (state==nw_listener_state_waiting && !self->peer) {
            if (error) self->lastIssue=networkIssue(@"Network unavailable",error);
            [self report:@"Waiting for the local network."];
        }
    });
    nw_listener_set_new_connection_handler(current, ^(nw_connection_t connection){
        BOOL candidate=self->peer && isLoopbackPeer(connection);
        if(current!=self->listener || (self->peer && (!candidate || self->usbCandidate || [self.transport isEqual:@"USB"]))) {
            nw_connection_cancel(connection); return;
        }
        [self attach:connection adb:NO candidate:candidate];
    });
    nw_listener_start(current);
    usbTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    dispatch_source_set_timer(usbTimer,DISPATCH_TIME_NOW,2*NSEC_PER_SEC,NSEC_PER_SEC/5);
    dispatch_source_set_event_handler(usbTimer,^{[self tryUsb];});
    dispatch_resume(usbTimer);
}
- (void)drop:(nw_connection_t)connection issue:(NSString*)issue {
    if(connection==usbCandidate) {
        usbCandidate=nil;
        nw_connection_cancel(connection);
    } else if(connection==peer) {
        [self lost:issue];
    }
}
- (void)attach:(nw_connection_t)connection adb:(BOOL)adb candidate:(BOOL)candidate {
    if(candidate) {
        usbCandidate=connection;
    } else {
        peer=connection;
        [self report:@"Tablet found. Connecting…"];
    }
    NSMutableData* input=[NSMutableData data];
    if(adb) {
        [self receive:connection input:input adb:YES];
    } else {
        nw_connection_set_queue(connection,dispatch_get_main_queue());
        nw_connection_set_state_changed_handler(connection, ^(nw_connection_state_t state,nw_error_t error){
            if(connection!=self->peer && connection!=self->usbCandidate) return;
            if(state==nw_connection_state_ready) [self receive:connection input:input adb:NO];
            if(state==nw_connection_state_failed || state==nw_connection_state_cancelled)
                [self drop:connection issue:error ? networkIssue(@"Connection lost",error) : nil];
        });
        nw_connection_start(connection);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if(connection==self->usbCandidate || (connection==self->peer && !self->paired))
            [self drop:connection issue:@"The tablet did not finish connecting in time."];
    });
}

// ADB's local smart socket switches to a bidirectional byte stream after both OKAY replies.
- (void)usbRequest:(NSString*)service connection:(nw_connection_t)c completion:(void (^)(void))ready {
    NSString* frame=[NSString stringWithFormat:@"%04x%@",(unsigned)[service lengthOfBytesUsingEncoding:NSUTF8StringEncoding],service];
    NSData* bytes=[frame dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_data_t data=dispatch_data_create(bytes.bytes,bytes.length,dispatch_get_main_queue(),^{(void)bytes.length;});
    nw_connection_send(c,data,NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT,true,^(nw_error_t error){
        if(self->usbProbe!=c)return;
        if(error){[self endUsbProbe:c];return;}
        nw_connection_receive(c,4,4,^(dispatch_data_t reply,nw_content_context_t,bool,nw_error_t err){
            if(self->usbProbe!=c)return;
            const void* ptr=nullptr;size_t size=0;
            __attribute__((objc_precise_lifetime)) dispatch_data_t mapped=reply?dispatch_data_create_map(reply,&ptr,&size):nil;
            if(err || size!=4 || memcmp(ptr,"OKAY",4)){
                self->usbIssue=[service hasPrefix:@"host:"] ? @"Connect one tablet by USB and allow USB debugging." : @"Open Quiet Organ Remote on the USB tablet.";
                [self endUsbProbe:c];return;
            }
            (void)mapped;ready();
        });
    });
}
- (void)endUsbProbe:(nw_connection_t)c {
    if(usbProbe==c)usbProbe=nil;
    nw_connection_cancel(c);
}
- (void)startAdbIfNeeded {
    if(adbStartup.running || (lastAdbStart && -lastAdbStart.timeIntervalSinceNow<10))return;
    lastAdbStart=[NSDate date];
    NSURL* helper=[NSBundle.mainBundle URLForAuxiliaryExecutable:@"adb"];
    if(!helper){usbIssue=@"The USB helper is missing from the app.";return;}
    adbStartup=[NSTask new];adbStartup.executableURL=helper;adbStartup.arguments=@[@"start-server"];
    adbStartup.standardOutput=NSFileHandle.fileHandleWithNullDevice;
    adbStartup.standardError=NSFileHandle.fileHandleWithNullDevice;
    NSError* error=nil;
    if(![adbStartup launchAndReturnError:&error])usbIssue=error.localizedDescription;
}
- (void)tryUsb {
    if(!listener || [self.transport isEqual:@"USB"] || usbCandidate || usbProbe)return;
    nw_endpoint_t endpoint=nw_endpoint_create_host("127.0.0.1","5037");
    auto params=nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, ^(nw_protocol_options_t tcp){
        nw_tcp_options_set_no_delay(tcp,true);
    });
    nw_connection_t c=nw_connection_create(endpoint,params);
    usbProbe=c;nw_connection_set_queue(c,dispatch_get_main_queue());
    nw_connection_set_state_changed_handler(c,^(nw_connection_state_t state,nw_error_t){
        if(self->peer==c || self->usbCandidate==c){
            if(state==nw_connection_state_failed || state==nw_connection_state_cancelled)[self drop:c issue:@"USB connection closed."];
            return;
        }
        if(self->usbProbe!=c)return;
        if(state==nw_connection_state_waiting || state==nw_connection_state_failed){
            [self endUsbProbe:c];[self startAdbIfNeeded];return;
        }
        if(state!=nw_connection_state_ready)return;
        [self usbRequest:@"host:transport-usb" connection:c completion:^{
            [self usbRequest:@"tcp:48174" connection:c completion:^{
                if(self->usbCandidate || [self.transport isEqual:@"USB"]){[self endUsbProbe:c];return;}
                self->usbProbe=nil;self->usbIssue=nil;
                [self attach:c adb:YES candidate:YES];
            }];
        }];
    });
    nw_connection_start(c);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,4*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if(self->usbProbe==c)[self endUsbProbe:c];
    });
}
- (void)watchHeartbeats:(nw_connection_t)connection {
    heartbeatTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
    dispatch_source_set_timer(heartbeatTimer,dispatch_time(DISPATCH_TIME_NOW,12*NSEC_PER_SEC),2*NSEC_PER_SEC,NSEC_PER_SEC/4);
    dispatch_source_set_event_handler(heartbeatTimer,^{
        if (self->peer==connection && NSProcessInfo.processInfo.systemUptime-self->lastMessage>12)
            [self lost:@"The tablet stopped responding."];
    });
    dispatch_resume(heartbeatTimer);
}
- (void)receive:(nw_connection_t)connection input:(NSMutableData*)input adb:(BOOL)adb {
    nw_connection_receive(connection,1,4096,^(dispatch_data_t content,nw_content_context_t,bool done,nw_error_t error){
        if(connection!=self->peer && connection!=self->usbCandidate) return;
        if (content) {
            const void* bytes; size_t size;
            __attribute__((objc_precise_lifetime)) dispatch_data_t mapped = dispatch_data_create_map(content,&bytes,&size);
            [input appendBytes:bytes length:size]; (void)mapped;
            BOOL receivedMessage=NO;
            while (input.length) {
                const char* start = (const char*)input.bytes;
                const char* end = (const char*)memchr(start,'\n',input.length);
                size_t length=end ? size_t(end-start) : input.length;
                if (length>2048) { [self drop:connection issue:@"The tablet sent an oversized message."]; return; }
                if (!end) break;
                NSData* line=[NSData dataWithBytes:start length:length];
                [input replaceBytesInRange:NSMakeRange(0,length+1) withBytes:nullptr length:0];
                id msg=[NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
                if (![msg isKindOfClass:NSDictionary.class]) { [self drop:connection issue:@"The tablet sent an unreadable message."]; return; }
                if (connection==self->usbCandidate || !self->paired) {
                    if (!([@"quiet-organ-console-v1" isEqual:msg[@"pair"]] ||
                          ([NSUserDefaults.standardUserDefaults stringForKey:@"TabletPairingCode"] &&
                           [[NSUserDefaults.standardUserDefaults stringForKey:@"TabletPairingCode"] isEqual:msg[@"pair"]]))) { [self drop:connection issue:@"The tablet’s connection identifier was rejected."]; return; }
                    BOOL wired=adb || (isLoopbackPeer(connection) && [@"USB" isEqual:msg[@"transport"]]);
                    if(connection==self->usbCandidate) {
                        // A failed or idle probe never displaces a working Wi-Fi session.
                        if(!wired || [self.transport isEqual:@"USB"]) { [self drop:connection issue:nil]; return; }
                        [self disconnect];
                        self->usbCandidate=nil;
                        self->peer=connection;
                    }
                    if ([msg[@"heartbeat"] isEqual:@YES]) [self watchHeartbeats:connection];
                    self->_transport=wired ? @"USB" : ([@"Wi-Fi" isEqual:msg[@"transport"]] ? @"Wi-Fi" : nil);
                    self->paired=YES; self->lastIssue=nil;
                    [self report:self.transport ? [NSString stringWithFormat:@"Tablet connected via %@.",self.transport] : @"Tablet connected to Quiet Organ."];
                } else if ([msg[@"request"] isKindOfClass:NSNumber.class]) {
                    // A local Mac action can start loading between the tablet's snapshot and command.
                    NSInteger request = [msg[@"request"] integerValue];
                    if (request > self->acknowledged) {
                        if (self.busy && self.busy()) {
                            self->retryRequest = request;
                        } else {
                            self->retryRequest = 0;
                            [self applyCommand:msg];
                            self->acknowledged = request;
                        }
                    }
                } else [self applyCommand:msg];
                self->lastMessage=NSProcessInfo.processInfo.systemUptime;
                receivedMessage=YES;
            }
            if(receivedMessage)[self publish];
        }
        if (done || error) [self drop:connection issue:error ? networkIssue(@"Could not receive tablet data",error) : nil]; else [self receive:connection input:input adb:adb];
    });
}
- (void)applyCommand:(NSDictionary*)message {
    // The receive loop publishes once with the latest acknowledgment after applying this batch.
    applyingCommand=YES;
    self.command(message);
    applyingCommand=NO;
}
- (void)publish {
    if (!paired || applyingCommand) return;
    if (sending) { dirty=YES; return; }
    NSMutableDictionary* snapshot=[self.snapshot() mutableCopy];
    snapshot[@"ack"]=@(acknowledged); snapshot[@"retry"]=@(retryRequest);
    NSMutableData* data=[[NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil] mutableCopy];
    [data appendBytes:"\n" length:1]; sending=YES;
    nw_connection_t connection=peer;
    auto bytes=dispatch_data_create(data.bytes,data.length,dispatch_get_main_queue(),^{ (void)data.length; });
    nw_connection_send(connection,bytes,NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT,true,^(nw_error_t error){
        if (self->peer!=connection) return;
        self->sending=NO;
        if (error) { [self lost:networkIssue(@"Could not send tablet data",error)]; return; }
        if (self->dirty) { self->dirty=NO; [self publish]; }
    });
}
@end
