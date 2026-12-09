#pragma once
#include <array>
#include <atomic>
#include <cstdint>
#include <cstddef>
#include <string>
#include <vector>

namespace qo {
constexpr size_t MaxStops = 128, MaxVoices = 2048, MaxRoutes = 8, Divisions = 4;

// Samples remain immutable, resident, and owned by Organ while rendering.
struct Sample {
    uint32_t rate = 48000;
    uint32_t loopStart = 0, loopEnd = 0; // exclusive end; zero means no loop
    std::vector<int16_t> pcm; // interleaved stereo, deliberately not expanded to float
    size_t frames() const { return pcm.size() / 2; }
    bool looping() const { return loopEnd > loopStart && loopEnd <= frames(); }
};
struct ReleaseLayer { uint32_t sample; float maxMs, fadeMs; };
struct Pipe { uint32_t attack = 0; int32_t release = -1; float gain = 1; uint32_t releaseStart = 0; float pitchRatio = 1, releaseFadeMs = 5; std::vector<ReleaseLayer> releases{}; };
struct Stop {
    std::string id, name, imageOff, imageOn;
    uint8_t division = 0;
    std::array<std::vector<Pipe>, 128> notes, tremNotes;
};
struct Organ {
    std::string id, name;
    // On-demand banks allocate every slot before playback. Fill an empty slot once before
    // publishing the first Stops event that uses it. Resident slots never move or change.
    std::vector<Sample> samples;
    std::vector<Stop> stops;
    bool onDemand = false, hasRecordedTrem = false;
};
struct Route {
    int32_t source = 0; // CoreMIDI unique ID; zero explicitly means any source
    uint8_t channel = 0, low = 36, high = 96, targetLow = 36, division = 0;
    bool enabled = false;
};
struct Expression {
    int32_t source = 0;
    int channel = -1;
    uint8_t controller = 11;
    int division = -1; // -1: overall expression
};
struct SoundSettings {
    bool adaptiveRelease = false, swell = false, recordedTrem = false;
    float wind = 0, tremDepth = 0, tremRate = 5.5f;
    std::array<float, MaxStops> levelDb{}, brightness{};
};
struct CouplerVolume {
    bool enabled = false;
    float level = 1;
};
// These bits are shared with installed tablet remotes and saved registrations.
constexpr uint8_t GreatToPedal = 1, SwellToGreat = 2;
constexpr uint8_t CouplerMask = GreatToPedal | SwellToGreat;
struct Configuration {
    SoundSettings sound;
    uint8_t couplers = 0;
    float reverb = 0;
    std::array<Route, MaxRoutes> routes{};
    Expression expression;
    uint32_t voiceLimit = 1024;
    std::array<float, Divisions> divisionVolumes{1,1,1,1};
    std::array<CouplerVolume, 2> couplerVolumes{}; // Great, Swell
};
struct Calibration {
    bool haveLow = false;
    int32_t source = 0;
    uint8_t channel = 0, low = 0;
    // Two note-ons, lowest then highest. Reject a different keyboard or reversed range.
    bool capture(int32_t src, uint8_t ch, uint8_t note, uint8_t division,
                 uint8_t targetLow, Route& result);
};

enum class EventType : uint8_t { Midi, Stops, Master, Expression, DivisionVolume, ComputerKey, Panic, Sound, Reverb, CouplerVolume };
struct Event {
    EventType type = EventType::Panic;
    int32_t source = 0;
    uint8_t status = 0, a = 0, b = 0;
    float value = 0;
    std::array<uint64_t, 2> stops{};
    uint8_t couplers = 0;
    uint64_t inputHostTime = 0; // Host clock at input receipt, for latency measurement.
    uint64_t epoch = 0; // stamped by Engine::push, never supplied by callers
};

// Bounded multiple-producer/single-consumer queue. No locks or dynamic storage.
// Producers are bounded too: contention or overflow requests a fail-silent reset.
template<size_t Capacity> class EventQueue {
    static_assert((Capacity & (Capacity - 1)) == 0, "power of two required");
    static_assert(std::atomic<size_t>::is_always_lock_free, "lock-free indices required");
    struct Cell { std::atomic<size_t> sequence; Event value; };
    std::array<Cell, Capacity> cells_;
    alignas(64) std::atomic<size_t> write_{0};
    alignas(64) size_t read_ = 0;
public:
    EventQueue() { for (size_t i = 0; i < Capacity; ++i) cells_[i].sequence.store(i); }
    bool push(const Event& value) noexcept {
        size_t pos = write_.load(std::memory_order_relaxed);
        for (unsigned attempt = 0; attempt < 16; ++attempt) {
            auto& cell = cells_[pos & (Capacity - 1)];
            auto sequence = cell.sequence.load(std::memory_order_acquire);
            auto difference = static_cast<intptr_t>(sequence - pos);
            if (difference == 0) {
                if (write_.compare_exchange_weak(pos, pos + 1, std::memory_order_relaxed)) {
                    cell.value = value;
                    cell.sequence.store(pos + 1, std::memory_order_release);
                    return true;
                }
            } else if (difference < 0) return false;
            else pos = write_.load(std::memory_order_relaxed);
        }
        return false;
    }
    bool pop(Event& value) noexcept {
        auto& cell = cells_[read_ & (Capacity - 1)];
        if (cell.sequence.load(std::memory_order_acquire) != read_ + 1) return false;
        value = cell.value;
        cell.sequence.store(read_ + Capacity, std::memory_order_release);
        ++read_;
        return true;
    }
};

// Parses a MIDI 1 byte stream, including running status, realtime interleaving and SysEx.
class MidiParser {
    uint8_t status_ = 0, data_[2]{}, count_ = 0;
public:
    template<class Sink> void feed(const uint8_t* bytes, size_t length, Sink&& sink) {
        for (size_t i = 0; i < length; ++i) {
            uint8_t b = bytes[i];
            if (b >= 0xf8) continue;
            if (b & 0x80) { status_ = b < 0xf0 ? b : 0; count_ = 0; continue; }
            if (!status_) continue;
            data_[count_++] = b;
            unsigned needed = (status_ & 0xe0) == 0xc0 ? 1 : 2;
            if (count_ == needed) {
                sink(status_, data_[0], needed == 2 ? data_[1] : uint8_t(0));
                count_ = 0;
            }
        }
    }
};

class Engine {
    enum class Gate : uint8_t { Closed, Direct, Coupled };
    static constexpr uint16_t NoVoice = MaxVoices;
    static constexpr size_t ModulationFrames = 32;
    struct Voice {
        uint16_t nextHeld = NoVoice;
        const Sample *sample = nullptr, *release = nullptr, *previous = nullptr;
        double position = 0, step = 1, previousPosition = 0, previousStep = 1;
        float gain = 1, fade = 1, fadeStep = 0, pitchRatio = 1, releaseFadeMs = 5;
        uint32_t blendLeft = 0, blendTotal = 1, releaseStart = 0;
        uint64_t age = 0;
        uint8_t stop = 0, note = 0, division = 0;
        bool releasing = false, recordedTrem = false;
        bool coupled = false;
        float coupledBlend = 0;
        const Pipe* pipe = nullptr;
        uint64_t began = 0;
        float releaseLevel = 1, lowL = 0, lowR = 0;
    };
    const Organ* organ_ = nullptr;
    Configuration config_;
    double rate_ = 48000;
    EventQueue<4096> queue_;
    std::atomic<bool> overflow_{false};
    std::atomic<uint64_t> epoch_{1};
    std::array<Voice, MaxVoices> voices_{};
    std::array<Voice, 32> tails_{};
    size_t tailCursor_ = 0;
    std::array<uint16_t, MaxVoices> active_{}, free_{};
    size_t count_ = 0, freeCount_ = 0;
    uint64_t age_ = 0;
    std::array<std::array<bool, 128>, MaxRoutes> held_{};
    std::array<std::array<bool,128>,Divisions> computerHeld_{};
    std::array<std::array<Gate, 128>, MaxStops> gates_{};
    // Only sounding attacks are linked. Released generations may overlap a new key press.
    std::array<std::array<uint16_t, 128>, MaxStops> heldVoiceHeads_{};
    std::array<uint64_t, 2> stops_{};
    std::array<float, Divisions + 1> expression_{}, expressionTarget_{};
    std::array<float, Divisions> divisionVolume_{1,1,1,1}, divisionVolumeTarget_{1,1,1,1};
    std::array<float, 2> coupledVolume_{1,1};
    struct ReverbDelay {
        std::vector<float> data;
        size_t position = 0, valid = 0;
        void reset() noexcept { position = valid = 0; }
        float tap(size_t frames) const noexcept {
            if (frames > valid) return 0;
            return data[position >= frames ? position-frames : position+data.size()-frames];
        }
        void write(float sample) noexcept {
            data[position] = sample;
            if (++position == data.size()) position = 0;
            if (valid < data.size()) ++valid;
        }
        float diffuse(float input) noexcept {
            float delayed = tap(data.size());
            float output = delayed - .60f*input;
            write(input + .60f*output);
            return output;
        }
    };
    std::array<ReverbDelay,8> reverbDelays_;
    std::array<ReverbDelay,2> reflectionHistory_;
    std::array<ReverbDelay,4> diffusers_;
    std::array<size_t,6> reflectionFrames_{};
    std::array<float,8> filtered_{}, lowFeedback_{}, highFeedback_{};
    float reverbMix_ = 0, reverbDamping_ = 0;
    void clearReverb() noexcept;
    void mixReverb(float& left, float& right, float smoothing) noexcept;
    float master_ = .12f, masterTarget_ = .12f;
    std::atomic<float> outputPeak_{0};
    std::atomic<uint32_t> reportedVoices_{0}, dropped_{0}, clipped_{0}, stolen_{0};
    std::atomic<float> reportedExpression_{1};
    void apply(const Event&) noexcept;
    void refresh(uint8_t note) noexcept;
    void start(size_t stop, uint8_t note, const Pipe&, bool recorded) noexcept;
    void release(Voice&) noexcept;
    void unlinkHeldVoice(uint16_t index) noexcept;
    void silence() noexcept;
    uint64_t renderedInputTime_ = 0;
    uint64_t frameClock_ = 0;
    double phase_ = 0;
    std::array<float, Divisions> pressure_{}, speed_{1,1,1,1}, amplitude_{1,1,1,1};
    std::array<float, MaxStops> rankGain_{}, rankBright_{};
    float toneCoeff_ = 1, swellL_ = 0, swellR_ = 0;
    void updateRank(size_t);
    struct Stereo { float left = 0, right = 0; };
    double playbackStep(const Voice&) const noexcept;
    size_t playableFrames(const Voice&, size_t limit) const noexcept;
    size_t mixVoice(Voice&, Stereo* bus, const float* levels, size_t frames) noexcept;
public:
    Engine();
    // Control thread only, WITH AUDIO STOPPED. May allocate/throw during validation.
    void configure(const Organ*, const Configuration&, double sampleRate,
                   std::array<uint64_t, 2> stops, float master);
    bool push(const Event& e) noexcept;
    // Sole audio consumer. No allocation, deallocation, locks, I/O or OS calls.
    void render(float* left, float* right, size_t frames) noexcept;
    // Called by the audio consumer immediately after render().
    uint64_t renderedInputTime() const { return renderedInputTime_; }
    uint32_t activeVoices() const { return reportedVoices_.load(std::memory_order_relaxed); }
    uint32_t droppedEvents() const { return dropped_.load(std::memory_order_relaxed); }
    uint32_t clippedSamples() const { return clipped_.load(std::memory_order_relaxed); }
    uint32_t stolenVoices() const { return stolen_.load(std::memory_order_relaxed); }
    float takeOutputPeak() { return outputPeak_.exchange(0, std::memory_order_relaxed); }
    float expressionLevel() const { return reportedExpression_.load(std::memory_order_relaxed); }
};

// No native handles in saved state. Re-resolve the preferred UID after each wake.
struct OutputDevice { uint32_t handle; std::string uid; bool builtIn, alive; double rate; };
uint32_t chooseOutput(const std::vector<OutputDevice>& devices, const std::string& preferredUID);
Sample loadWave(const std::string& path, size_t maximumPCMBytes);
Organ makeDemoOrgan();

} // namespace qo
