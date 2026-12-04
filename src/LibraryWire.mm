#include "LibraryWire.hpp"
#include "manifest.hpp"
#include <CommonCrypto/CommonDigest.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
#include <algorithm>
#include <array>
#include <stdexcept>
#include <vector>

namespace librarywire {
static constexpr uint64_t maxBytes = 128ull << 30;
static constexpr size_t maxFiles = 66000, maxControl = 24 << 20;
static void require(bool ok, const char* message) {
    if (!ok)
        throw std::runtime_error(message);
}
static bool string(id s) { return [s isKindOfClass:NSString.class] && [s length]; }
static bool validKey(id s) {
    return string(s) && [s length] == 64 &&
           [s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"]
                                          .invertedSet]
                   .location == NSNotFound;
}
static bool safePath(id p) {
    if (!string(p) || [p length] > 2048 ||
        [p rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [p containsString:@":"] || [p containsString:@"\\"])
        return false;
    for (NSString* part in [p componentsSeparatedByString:@"/"])
        if (!part.length || [part hasPrefix:@"."] || [part lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 255)
            return false;
    return true;
}
static NSString* hex(const unsigned char* b) {
    char chars[65];
    static const char digits[] = "0123456789abcdef";
    for (size_t i = 0; i < 32; i++) {
        chars[i * 2] = digits[b[i] >> 4];
        chars[i * 2 + 1] = digits[b[i] & 15];
    }
    chars[64] = 0;
    return [NSString stringWithUTF8String:chars];
}
struct FD {
    int n;
    explicit FD(int value) : n(value) {}
    ~FD() {
        if (n >= 0)
            close(n);
    }
    FD(const FD&) = delete;
};
bool FilesInUse::add(int fd) {
    std::lock_guard lock(mutex);
    if (stopped)
        return false;
    descriptors.insert(fd);
    return true;
}
void FilesInUse::remove(int fd) {
    std::lock_guard lock(mutex);
    descriptors.erase(fd);
}
void FilesInUse::cancel() {
    std::lock_guard lock(mutex);
    stopped = true;
    cancelled = true;
    for (int fd : descriptors)
        shutdown(fd, SHUT_RDWR);
}
struct Connection {
    FD fd;
    Operation operation;
    Connection(int n, Operation op) : fd(n), operation(op) {
        require(n >= 0, "Could not open the local connection.");
        // A socket accepted by the dispatch listener can inherit O_NONBLOCK on macOS.
        int flags = fcntl(n, F_GETFL);
        require(flags >= 0 && fcntl(n, F_SETFL, flags & ~O_NONBLOCK) == 0, "Could not open the local connection.");
        require(op->add(n), "Transfer cancelled.");
        int yes = 1;
        timeval timeout{40, 0};
        setsockopt(n, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        setsockopt(n, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
        setsockopt(n, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    }
    ~Connection() { operation->remove(fd.n); }
};
static void sendBytes(int f, const void* p, size_t size) {
    const uint8_t* s = (const uint8_t*)p;
    while (size) {
        ssize_t n = send(f, s, size, 0);
        if (n < 0 && errno == EINTR)
            continue;
        require(n > 0, "Wi-Fi connection interrupted. Reconnect to resume.");
        s += n;
        size -= n;
    }
}
static void receive(int f, void* p, size_t size) {
    uint8_t* s = (uint8_t*)p;
    while (size) {
        ssize_t n = recv(f, s, size, 0);
        if (n < 0 && errno == EINTR)
            continue;
        require(n > 0, "Wi-Fi connection interrupted. Reconnect to resume.");
        s += n;
        size -= n;
    }
}
static void sendJSON(int f, NSDictionary* obj) {
    NSData* d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    require(d && d.length <= maxControl, "Organ transfer information is too large.");
    uint32_t len = htonl((uint32_t)d.length);
    sendBytes(f, &len, 4);
    sendBytes(f, d.bytes, d.length);
}
static NSDictionary* readJSON(int f, size_t limit = maxControl) {
    uint32_t len;
    receive(f, &len, 4);
    len = ntohl(len);
    require(len > 0 && len <= limit, "Invalid transfer information.");
    NSMutableData* d = [NSMutableData dataWithLength:len];
    receive(f, d.mutableBytes, len);
    id value = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    require([value isKindOfClass:NSDictionary.class], "Invalid transfer information.");
    return value;
}
static std::vector<std::pair<uint32_t, uint32_t>> interfaces() {
    std::vector<std::pair<uint32_t, uint32_t>> result;
    ifaddrs* all = nullptr;
    if (!getifaddrs(&all)) {
        for (auto* i = all; i; i = i->ifa_next) {
            if (!i->ifa_addr || !i->ifa_netmask || i->ifa_addr->sa_family != AF_INET || !(i->ifa_flags & IFF_UP) ||
                (i->ifa_flags & IFF_LOOPBACK) || strncmp(i->ifa_name, "en", 2))
                continue;
            auto ip = ((sockaddr_in*)i->ifa_addr)->sin_addr.s_addr;
            result.emplace_back(ip, ((sockaddr_in*)i->ifa_netmask)->sin_addr.s_addr);
        }
        freeifaddrs(all);
    }
    return result;
}
NSString* localAddress() {
    auto found = interfaces();
    if (found.empty())
        return nil;
    in_addr addr{found.front().first};
    char buf[INET_ADDRSTRLEN];
    return [NSString stringWithUTF8String:inet_ntop(AF_INET, &addr, buf, sizeof(buf))];
}
static sockaddr_in endpoint(NSString* ip, uint16_t port) {
    sockaddr_in addr{};
    addr.sin_len = sizeof(addr);
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    require(string(ip) && inet_pton(AF_INET, ip.UTF8String, &addr.sin_addr) == 1,
            "Enter the Wi-Fi address shown on the sharing Mac.");
    return addr;
}
static bool localPeer(uint32_t ip) {
    if (ip == htonl(INADDR_LOOPBACK))
        return true;
    for (auto [address, mask] : interfaces())
        if (mask && (ip & mask) == (address & mask))
            return true;
    return false;
}
int listenAt(NSString* ip, uint16_t& port) {
    sockaddr_in addr = endpoint(ip, 0);
    int n = socket(AF_INET, SOCK_STREAM, 0);
    if (n < 0)
        return -1;
    socklen_t size = sizeof(addr);
    if (bind(n, (sockaddr*)&addr, sizeof(addr)) || listen(n, 8) || getsockname(n, (sockaddr*)&addr, &size)) {
        close(n);
        return -1;
    }
    port = ntohs(addr.sin_port);
    return n;
}
static void connectTo(int fd, NSString* ip, uint16_t port) {
    sockaddr_in addr = endpoint(ip, port);
    require(localPeer(addr.sin_addr.s_addr), "Choose a Mac on the same local network.");
    int flags = fcntl(fd, F_GETFL);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    if (connect(fd, (sockaddr*)&addr, sizeof(addr)) != 0) {
        require(errno == EINPROGRESS, "Could not connect to the sharing Mac.");
        pollfd p{fd, POLLOUT, 0};
        int err = 0;
        socklen_t len = sizeof(err);
        require(poll(&p, 1, 8000) > 0 && !getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) && !err,
                "Could not connect to the sharing Mac.");
    }
    fcntl(fd, F_SETFL, flags);
}
static bool regular(NSString* file, struct stat& st) {
    return !lstat(file.fileSystemRepresentation, &st) && S_ISREG(st.st_mode) && st.st_size > 0;
}
static NSDictionary* manifest(NSString* path) {
    struct stat st{};
    require(regular(path, st) && st.st_size <= 64 * 1024 * 1024, "Cannot read organ manifest.");
    NSData* data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
    id m = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    require([m isKindOfClass:NSDictionary.class] && string(m[@"id"]) && string(m[@"name"]) &&
                [m[@"samples"] isKindOfClass:NSArray.class] && [m[@"stops"] isKindOfClass:NSArray.class],
            "Invalid organ manifest.");
    return m;
}
static NSArray* references(NSDictionary* manifest) {
    NSMutableSet* paths = [NSMutableSet set];
    auto add = [&](id p) {
        require(safePath(p), "The organ references a file outside its folder.");
        [paths addObject:p];
    };
    for (id item in manifest[@"samples"]) {
        require([item isKindOfClass:NSDictionary.class], "Invalid organ manifest.");
        add(item[@"file"]);
    }
    for (id item in manifest[@"stops"]) {
        require([item isKindOfClass:NSDictionary.class], "Invalid organ manifest.");
        for (NSString* k in @[ @"imageOff", @"imageOn" ])
            if (item[k])
                add(item[k]);
    }
    return [paths.allObjects sortedArrayUsingSelector:@selector(compare:)];
}
static NSDictionary* package(NSString* manifestPath) {
    manifestPath = manifestPath.stringByResolvingSymlinksInPath;
    NSString* root = manifestPath.stringByDeletingLastPathComponent;
    NSDictionary* m = manifest(manifestPath);
    NSMutableArray* paths = [references(m) mutableCopy];
    qo::parseManifest(manifestPath.fileSystemRepresentation);
    NSSet* audioPaths = [NSSet setWithArray:[m[@"samples"] valueForKey:@"file"]];
    NSSet* playable = [NSSet setWithArray:paths];
    require(![paths containsObject:@"organ.json"], "Invalid organ manifest.");
    // Carry standard license files without copying unrelated files beside an imported manifest.
    for (NSString* license in @[ @"License.rtf", @"LICENSE", @"LICENSE.txt", @"LICENCE.txt" ])
        if ([NSFileManager.defaultManager fileExistsAtPath:[root stringByAppendingPathComponent:license]] &&
            ![paths containsObject:license])
            [paths addObject:license];
    [paths insertObject:@"organ.json" atIndex:0];
    NSData* manifestData = [NSData dataWithContentsOfFile:manifestPath options:NSDataReadingMappedIfSafe error:nil];
    require(manifestData && manifestData.length <= 64 * 1024 * 1024, "Cannot read organ manifest.");
    unsigned char manifestDigest[32];
    CC_SHA256(manifestData.bytes, (CC_LONG)manifestData.length, manifestDigest);
    NSMutableArray* files = [NSMutableArray array];
    NSMutableSet* names = [NSMutableSet set];
    uint64_t total = 0;
    for (NSString* p in paths) {
        NSString* norm = p.precomposedStringWithCanonicalMapping.lowercaseString;
        require(![names containsObject:norm], "Conflicting filenames in this organ.");
        [names addObject:norm];
        NSString* src = [p isEqual:@"organ.json"] ? manifestPath : [root stringByAppendingPathComponent:p];
        NSString* real = src.stringByResolvingSymlinksInPath;
        require([real hasPrefix:[root stringByAppendingString:@"/"]],
                "The organ references a file outside its folder.");
        struct stat st{};
        require(regular(real, st), "An organ file is missing.");
        if ([playable containsObject:p]) {
            FD input(open(real.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK));
            unsigned char h[12]{};
            require(input.n >= 0 && read(input.n, h, sizeof(h)) == sizeof(h), "An organ file is missing.");
            if ([audioPaths containsObject:p])
                require(!memcmp(h, "RIFF", 4) && !memcmp(h + 8, "WAVE", 4), "Invalid organ audio file.");
            else
                require(!memcmp(h, "\x89PNG\r\n\x1a\n", 8) || (h[0] == 0xff && h[1] == 0xd8) ||
                            !memcmp(h, "GIF8", 4) || !memcmp(h, "BM", 2) || !memcmp(h, "II*\0", 4) ||
                            !memcmp(h, "MM\0*", 4),
                        "Invalid organ image file.");
        }
        total += st.st_size;
        require(total <= maxBytes && files.count < maxFiles, "Organ transfer information is too large.");
        NSMutableDictionary* file = [@{
            @"path" : p,
            @"bytes" : @(st.st_size),
            @"seconds" : @(st.st_mtimespec.tv_sec),
            @"nanos" : @(st.st_mtimespec.tv_nsec)
        } mutableCopy];
        if ([p isEqual:@"organ.json"])
            file[@"digest"] = hex(manifestDigest);
        [files addObject:file];
    }
    NSData* bytes = [NSJSONSerialization dataWithJSONObject:files options:NSJSONWritingSortedKeys error:nil];
    require(bytes && bytes.length < maxControl - 4096, "Organ transfer information is too large.");
    unsigned char hash[32];
    CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, hash);
    NSDictionary* info = @{@"name" : m[@"name"], @"key" : hex(hash), @"bytes" : @(total)};
    return @{@"info" : info, @"files" : files, @"root" : root, @"manifest" : manifestPath};
}
NSArray<NSDictionary*>* catalog(NSArray<NSString*>* paths) {
    NSMutableArray* all = [NSMutableArray array];
    NSMutableSet* seen = [NSMutableSet set];
    for (NSString* p in paths)
        @autoreleasepool {
            try {
                NSDictionary* item = package(p);
                id key = item[@"info"][@"key"];
                if (![seen containsObject:key]) {
                    [all addObject:item];
                    [seen addObject:key];
                }
            } catch (const std::exception& e) {
                NSLog(@"Quiet Organ skipped %@ for sharing: %s", p.lastPathComponent, e.what());
            }
        }
    return [all copy];
}
NSArray* listings(NSArray<NSDictionary*>* catalog) { return [catalog valueForKey:@"info"]; }
static uint64_t number(id n, uint64_t max) {
    require([n isKindOfClass:NSNumber.class] && [n doubleValue] >= 0 && [n doubleValue] <= (double)max &&
                [n doubleValue] == (double)[n unsignedLongLongValue],
            "Invalid transfer information.");
    return [n unsignedLongLongValue];
}
static void sendFile(int fd, NSDictionary* package, NSDictionary* file, std::vector<uint8_t>& buffer) {
    NSString *root = package[@"root"], *p = file[@"path"];
    NSString* path = [p isEqual:@"organ.json"] ? package[@"manifest"] : [root stringByAppendingPathComponent:p];
    path = path.stringByResolvingSymlinksInPath;
    require([path hasPrefix:[root stringByAppendingString:@"/"]],
            "The organ references a file outside its folder.");
    FD input(open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK));
    struct stat st{};
    auto matches = [&] {
        return input.n >= 0 && !fstat(input.n, &st) && S_ISREG(st.st_mode) &&
               st.st_size == [file[@"bytes"] longLongValue] &&
               st.st_mtimespec.tv_sec == [file[@"seconds"] longLongValue] &&
               st.st_mtimespec.tv_nsec == [file[@"nanos"] longValue];
    };
    require(matches(), "The shared organ changed. Restart sharing.");
    CC_SHA256_CTX hash;
    CC_SHA256_Init(&hash);
    for (uint64_t left = st.st_size; left;) {
        ssize_t n = read(input.n, buffer.data(), std::min<uint64_t>(left, buffer.size()));
        if (n < 0 && errno == EINTR)
            continue;
        require(n > 0, "An organ file is missing.");
        CC_SHA256_Update(&hash, buffer.data(), (CC_LONG)n);
        sendBytes(fd, buffer.data(), n);
        left -= n;
    }
    require(matches(), "The shared organ changed. Restart sharing.");
    unsigned char digest[32];
    CC_SHA256_Final(digest, &hash);
    sendBytes(fd, digest, sizeof(digest));
}
void serveClient(int f, NSArray<NSDictionary*>* banks, NSString* code, Operation op,
                 bool (^authenticate)(NSString*, NSString*)) {
    Connection connection(f, op);
    sockaddr_in peer{};
    socklen_t len = sizeof(peer);
    require(!getpeername(f, (sockaddr*)&peer, &len) && localPeer(peer.sin_addr.s_addr),
            "Choose a Mac on the same local network.");
    NSDictionary* query = readJSON(f, 2048);
    char ip[INET_ADDRSTRLEN];
    inet_ntop(AF_INET, &peer.sin_addr, ip, sizeof(ip));
    NSString* supplied = query[@"code"];
    if (!authenticate([NSString stringWithUTF8String:ip],
                      string(supplied) && [supplied isEqual:code] ? code : nil)) {
        sendJSON(f, @{@"error" : @"Check the sharing code and try again."});
        return;
    }
    if ([@"list1" isEqual:query[@"request"]]) {
        sendJSON(f, @{@"organs" : listings(banks)});
        return;
    }
    NSDictionary* bank = nil;
    if ([@"get1" isEqual:query[@"request"]])
        for (NSDictionary* item in banks)
            if ([item[@"info"][@"key"] isEqual:query[@"key"]]) {
                bank = item;
                break;
            }
    if (!bank) {
        sendJSON(f, @{@"error" : @"The organ is no longer shared."});
        return;
    }
    NSArray* files = bank[@"files"];
    sendJSON(f, @{@"info" : bank[@"info"], @"files" : files});
    NSUInteger start = number(readJSON(f, 128)[@"start"], files.count);
    std::vector<uint8_t> buffer(256 * 1024);
    for (NSUInteger i = start; i < files.count; i++)
        @autoreleasepool {
            sendFile(f, bank, files[i], buffer);
        }
}
static NSDictionary* answer(int fd, NSDictionary* query) {
    sendJSON(fd, query);
    NSDictionary* result = readJSON(fd);
    if (result[@"error"]) {
        if ([result[@"error"] isEqual:@"Check the sharing code and try again."])
            throw std::runtime_error("Check the sharing code and try again.");
        throw std::runtime_error("The organ is no longer shared.");
    }
    return result;
}
NSArray* browse(NSString* ip, uint16_t port, NSString* code, Operation op) {
    Connection c(socket(AF_INET, SOCK_STREAM, 0), op);
    connectTo(c.fd.n, ip, port);
    id rows = answer(c.fd.n, @{@"request" : @"list1", @"code" : code})[@"organs"];
    require([rows isKindOfClass:NSArray.class] && [rows count] <= 4096, "Invalid transfer information.");
    for (id row in rows) {
        require([row isKindOfClass:NSDictionary.class] && string(row[@"name"]) && validKey(row[@"key"]),
                "Invalid transfer information.");
        number(row[@"bytes"], maxBytes);
    }
    return rows;
}
static void makeDirectory(NSString* path) {
    require([NSFileManager.defaultManager createDirectoryAtPath:path
                                    withIntermediateDirectories:YES
                                                     attributes:nil
                                                          error:nil] &&
                [path.stringByResolvingSymlinksInPath isEqual:path],
            "Cannot create the organ folder.");
}
static uint64_t verifyPlan(NSArray* files) {
    require([files isKindOfClass:NSArray.class] && files.count && files.count <= maxFiles,
            "Invalid transfer information.");
    NSMutableSet* names = [NSMutableSet set];
    uint64_t sum = 0;
    for (id file in files) {
        require([file isKindOfClass:NSDictionary.class] && safePath(file[@"path"]), "Invalid transfer path.");
        NSString* norm = [file[@"path"] precomposedStringWithCanonicalMapping].lowercaseString;
        require(![names containsObject:norm], "Conflicting filenames in this organ.");
        [names addObject:norm];
        uint64_t bytes = number(file[@"bytes"], maxBytes);
        require(bytes && bytes <= maxBytes - sum, "Invalid transfer information.");
        sum += bytes;
    }
    require([files.firstObject[@"path"] isEqual:@"organ.json"] && number(files.firstObject[@"bytes"], 64 << 20) > 0,
            "Invalid organ manifest.");
    return sum;
}
static NSDictionary* verifyManifest(NSString* file, NSArray* files) {
    NSDictionary* m = manifest(file);
    NSData* data = [NSData dataWithContentsOfFile:file options:NSDataReadingMappedIfSafe error:nil];
    unsigned char digest[32];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    require([files.firstObject[@"digest"] isEqual:hex(digest)],
            "The organ manifest changed. Reconnect and try again.");
    NSMutableSet* needed = [NSMutableSet setWithArray:references(m)];
    [needed addObject:@"organ.json"];
    NSSet* received = [NSSet setWithArray:[files valueForKey:@"path"]];
    require([needed isSubsetOfSet:received], "An organ file is missing.");
    [needed addObjectsFromArray:@[ @"License.rtf", @"LICENSE", @"LICENSE.txt", @"LICENCE.txt" ]];
    require([received isSubsetOfSet:needed], "Invalid transfer path.");
    return m;
}
static NSString* folderName(NSString* title, NSString* key) {
    NSCharacterSet* invalid = [NSCharacterSet characterSetWithCharactersInString:@"/:\\."];
    NSString* name = [[title componentsSeparatedByCharactersInSet:invalid] componentsJoinedByString:@" "];
    name = [[name componentsSeparatedByCharactersInSet:NSCharacterSet.controlCharacterSet]
        componentsJoinedByString:@""];
    if (name.length > 36)
        name = [name substringWithRange:[name rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 36)]];
    return [NSString stringWithFormat:@"%@ [%@]", name, [key substringToIndex:12]];
}
NSDictionary* install(NSString* ip, uint16_t port, NSString* code, NSString* key, NSString* directory, Operation op,
                      void (^progress)(uint64_t, uint64_t)) {
    require(validKey(key), "Invalid transfer information.");
    Connection c(socket(AF_INET, SOCK_STREAM, 0), op);
    int fd = c.fd.n;
    connectTo(fd, ip, port);
    NSDictionary* result = answer(fd, @{@"request" : @"get1", @"key" : key, @"code" : code});
    NSArray* files = result[@"files"];
    NSDictionary* info = result[@"info"];
    require([info isKindOfClass:NSDictionary.class] && [info[@"key"] isEqual:key] && string(info[@"name"]),
            "Invalid transfer information.");
    uint64_t sum = verifyPlan(files), complete = 0;
    require(number(info[@"bytes"], maxBytes) == sum, "Invalid transfer information.");
    NSData* plan = [NSJSONSerialization dataWithJSONObject:files options:NSJSONWritingSortedKeys error:nil];
    unsigned char planHash[32];
    CC_SHA256(plan.bytes, (CC_LONG)plan.length, planHash);
    require([hex(planHash) isEqual:key], "Invalid transfer information.");
    NSString* root = directory.stringByResolvingSymlinksInPath;
    makeDirectory(root);
    FD lock(open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY));
    require(lock.n >= 0 && !flock(lock.n, LOCK_EX | LOCK_NB), "Another organ installation is in progress.");
    NSString* final = [root stringByAppendingPathComponent:folderName(info[@"name"], key)];
    NSString* installed = [final stringByAppendingPathComponent:@"organ.json"];
    NSString* marker = [final stringByAppendingPathComponent:@".quiet-organ-transfer"];
    NSFileManager* fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:final]) {
        require([final.stringByResolvingSymlinksInPath isEqual:final] &&
                    [[NSString stringWithContentsOfFile:marker encoding:NSUTF8StringEncoding
                                                  error:nil] isEqual:key],
                "A different folder already exists at the installation location.");
        NSDictionary* m = verifyManifest(installed, files);
        for (NSDictionary* entry in files)
            @autoreleasepool {
                NSString* p = [final stringByAppendingPathComponent:entry[@"path"]];
                struct stat st{};
                require([p.stringByResolvingSymlinksInPath isEqual:p] && regular(p, st) &&
                            st.st_size == [entry[@"bytes"] longLongValue],
                        "The installed organ has missing or changed files.");
            }
        sendJSON(fd, @{@"start" : @(files.count)});
        progress(sum, sum);
        return @{@"name" : m[@"name"], @"path" : installed};
    }
    NSString* stage = [root stringByAppendingPathComponent:[@".receiving-" stringByAppendingString:key]];
    NSString* payload = [stage stringByAppendingPathComponent:@"library"];
    makeDirectory(payload);
    NSString* pending = [stage stringByAppendingPathComponent:@"current"];
    if (unlink(pending.fileSystemRepresentation) != 0)
        require(errno == ENOENT, "Cannot write the downloaded organ.");
    NSUInteger start = 0;
    for (NSDictionary* entry in files)
        @autoreleasepool {
            NSString* path = [payload stringByAppendingPathComponent:entry[@"path"]];
            struct stat st{};
            if (![path.stringByResolvingSymlinksInPath isEqual:path] || !regular(path, st) ||
                st.st_size != [entry[@"bytes"] longLongValue])
                break;
            complete += st.st_size;
            ++start;
        }
    NSString* incomingManifest = [payload stringByAppendingPathComponent:@"organ.json"];
    if (start)
        verifyManifest(incomingManifest, files);
    struct statfs space{};
    if (!statfs(root.fileSystemRepresentation, &space))
        require((uint64_t)space.f_bavail * space.f_bsize >= sum - complete,
                "There is not enough free space for this organ.");
    sendJSON(fd, @{@"start" : @(start)});
    progress(complete, sum);
    std::vector<uint8_t> buffer(256 * 1024);
    uint64_t lastUpdate = complete;
    for (NSUInteger i = start; i < files.count; i++)
        @autoreleasepool {
            NSDictionary* entry = files[i];
            NSString* path = [payload stringByAppendingPathComponent:entry[@"path"]];
            makeDirectory(path.stringByDeletingLastPathComponent);
            FD out(open(pending.fileSystemRepresentation, O_CREAT | O_TRUNC | O_WRONLY | O_NOFOLLOW, 0600));
            require(out.n >= 0, "Cannot write the downloaded organ.");
            CC_SHA256_CTX hash;
            CC_SHA256_Init(&hash);
            for (uint64_t left = [entry[@"bytes"] unsignedLongLongValue]; left;) {
                size_t n = std::min<uint64_t>(buffer.size(), left);
                receive(fd, buffer.data(), n);
                CC_SHA256_Update(&hash, buffer.data(), (CC_LONG)n);
                for (size_t written = 0; written < n;) {
                    ssize_t k = write(out.n, buffer.data() + written, n - written);
                    if (k < 0 && errno == EINTR)
                        continue;
                    require(k > 0, "Cannot write the downloaded organ.");
                    written += k;
                }
                left -= n;
                complete += n;
                if (complete - lastUpdate >= 1024 * 1024) {
                    progress(complete, sum);
                    lastUpdate = complete;
                }
            }
            unsigned char got[32], expected[32];
            CC_SHA256_Final(got, &hash);
            receive(fd, expected, sizeof(expected));
            require(!memcmp(got, expected, 32),
                    "A downloaded file failed its integrity check. Retry the transfer.");
            if (i == 0)
                verifyManifest(pending, files);
            require(!rename(pending.fileSystemRepresentation, path.fileSystemRepresentation),
                    "Cannot write the downloaded organ.");
        }
    NSDictionary* m = verifyManifest(incomingManifest, files);
    require([info[@"name"] isEqual:m[@"name"]], "Invalid organ manifest.");
    qo::parseManifest(incomingManifest.fileSystemRepresentation);
    require(!op->cancelled, "Transfer cancelled.");
    require([key writeToFile:[payload stringByAppendingPathComponent:@".quiet-organ-transfer"]
                  atomically:YES
                    encoding:NSUTF8StringEncoding
                       error:nil] &&
                [fm moveItemAtPath:payload toPath:final error:nil],
            "Cannot finish installing the organ.");
    [fm removeItemAtPath:stage error:nil];
    progress(sum, sum);
    return @{@"name" : m[@"name"], @"path" : installed};
}
} // namespace librarywire
