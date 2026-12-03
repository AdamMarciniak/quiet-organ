#import <Foundation/Foundation.h>
#include "manifest.hpp"
#include <algorithm>
#include <filesystem>
#include <numeric>
#include <tuple>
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
OrganManifest parseManifest(const std::string& path) {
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
        std::map<std::tuple<std::string, uint32_t, uint32_t>, uint32_t> cache;
        std::vector<SampleSource> sources;
        NSArray* samples = array(root[@"samples"], "samples");
        if (samples.count > 65536) throw std::runtime_error("Too many samples");
        for (id item in samples) {
            NSDictionary* s = dict(item);
            auto id = text(s[@"id"], "sample id");
            if (ids.count(id)) throw std::runtime_error("Duplicate sample ID: " + id);
            auto file = resolve(s[@"file"]);
            // Different explicit loop definitions need distinct sample metadata/storage.
            NSArray* loop = s[@"loop"] ? array(s[@"loop"], "loop") : nil;
            uint32_t start = 0, end = 0;
            if (loop) {
                if (loop.count != 2) throw std::runtime_error("Loop needs [start, exclusiveEnd]");
                start = number(loop[0], 0, INT32_MAX, "loop start"); end = number(loop[1], 1, INT32_MAX, "loop end");
            }
            auto key = std::make_tuple(file, start, end);
            auto [found, inserted] = cache.try_emplace(std::move(key), uint32_t(sources.size()));
            ids.emplace(std::move(id), found->second);
            if (inserted) sources.push_back({std::move(file), start, end});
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
            auto readPipes = [&](NSArray* entries, auto& notes) {
                for (id entry in entries) {
                    NSDictionary* p = dict(entry);
                    int note = number(p[@"note"], 0, 127, "note");
                    if (notes[note].size() >= 16) throw std::runtime_error("Too many pipe layers");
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
                    if (pipe.release >= 0) {
                        auto& source = sources[size_t(pipe.release)];
                        source.minimumFrames = std::max(source.minimumFrames, pipe.releaseStart + 1);
                    }
                    if (p[@"releases"]) {
                        for (id entry in array(p[@"releases"], "releases")) {
                            NSDictionary* layer = dict(entry);
                            auto sample = lookup(layer[@"sample"]);
                            auto ms = number(layer[@"maxMs"], 1, 60000, "release duration");
                            auto fade = number(layer[@"fadeMs"], 0, 1000, "release fade");
                            if ((!pipe.releases.empty() && ms <= pipe.releases.back().maxMs) || pipe.releases.size() >= 16)
                                throw std::runtime_error("Release layers must have increasing durations (maximum 16)");
                            pipe.releases.push_back({sample, float(ms), float(fade)});
                        }
                    }
                    notes[note].push_back(std::move(pipe));
                }
            };
            readPipes(array(s[@"pipes"], "pipes"), stop.notes);
            if (s[@"tremPipes"]) {
                NSArray* trem = array(s[@"tremPipes"], "tremPipes");
                readPipes(trem, stop.tremNotes);
                if (trem.count) bank->hasRecordedTrem = true;
            }
            bank->stops.push_back(std::move(stop));
        }
        bank->samples.resize(sources.size());
        return {std::move(bank), std::move(sources)};
    }
}

std::vector<size_t> missingStopSamples(const Organ& organ, const std::array<uint64_t, 2>& stops, bool recordedTrem) {
    std::vector<bool> needed(organ.samples.size());
    for (size_t i = 0; i < organ.stops.size(); ++i) {
        if (!((stops[i / 64] >> (i % 64)) & 1)) continue;
        for (const auto* ranks : {&organ.stops[i].notes, &organ.stops[i].tremNotes}) {
          if (ranks == &organ.stops[i].tremNotes && !recordedTrem) continue;
          for (const auto& layers : *ranks) {
            for (const auto& pipe : layers) {
                needed[pipe.attack] = true;
                for (const auto& layer : pipe.releases) needed[layer.sample] = true;
                if (pipe.release >= 0) needed[size_t(pipe.release)] = true;
            }
          }
        }
    }
    std::vector<size_t> missing;
    for (size_t i = 0; i < needed.size(); ++i)
        if (needed[i] && organ.samples[i].pcm.empty()) missing.push_back(i);
    return missing;
}

LoadedSamples loadSamples(const std::vector<SampleSource>& sources, const std::vector<size_t>& indices, size_t budget, const std::function<void(int)>& progress) {
    LoadedSamples loaded;
    loaded.reserve(indices.size());
    int reported = 0;
    for (size_t i : indices) {
        const auto& source = sources.at(i);
        auto sample = loadWave(source.file, budget);
        if (source.loopEnd) {
            sample.loopStart = source.loopStart;
            sample.loopEnd = source.loopEnd;
            if (!sample.looping()) throw std::runtime_error("Invalid explicit loop: " + source.file);
        }
        if (sample.frames() < source.minimumFrames) throw std::runtime_error("Invalid release start: " + source.file);
        budget -= sample.pcm.size() * sizeof(int16_t);
        loaded.emplace_back(i, std::move(sample));
        if (progress) {
            int percent = int(100 * loaded.size() / indices.size());
            if (percent != reported) { reported = percent; progress(percent); }
        }
    }
    return loaded;
}

void loadAllSamples(OrganManifest& manifest, size_t budget, const std::function<void(int)>& progress) {
    std::vector<size_t> indices(manifest.sources.size());
    std::iota(indices.begin(), indices.end(), 0);
    for (auto&& [index, sample] : loadSamples(manifest.sources, indices, budget, progress))
        manifest.organ->samples[index] = std::move(sample);
}

std::unique_ptr<Organ> loadManifest(const std::string& path, size_t budget) {
    auto manifest = parseManifest(path);
    loadAllSamples(manifest,budget);
    return std::move(manifest.organ);
}
}
