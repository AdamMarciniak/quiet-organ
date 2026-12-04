#import <Foundation/Foundation.h>
#include "LibraryWire.hpp"
#include "manifest.hpp"
#include <arpa/inet.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>
#include <thread>
#include <cassert>
#include <fstream>
using namespace librarywire;

static void wave(NSString* path, uint32_t frames) {
    std::ofstream s(path.fileSystemRepresentation, std::ios::binary);
    auto u32 = [&](uint32_t v) { s.write(reinterpret_cast<char*>(&v), 4); };
    auto u16 = [&](uint16_t v) { s.write(reinterpret_cast<char*>(&v), 2); };
    s.write("RIFF", 4);
    u32(36 + 4 * frames);
    s.write("WAVEfmt ", 8);
    u32(16);
    u16(1);
    u16(2);
    u32(48000);
    u32(192000);
    u16(4);
    u16(16);
    s.write("data", 4);
    u32(4 * frames);
    std::vector<int16_t> data(frames * 2, 500);
    s.write((char*)data.data(), frames * 4);
    assert(s.good());
}
int main(int argc, char** argv) {
    @autoreleasepool {
        assert(argc == 2);
        NSString* root = @(argv[1]);
        NSFileManager* fm = NSFileManager.defaultManager;
        NSString *source = [root stringByAppendingPathComponent:@"source"],
                 *dest = [root stringByAppendingPathComponent:@"installed"];
        assert([fm createDirectoryAtPath:source withIntermediateDirectories:YES attributes:nil error:nil]);
        NSString* manifest = [source stringByAppendingPathComponent:@"chosen.json"];
        wave([source stringByAppendingPathComponent:@"a.wav"], 180000);
        wave([source stringByAppendingPathComponent:@"b.wav"], 430000);
        NSDictionary* data = @{
            @"version" : @1,
            @"name" : @"Test organ",
            @"id" : @"wire-test",
            @"samples" : @[ @{@"id" : @"a", @"file" : @"a.wav"}, @{@"id" : @"b", @"file" : @"b.wav"} ],
            @"stops" : @[ @{
                @"id" : @"s",
                @"name" : @"Stop",
                @"division" : @0,
                @"pipes" : @[
                    @{@"note" : @60,
                      @"attack" : @"a",
                      @"release" : @"b"}
                ]
            } ]
        };
        [[NSJSONSerialization dataWithJSONObject:data options:0 error:nil] writeToFile:manifest atomically:YES];
        [@"private" writeToFile:[source stringByAppendingPathComponent:@"profile.qoperf"]
                     atomically:YES
                       encoding:NSUTF8StringEncoding
                          error:nil];
        NSArray* banks = catalog(@[ manifest, manifest ]);
        assert(banks.count == 1);
        NSDictionary* info = banks.firstObject[@"info"];
        NSString* key = info[@"key"];
        NSString* ip = @"127.0.0.1";
        uint16_t port = 0;
        int listener = listenAt(ip, port);
        assert(listener >= 0);
        auto serverOp = std::make_shared<FilesInUse>();
        auto acceptOne = [&] {
            return std::thread([&] {
                @autoreleasepool {
                    int fd = accept(listener, nullptr, nullptr);
                    assert(fd >= 0);
                assert(fcntl(fd, F_SETFL, fcntl(fd,F_GETFL) | O_NONBLOCK)==0);
                    try {
                        serveClient(fd, banks, @"123456", serverOp, ^bool(NSString*, NSString* good) {
                            return good != nil;
                        });
                    } catch (const std::exception&) { /* A cancelled client closes its socket. */
                    }
                }
            });
        };
        auto sender = acceptOne();
        bool denied = false;
        try {
            browse(ip, port, @"wrong", std::make_shared<FilesInUse>());
        } catch (const std::exception&) {
            denied = true;
        }
        sender.join();
        assert(denied);
        sender = acceptOne();
        assert(browse(ip, port, @"123456", std::make_shared<FilesInUse>()).count == 1);
        sender.join();
        sender = acceptOne();
        auto interrupted = std::make_shared<FilesInUse>();
        bool cancelled = false;
        try {
            install(ip, port, @"123456", key, dest, interrupted, ^(uint64_t done, uint64_t total) {
                if (done >= 1024 * 1024 && done < total)
                    interrupted->cancel();
            });
        } catch (const std::exception&) {
            cancelled = true;
        }
        sender.join();
        assert(cancelled);
        for (NSString* entry in [fm contentsOfDirectoryAtPath:dest error:nil])
            assert([entry hasPrefix:@"."]);
        sender = acceptOne();
        __block int64_t resumed = -1;
        auto installed =
            install(ip, port, @"123456", key, dest, std::make_shared<FilesInUse>(), ^(uint64_t n, uint64_t) {
                if (resumed < 0)
                    resumed = n;
            });
        sender.join();
        assert(resumed >= 720000);
        assert(qo::loadManifest([installed[@"path"] fileSystemRepresentation])->stops.size() == 1);
        NSString* bank = [installed[@"path"] stringByDeletingLastPathComponent];
        assert(![fm fileExistsAtPath:[bank stringByAppendingPathComponent:@"profile.qoperf"]]);
        for (NSString* wave in @[ @"a.wav", @"b.wav" ])
            assert([fm contentsEqualAtPath:[source stringByAppendingPathComponent:wave]
                                   andPath:[bank stringByAppendingPathComponent:wave]]);
        sender = acceptOne();
        __block uint64_t existing = 0;
        auto again =
            install(ip, port, @"123456", key, dest, std::make_shared<FilesInUse>(), ^(uint64_t n, uint64_t) {
                existing = n;
            });
        sender.join();
        assert([again isEqual:installed] && existing == [info[@"bytes"] unsignedLongLongValue]);
        close(listener);
        puts("PASS: catalog, pairing, interrupted download, verified resume, playable installation and repeat "
             "install.");
        return 0;
    }
}
