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
struct Pipe { uint32_t attack = 0; int32_t release = -1; float gain = 1; uint32_t releaseStart = 0; float pitchRatio = 1, releaseFadeMs = 5; };
struct Stop {
    std::string id, name, imageOff, imageOn;
    uint8_t division = 0;
    std::array<std::vector<Pipe>, 128> notes;
};
struct Organ { std::string id, name; std::vector<Sample> samples; std::vector<Stop> stops; };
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
struct Configuration {
    std::array<Route, MaxRoutes> routes{};
    Expression expression;
    uint32_t voiceLimit = 1024;
    std::array<float, Divisions> divisionVolumes{1,1,1,1};
};
struct Calibration {
    bool haveLow = false;
    int32_t source = 0;
    uint8_t channel = 0, low = 0;
    // Two note-ons, lowest then highest. Reject a different keyboard or reversed range.
    bool capture(int32_t src, uint8_t ch, uint8_t note, uint8_t division,
                 uint8_t targetLow, Route& result);
};

enum class EventType : uint8_t { Midi, Stops, Master, Expression, DivisionVolume, ComputerKey, Panic };
struct Event {
    EventType type = EventType::Panic;
    int32_t source = 0;
    uint8_t status = 0, a = 0, b = 0;
    float value = 0;
    std::array<uint64_t, 2> stops{};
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
    struct Voice {
        const Sample *sample = nullptr, *release = nullptr, *previous = nullptr;
        double position = 0, step = 1, previousPosition = 0, previousStep = 1;
        float gain = 1, fade = 1, fadeStep = 0, pitchRatio = 1, releaseFadeMs = 5;
        uint32_t blendLeft = 0, blendTotal = 1, releaseStart = 0;
        uint64_t age = 0;
        uint8_t stop = 0, note = 0, division = 0;
        bool releasing = false;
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
    std::array<std::array<bool, 128>, MaxStops> gates_{};
    std::array<uint64_t, 2> stops_{};
    std::array<float, Divisions + 1> expression_{}, expressionTarget_{};
    std::array<float, Divisions> divisionVolume_{1,1,1,1}, divisionVolumeTarget_{1,1,1,1};
    float master_ = .12f, masterTarget_ = .12f;
    std::atomic<uint32_t> reportedVoices_{0}, dropped_{0}, clipped_{0}, stolen_{0};
    std::atomic<float> reportedExpression_{1};
    void apply(const Event&) noexcept;
    void refresh(uint8_t note) noexcept;
    void start(size_t stop, uint8_t note, const Pipe&) noexcept;
    void release(Voice&) noexcept;
    void silence() noexcept;
    static bool read(Voice&, float&, float&) noexcept;
public:
    Engine();
    // Control thread only, WITH AUDIO STOPPED. May allocate/throw during validation.
    void configure(const Organ*, const Configuration&, double sampleRate,
                   std::array<uint64_t, 2> stops, float master);
    bool push(const Event& e) noexcept;
    // Sole audio consumer. No allocation, deallocation, locks, I/O or OS calls.
    void render(float* left, float* right, size_t frames) noexcept;
    uint32_t activeVoices() const { return reportedVoices_.load(std::memory_order_relaxed); }
    uint32_t droppedEvents() const { return dropped_.load(std::memory_order_relaxed); }
    uint32_t clippedSamples() const { return clipped_.load(std::memory_order_relaxed); }
    uint32_t stolenVoices() const { return stolen_.load(std::memory_order_relaxed); }
    float expressionLevel() const { return reportedExpression_.load(std::memory_order_relaxed); }
};

// No native handles in saved state. Re-resolve the preferred UID after each wake.
struct OutputDevice { uint32_t handle; std::string uid; bool builtIn, alive; double rate; };
uint32_t chooseOutput(const std::vector<OutputDevice>& devices, const std::string& preferredUID);
Sample loadWave(const std::string& path, size_t maximumPCMBytes);
Organ makeDemoOrgan();
void addLowerPedalStops(Organ& organ);
} // namespace qo
