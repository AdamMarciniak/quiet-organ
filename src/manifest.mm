#import <Foundation/Foundation.h>
#include "manifest.hpp"
#include <filesystem>
#include <cmath>
#include <climits>
#include <map>
#include <set>
#include <stdexcept>

namespace qo {
static std::string text(id value, const char* field) {
    if (![value isKindOfClass:[NSString class]] || ![value length]) throw std::runtime_error(std::string("Missing string: ") + field);
    return [(NSString*)value UTF8String];
}
static int number(id value, int low, int high, const char* field) {
    if (![value isKindOfClass:[NSNumber class]]) throw std::runtime_error(std::string("Missing number: ") + field);
    double n = [value doubleValue];
    if (!std::isfinite(n) || n < low || n > high || n != int(n)) throw std::runtime_error(std::string("Invalid number: ") + field);
    return int(n);
}
static NSArray* array(id value, const char* field) {
    if (![value isKindOfClass:[NSArray class]]) throw std::runtime_error(std::string("Missing array: ") + field);
    return value;
}
static NSDictionary* dict(id value) {
    if (![value isKindOfClass:[NSDictionary class]]) throw std::runtime_error("Expected JSON object");
    return value;
}
std::unique_ptr<Organ> loadManifest(const std::string& path, size_t budget) {
    @autoreleasepool {
        NSError* error = nil;
        NSData* data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path.c_str()] options:0 error:&error];
        if (!data || data.length > 64 * 1024 * 1024) throw std::runtime_error("Cannot read organ manifest (maximum 64 MB)");
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        NSDictionary* root = dict(parsed);
        number(root[@"version"], 1, 1, "version");
        auto bank = std::make_unique<Organ>();
        bank->id = text(root[@"id"], "id"); bank->name = text(root[@"name"], "name");
        std::filesystem::path base = std::filesystem::absolute(path).parent_path();
        auto resolve = [&](id value) { return std::filesystem::weakly_canonical(base / text(value, "file")).string(); };
        std::map<std::string, uint32_t> ids;
        std::map<std::string, uint32_t> cache;
        NSArray* samples = array(root[@"samples"], "samples");
        if (samples.count > 65536) throw std::runtime_error("Too many samples");
        size_t used = 0;
        for (id item in samples) {
            NSDictionary* s = dict(item);
            auto id = text(s[@"id"], "sample id");
            if (ids.count(id)) throw std::runtime_error("Duplicate sample ID: " + id);
            auto file = resolve(s[@"file"]);
            // Different explicit loop definitions need distinct sample metadata/storage.
            std::string cacheKey = file;
            NSArray* loop = s[@"loop"] ? array(s[@"loop"], "loop") : nil;
            uint32_t start = 0, end = 0;
            if (loop) {
                if (loop.count != 2) throw std::runtime_error("Loop needs [start, exclusiveEnd]");
                start = number(loop[0], 0, INT32_MAX, "loop start"); end = number(loop[1], 1, INT32_MAX, "loop end");
                cacheKey += ":" + std::to_string(start) + ":" + std::to_string(end);
            }
            if (auto found = cache.find(cacheKey); found != cache.end()) { ids[id] = found->second; continue; }
            auto sample = loadWave(file, budget - used);
            if (loop) { sample.loopStart = start; sample.loopEnd = end; if (!sample.looping()) throw std::runtime_error("Invalid explicit loop"); }
            used += sample.pcm.size() * sizeof(int16_t);
            ids[id] = uint32_t(bank->samples.size()); cache[cacheKey] = ids[id]; bank->samples.push_back(std::move(sample));
        }
        std::set<std::string> stopIDs;
        NSArray* stops = array(root[@"stops"], "stops");
        if (stops.count == 0 || stops.count > MaxStops) throw std::runtime_error("Organ needs 1..128 stops");
        for (id item in stops) {
            NSDictionary* s = dict(item);
            Stop stop; stop.id = text(s[@"id"], "stop id"); stop.name = text(s[@"name"], "stop name");
            if (!stopIDs.insert(stop.id).second) throw std::runtime_error("Duplicate stop ID");
            stop.division = number(s[@"division"], 0, 3, "division");
            if (s[@"imageOff"]) stop.imageOff = resolve(s[@"imageOff"]);
            if (s[@"imageOn"]) stop.imageOn = resolve(s[@"imageOn"]);
            for (id entry in array(s[@"pipes"], "pipes")) {
                NSDictionary* p = dict(entry);
                int note = number(p[@"note"], 0, 127, "note");
                if (stop.notes[note].size() >= 16) throw std::runtime_error("Too many pipe layers");
                auto lookup = [&](id value) {
                    auto name = text(value, "sample reference");
                    auto found = ids.find(name);
                    if (found == ids.end()) throw std::runtime_error("Unknown sample: " + name);
                    return found->second;
                };
                Pipe pipe; pipe.attack = lookup(p[@"attack"]);
                if (p[@"release"]) pipe.release = int32_t(lookup(p[@"release"]));
                for (NSString* field in @[@"pitchRatio",@"releaseFadeMs"]) if (p[field]) {
                    if (![p[field] isKindOfClass:NSNumber.class]) throw std::runtime_error("Invalid pitch/crossfade");
                    float value = [p[field] floatValue];
                    if (!std::isfinite(value)) throw std::runtime_error("Invalid pitch/crossfade");
                    if ([field isEqualToString:@"pitchRatio"]) pipe.pitchRatio = value; else pipe.releaseFadeMs = value;
                }
                if (p[@"releaseStart"]) {
                    if (pipe.release < 0) throw std::runtime_error("releaseStart requires a release sample");
                    pipe.releaseStart = number(p[@"releaseStart"],0,INT32_MAX,"releaseStart");
                }
                if (p[@"gain"]) {
                    if (![p[@"gain"] isKindOfClass:[NSNumber class]]) throw std::runtime_error("Invalid gain");
                    pipe.gain = [p[@"gain"] floatValue];
                    if (!std::isfinite(pipe.gain) || pipe.gain < 0 || pipe.gain > 8) throw std::runtime_error("Invalid gain");
                }
                stop.notes[note].push_back(pipe);
            }
            bank->stops.push_back(std::move(stop));
        }
        addLowerPedalStops(*bank);
        return bank;
    }
}
}
