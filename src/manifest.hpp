#pragma once
#include "engine.hpp"
#include <memory>
#include <functional>
#include <utility>

namespace qo {
constexpr size_t DefaultSampleBudget = size_t(8) * 1024 * 1024 * 1024;

struct SampleSource {
    std::string file;
    uint32_t loopStart = 0, loopEnd = 0, minimumFrames = 2;
};
struct OrganManifest {
    std::unique_ptr<Organ> organ;
    std::vector<SampleSource> sources;
};
using LoadedSamples = std::vector<std::pair<size_t, Sample>>;

OrganManifest parseManifest(const std::string& path);
std::vector<size_t> missingStopSamples(const Organ& organ, const std::array<uint64_t, 2>& stops, bool recordedTrem = false);
LoadedSamples loadSamples(const std::vector<SampleSource>& sources, const std::vector<size_t>& indices,
                          size_t budget = DefaultSampleBudget, const std::function<void(int)>& progress = {});
void loadAllSamples(OrganManifest& manifest, size_t budget = DefaultSampleBudget, const std::function<void(int)>& progress = {});
std::unique_ptr<Organ> loadManifest(const std::string& path, size_t budget = DefaultSampleBudget);
}
