#import "LibraryTransfer.h"
#import "Localization.h"
#include "LibraryWire.hpp"
#include <arpa/inet.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdexcept>
using namespace librarywire;
static NSString* const serviceType = @"_qo-library._tcp.";
static dispatch_queue_t worker() { return dispatch_get_global_queue(QOS_CLASS_UTILITY, 0); }
static NSString* reason(const std::exception& e) {
    return QODiagnostic([NSString stringWithUTF8String:e.what()] ?: @"Invalid transfer information.", QOPolish());
}
static NSString* sizeText(uint64_t bytes) {
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
}

@interface LibraryTransfer () <NSNetServiceBrowserDelegate, NSNetServiceDelegate, NSWindowDelegate>
@end
@implementation LibraryTransfer {
    NSString* _directory;
    NSWindow* _panel;
    NSButton *_shareButton, *_connect, *_download, *_cancel;
    NSTextField *_shareStatus, *_address, *_code, *_status;
    NSPopUpButton *_computers, *_organs;
    NSProgressIndicator* _progress;
    NSNetServiceBrowser* _browser;
    NSMutableArray<NSNetService*>* _found;
    NSNetService* _advert;
    dispatch_source_t _listener;
    Operation _sharing, _receiving;
    NSString *_ownEndpoint, *_listedAddress, *_listedCode;
    id _awake;
}
- (instancetype)initWithOrganDirectory:(NSString*)directory {
    if ((self = [super init])) {
        _directory = [directory copy];
        _found = [NSMutableArray array];
    }
    return self;
}
- (NSTextField*)label:(NSString*)value frame:(NSRect)r {
    NSTextField* l = [NSTextField wrappingLabelWithString:QOL(value)];
    l.frame = r;
    [_panel.contentView addSubview:l];
    return l;
}
- (NSButton*)button:(NSString*)title action:(SEL)action frame:(NSRect)r {
    NSButton* b = [NSButton buttonWithTitle:QOL(title) target:self action:action];
    b.frame = r;
    [_panel.contentView addSubview:b];
    return b;
}
- (void)buildPanel {
    if (_panel)
        return;
    _panel = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 600, 440)
                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                           backing:NSBackingStoreBuffered
                                             defer:NO];
    _panel.delegate = self;
    _panel.title = QOL(@"Wi-Fi organ transfer");
    _panel.releasedWhenClosed = NO;
    NSTextField* heading = [self label:@"Share from this Mac" frame:NSMakeRect(24, 397, 550, 25)];
    heading.font = [NSFont boldSystemFontOfSize:17];
    _shareButton = [self button:@"Start sharing" action:@selector(toggleShare:) frame:NSMakeRect(20, 351, 156, 32)];
    _shareStatus = [self label:@"Sharing is off." frame:NSMakeRect(187, 331, 390, 62)];
    _shareStatus.selectable = YES;
    NSBox* line = [[NSBox alloc] initWithFrame:NSMakeRect(24, 320, 550, 1)];
    line.boxType = NSBoxSeparator;
    [_panel.contentView addSubview:line];
    heading = [self label:@"Download to this Mac" frame:NSMakeRect(24, 277, 550, 26)];
    heading.font = [NSFont boldSystemFontOfSize:17];
    [self label:@"Sharing Mac" frame:NSMakeRect(24, 237, 133, 22)];
    _computers = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(157, 234, 419, 28)];
    _computers.target = self;
    _computers.action = @selector(pickMac:);
    [_panel.contentView addSubview:_computers];
    [self label:@"Address" frame:NSMakeRect(24, 204, 128, 22)];
    _address = [[NSTextField alloc] initWithFrame:NSMakeRect(160, 203, 412, 24)];
    _address.placeholderString = QOL(@"Address shown on the sharing Mac");
    [_panel.contentView addSubview:_address];
    [self label:@"Sharing code" frame:NSMakeRect(24, 170, 130, 22)];
    _code = [[NSTextField alloc] initWithFrame:NSMakeRect(160, 168, 160, 24)];
    _code.placeholderString = QOL(@"Six-digit code");
    [_panel.contentView addSubview:_code];
    _connect = [self button:@"Connect" action:@selector(connect:) frame:NSMakeRect(329, 164, 146, 32)];
    [self label:@"Organ" frame:NSMakeRect(24, 127, 130, 22)];
    _organs = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(157, 123, 419, 28)];
    [_panel.contentView addSubview:_organs];
    _download = [self button:@"Download and install"
                      action:@selector(download:)
                       frame:NSMakeRect(155, 83, 235, 32)];
    _cancel = [self button:@"Cancel" action:@selector(cancel:) frame:NSMakeRect(397, 83, 128, 32)];
    _progress = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(26, 60, 544, 13)];
    _progress.indeterminate = NO;
    _progress.minValue = 0;
    _progress.maxValue = 1;
    [_panel.contentView addSubview:_progress];
    _status = [self label:@"Start sharing on the other Mac, then enter its code here."
                    frame:NSMakeRect(24, 7, 550, 44)];
    [self controls];
    [self rebuildComputers];
    [_panel center];
}
- (void)show {
    [self buildPanel];
    [_panel makeKeyAndOrderFront:nil];
    if (!_browser) {
        _browser = [NSNetServiceBrowser new];
        _browser.delegate = self;
        [_browser searchForServicesOfType:serviceType inDomain:@"local."];
    }
}
- (void)windowWillClose:(NSNotification*)n {
    (void)n;
    [_browser stop];
    _browser = nil;
    for (NSNetService* service in _found) {
        service.delegate = nil;
        [service stop];
    }
    [_found removeAllObjects];
    [self rebuildComputers];
}
- (void)netServiceBrowser:(NSNetServiceBrowser*)b didFindService:(NSNetService*)service moreComing:(BOOL)more {
    (void)b;
    (void)more;
    [_found addObject:service];
    service.delegate = self;
    [service resolveWithTimeout:6];
}
- (void)netServiceBrowser:(NSNetServiceBrowser*)b didRemoveService:(NSNetService*)service moreComing:(BOOL)more {
    (void)b;
    (void)more;
    [_found removeObject:service];
    [self rebuildComputers];
}
- (void)netServiceDidResolveAddress:(NSNetService*)service {
    (void)service;
    [self rebuildComputers];
}
- (void)netService:(NSNetService*)service didNotPublish:(NSDictionary*)error {
    (void)error;
    if (service == _advert)
        _shareStatus.stringValue =
            [_shareStatus.stringValue stringByAppendingFormat:@"\n%@", QOL(@"Use the address to connect.")];
}
- (void)rebuildComputers {
    NSString* selected = _computers.selectedItem.representedObject;
    [_computers removeAllItems];
    [_computers addItemWithTitle:QOL(@"Enter an address manually")];
    for (NSNetService* s in _found) {
        if (s.port <= 0 || s.port > 65535)
            continue;
        NSDictionary* txt = s.TXTRecordData ? [NSNetService dictionaryFromTXTRecordData:s.TXTRecordData] : nil;
        NSString* ip = txt[@"ip"] ? [[NSString alloc] initWithData:txt[@"ip"] encoding:NSUTF8StringEncoding] : nil;
        if (!ip)
            for (NSData* address in s.addresses) {
                if (address.length < sizeof(sockaddr_in))
                    continue;
                const auto* a = (const sockaddr_in*)address.bytes;
                if (a->sin_family != AF_INET)
                    continue;
                char buf[INET_ADDRSTRLEN];
                if (inet_ntop(AF_INET, &a->sin_addr, buf, sizeof(buf))) {
                    ip = @(buf);
                    break;
                }
            }
        if (!ip)
            continue;
        NSString* endpoint = [NSString stringWithFormat:@"%@:%ld", ip, (long)s.port];
        if ([endpoint isEqual:_ownEndpoint])
            continue;
        NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:s.name action:nil keyEquivalent:@""];
        item.representedObject = endpoint;
        [_computers.menu addItem:item];
        if ([selected isEqual:endpoint] || [_address.stringValue isEqual:endpoint] ||
            (!_address.stringValue.length && !_receiving)) {
            [_computers selectItem:item];
            _address.stringValue = endpoint;
        }
    }
}
- (void)pickMac:(id)sender {
    (void)sender;
    _address.stringValue = _computers.selectedItem.representedObject ?: @"";
    [_panel makeFirstResponder:_computers.selectedItem.representedObject ? _code : _address];
}
- (void)controls {
    BOOL busy = (bool)_receiving;
    _connect.enabled = _address.enabled = _code.enabled = _computers.enabled = !busy;
    _organs.enabled = _download.enabled = !busy && _organs.numberOfItems > 0;
    _cancel.enabled = busy;
}
- (void)toggleShare:(id)sender {
    (void)sender;
    if (_sharing)
        [self endSharing];
    else
        [self beginSharing];
}
- (void)endSharing {
    [_advert stop];
    _advert = nil;
    if (_listener) {
        dispatch_source_cancel(_listener);
        _listener = nil;
    }
    if (_sharing) {
        _sharing->cancel();
        _sharing.reset();
    }
    if (_awake) {
        [NSProcessInfo.processInfo endActivity:_awake];
        _awake = nil;
    }
    _ownEndpoint = nil;
    _shareButton.title = QOL(@"Start sharing");
    _shareStatus.stringValue = QOL(@"Sharing is off.");
}
- (void)beginSharing {
    [self buildPanel];
    if (_sharing)
        return;
    NSString* ip = localAddress();
    if (!ip) {
        _shareStatus.stringValue = QOL(@"Connect this Mac to the local network.");
        return;
    }
    Operation op = std::make_shared<FilesInUse>();
    _sharing = op;
    _shareStatus.stringValue = QOL(@"Finding organ libraries…");
    _shareButton.title = QOL(@"Stop sharing");
    NSArray* paths = self.libraryPaths ? self.libraryPaths() : @[];
    dispatch_async(worker(), ^{
        @autoreleasepool {
            NSArray* banks = catalog(paths);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_sharing != op)
                    return;
                if (!banks.count) {
                    [self endSharing];
                    self->_shareStatus.stringValue = QOL(@"Open an organ on this Mac before sharing.");
                    return;
                }
                uint16_t port = 0;
                int fd = listenAt(ip, port);
                if (fd < 0) {
                    [self endSharing];
                    self->_shareStatus.stringValue = QOL(@"Could not start local sharing.");
                    return;
                }
                fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
                NSString* code = [NSString stringWithFormat:@"%06u", arc4random_uniform(1000000)];
                self->_ownEndpoint = [NSString stringWithFormat:@"%@:%u", ip, port];
                self->_shareStatus.stringValue =
                    [NSString stringWithFormat:QOL(@"Code %@   ·   %lu organs\n%@"), code,
                                               (unsigned long)banks.count, self->_ownEndpoint];
                self->_awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityIdleSystemSleepDisabled
                                                                            reason:@"Sharing organ libraries"];
                auto queue = dispatch_queue_create("local.quietorgan.library.listener", DISPATCH_QUEUE_SERIAL);
                self->_listener = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, queue);
                dispatch_semaphore_t slots = dispatch_semaphore_create(4);
                NSMutableDictionary* failures = [NSMutableDictionary dictionary];
                dispatch_source_set_event_handler(self->_listener, ^{
                    int client = accept(fd, nullptr, nullptr);
                    if (client < 0)
                        return;
                    if (dispatch_semaphore_wait(slots, DISPATCH_TIME_NOW)) {
                        close(client);
                        return;
                    }
                    dispatch_async(worker(), ^{
                        @autoreleasepool {
                            try {
                                serveClient(client, banks, code, op, ^bool(NSString* peer, NSString* accepted) {
                                    @synchronized(failures) {
                                        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                                        NSMutableArray* recent = failures[peer];
                                        if (!recent) {
                                            recent = [NSMutableArray array];
                                            failures[peer] = recent;
                                        }
                                        while (recent.count && now - [recent.firstObject doubleValue] > 60)
                                            [recent removeObjectAtIndex:0];
                                        if (recent.count >= 8)
                                            return false;
                                        if (!accepted) {
                                            [recent addObject:@(now)];
                                            return false;
                                        }
                                        return true;
                                    }
                                });
                            } catch (
                                const std::exception&) { /* A closed client does not interrupt other downloads. */
                            }
                            dispatch_semaphore_signal(slots);
                        }
                    });
                });
                dispatch_source_set_cancel_handler(self->_listener, ^{
                    close(fd);
                });
                dispatch_resume(self->_listener);
                self->_advert = [[NSNetService alloc] initWithDomain:@"local."
                                                                type:serviceType
                                                                name:NSProcessInfo.processInfo.hostName
                                                                port:port];
                self->_advert.delegate = self;
                [self->_advert setTXTRecordData:[NSNetService dataFromTXTRecordDictionary:@{
                                   @"ip" : [ip dataUsingEncoding:NSUTF8StringEncoding]
                               }]];
                [self->_advert publish];
                [self rebuildComputers];
            });
        }
    });
}
- (void)connect:(id)sender {
    (void)sender;
    [self request:NO];
}
- (void)download:(id)sender {
    (void)sender;
    [self request:YES];
}
- (void)request:(BOOL)download {
    if (_receiving)
        return;
    NSString* address =
        [_address.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString* code =
        [_code.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSArray* parts = [address componentsSeparatedByString:@":"];
    NSCharacterSet* nonDigit = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet;
    if (parts.count != 2 || ![parts[1] length] ||
        [parts[1] rangeOfCharacterFromSet:nonDigit].location != NSNotFound || [parts[1] integerValue] < 1 ||
        [parts[1] integerValue] > 65535) {
        _status.stringValue = QOL(@"Enter the Wi-Fi address shown on the sharing Mac.");
        return;
    }
    if (code.length != 6 || [code rangeOfCharacterFromSet:nonDigit].location != NSNotFound) {
        _status.stringValue = QOL(@"Enter the six-digit sharing code.");
        return;
    }
    if (download && (![_listedCode isEqual:code] || ![_listedAddress isEqual:address])) {
        _status.stringValue = QOL(@"Connect again to list this Mac’s organs.");
        return;
    }
    NSString* ip = parts[0];
    uint16_t port = (uint16_t)[parts[1] integerValue];
    NSString* key = _organs.selectedItem.representedObject;
    if (download && !key)
        return;
    if (!download)
        [_organs removeAllItems];
    _receiving = std::make_shared<FilesInUse>();
    Operation op = _receiving;
    _progress.doubleValue = 0;
    _status.stringValue = download ? QOL(@"Installing organ…") : QOL(@"Connecting…");
    [self controls];
    dispatch_async(worker(), ^{
        @autoreleasepool {
            NSString* error = nil;
            NSArray* rows = nil;
            NSDictionary* added = nil;
            try {
                if (download) {
                    __block NSTimeInterval last = 0;
                    added = install(ip, port, code, key, self->_directory, op, ^(uint64_t done, uint64_t total) {
                        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                        if (done != total && now - last < 0.15)
                            return;
                        last = now;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (self->_receiving != op)
                                return;
                            self->_progress.doubleValue = (double)done / total;
                            self->_status.stringValue =
                                [NSString stringWithFormat:QOL(@"Installing organ… %@ of %@"), sizeText(done),
                                                           sizeText(total)];
                        });
                    });
                } else
                    rows = browse(ip, port, code, op);
            } catch (const std::exception& e) {
                error = op->cancelled ? QOL(@"Transfer cancelled. Choose Download to resume.") : reason(e);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_receiving != op)
                    return;
                self->_receiving.reset();
                if (error)
                    self->_status.stringValue = error;
                else if (added) {
                    if (self.installed)
                        self.installed(added[@"path"], added[@"name"]);
                    self->_status.stringValue =
                        [NSString stringWithFormat:QOL(@"%@ is ready in the organ picker."), added[@"name"]];
                } else {
                    self->_listedAddress = address;
                    self->_listedCode = code;
                    for (NSDictionary* row in rows) {
                        NSMenuItem* item = [[NSMenuItem alloc]
                            initWithTitle:[NSString
                                              stringWithFormat:@"%@  ·  %@", row[@"name"],
                                                               sizeText([row[@"bytes"] unsignedLongLongValue])]
                                   action:nil
                            keyEquivalent:@""];
                        item.representedObject = row[@"key"];
                        [self->_organs.menu addItem:item];
                    }
                    if (rows.count)
                        [self->_organs selectItemAtIndex:0];
                    self->_status.stringValue =
                        QOL(rows.count ? @"Choose an organ to download." : @"No organs are shared.");
                }
                [self controls];
            });
        }
    });
}
- (void)cancel:(id)sender {
    (void)sender;
    if (_receiving) {
        _receiving->cancel();
        _status.stringValue = QOL(@"Cancelling…");
        _cancel.enabled = NO;
    }
}
- (void)stop {
    [_browser stop];
    _browser = nil;
    [self endSharing];
    if (_receiving)
        _receiving->cancel();
}
@end
