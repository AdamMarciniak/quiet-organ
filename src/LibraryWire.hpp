#pragma once
#import <Foundation/Foundation.h>
#include <atomic>
#include <memory>
#include <mutex>
#include <set>

// Native, bounded streaming between two Quiet Organ instances on a trusted IPv4 LAN.
namespace librarywire {
class FilesInUse {
    std::mutex mutex;
    bool stopped = false;
    std::set<int> descriptors;

  public:
    std::atomic<bool> cancelled{false};
    bool add(int fd);
    void remove(int fd);
    void cancel();
};
using Operation = std::shared_ptr<FilesInUse>;
NSString* localAddress();
NSArray<NSDictionary*>* catalog(NSArray<NSString*>* paths);
NSArray* listings(NSArray<NSDictionary*>* catalog);
int listenAt(NSString* ip, uint16_t& port);
void serveClient(int fd, NSArray<NSDictionary*>* catalog, NSString* code, Operation op,
                 bool (^authenticate)(NSString*, NSString*));
NSArray* browse(NSString* ip, uint16_t port, NSString* code, Operation op);
NSDictionary* install(NSString* ip, uint16_t port, NSString* code, NSString* key, NSString* directory, Operation op,
                      void (^progress)(uint64_t, uint64_t));
} // namespace librarywire
