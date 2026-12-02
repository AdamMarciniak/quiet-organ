#include "engine.hpp"
#include <algorithm>
#include <cmath>
#include <stdexcept>

namespace qo {
bool Calibration::capture(int32_t src, uint8_t ch, uint8_t note, uint8_t division,
                          uint8_t targetLow, Route& result) {
    if (ch > 15 || note > 127 || division >= Divisions) return false;
    if (!haveLow) { source = src; channel = ch; low = note; haveLow = true; return false; }
    if (source != src || channel != ch || note <= low || int(targetLow) + note - low > 127) return false;
    result = {source, channel, low, note, targetLow, division, true};
    haveLow = false;
    return true;
}
uint32_t chooseOutput(const std::vector<OutputDevice>& devices, const std::string& preferred) {
    for (const auto& d : devices) if (d.alive && d.uid == preferred) return d.handle;
    for (const auto& d : devices) if (d.alive && d.builtIn) return d.handle;
    return 0;
}
Engine::Engine() { expression_.fill(1); expressionTarget_.fill(1); silence(); }
void Engine::configure(const Organ* organ, const Configuration& config, double sampleRate,
                       std::array<uint64_t, 2> stops, float master) {
    if (!std::isfinite(sampleRate) || sampleRate < 8000 || sampleRate > 384000)
        throw std::runtime_error("Invalid output sample rate");
    if (config.voiceLimit == 0 || config.voiceLimit > MaxVoices)
        throw std::runtime_error("Voice limit must be 1..2048");
    for (float volume : config.divisionVolumes)
        if (!std::isfinite(volume) || volume < 0 || volume > 1) throw std::runtime_error("Invalid keyboard volume");
    for (const auto& r : config.routes) if (r.enabled &&
        (r.channel > 15 || r.high > 127 || r.low > r.high || r.division >= Divisions ||
         int(r.targetLow) + r.high - r.low > 127)) throw std::runtime_error("Invalid MIDI mapping");
    if (config.expression.channel < -1 || config.expression.channel > 15 ||
        config.expression.controller > 127 || config.expression.division < -1 ||
        config.expression.division >= int(Divisions)) throw std::runtime_error("Invalid expression mapping");
    if (organ) {
        if (organ->stops.size() > MaxStops) throw std::runtime_error("Too many stops");
        for (const auto& sample : organ->samples)
            if (sample.frames() < 2 || sample.pcm.size() % 2 || sample.rate < 8000 || sample.rate > 384000 ||
                (sample.loopEnd && !sample.looping())) throw std::runtime_error("Invalid sample");
        for (const auto& stop : organ->stops) {
            if (stop.division >= Divisions) throw std::runtime_error("Invalid stop division");
            for (const auto& pipes : stop.notes) {
                if (pipes.size() > 16) throw std::runtime_error("At most 16 layers per pipe");
                for (const auto& p : pipes)
                    if (p.attack >= organ->samples.size() || p.release < -1 ||
                        p.release >= int(organ->samples.size()) || !std::isfinite(p.gain) || p.gain < 0 || p.gain > 8 || !std::isfinite(p.pitchRatio) || p.pitchRatio < .25 || p.pitchRatio > 4 ||
                        !std::isfinite(p.releaseFadeMs) || p.releaseFadeMs < 0 || p.releaseFadeMs > 1000 ||
                        (p.release >= 0 && p.releaseStart >= organ->samples[size_t(p.release)].frames()))
                        throw std::runtime_error("Invalid pipe");
            }
        }
    }
    epoch_.fetch_add(1, std::memory_order_acq_rel);
    Event ignored; for (size_t i = 0; i < 4096 && queue_.pop(ignored); ++i) {}
    overflow_.store(false);
    organ_ = organ; config_ = config; rate_ = sampleRate; stops_ = stops;
    divisionVolume_ = divisionVolumeTarget_ = config.divisionVolumes;
    master_ = masterTarget_ = std::isfinite(master) ? std::clamp(master, 0.f, 1.f) : .12f;
    // Retain expression across route/audio restarts. A reconnect must not jump to full volume.
    silence();
}
bool Engine::push(const Event& e) noexcept {
    Event stamped = e; stamped.epoch = epoch_.load(std::memory_order_acquire);
    if (queue_.push(stamped)) return true;
    dropped_.fetch_add(1, std::memory_order_relaxed);
    overflow_.store(true, std::memory_order_release);
    return false;
}
void Engine::silence() noexcept {
    count_ = 0; freeCount_ = config_.voiceLimit;
    for (size_t i = 0; i < freeCount_; ++i) free_[i] = uint16_t(i);
    for (auto& h : held_) h.fill(false);
    for (auto& h : computerHeld_) h.fill(false);
    for (auto& g : gates_) g.fill(false);
    for (auto& t : tails_) t.sample = nullptr;
    reportedVoices_.store(0, std::memory_order_relaxed);
}
void Engine::start(size_t stop, uint8_t note, const Pipe& pipe) noexcept {
    uint16_t index;
    if (freeCount_) { index = free_[--freeCount_]; active_[count_++] = index; }
    else {
        index = active_[0];
        for (size_t i = 1; i < count_; ++i) {
            auto candidate = active_[i];
            const auto &a = voices_[candidate], &b = voices_[index];
            if ((a.releasing && !b.releasing) || (a.releasing == b.releasing && a.age < b.age)) index = candidate;
        }
        // A separate fixed tail pool avoids a discontinuity on ordinary voice stealing.
        auto& tail = tails_[tailCursor_++ % tails_.size()];
        tail = voices_[index]; tail.releasing = true; tail.release = nullptr;
        tail.fadeStep = 1.f / float(rate_ * .005);
        stolen_.fetch_add(1, std::memory_order_relaxed);
    }
    auto& v = voices_[index]; v = {};
    v.sample = &organ_->samples[pipe.attack];
    v.release = pipe.release < 0 ? nullptr : &organ_->samples[size_t(pipe.release)];
    v.pitchRatio = pipe.pitchRatio; v.releaseFadeMs = pipe.releaseFadeMs;
    v.step = v.sample->rate / rate_ * v.pitchRatio; v.gain = pipe.gain; v.releaseStart = pipe.releaseStart;
    v.stop = uint8_t(stop); v.note = note; v.division = organ_->stops[stop].division; v.age = ++age_;
}
void Engine::release(Voice& v) noexcept {
    if (v.releasing) return;
    v.releasing = true;
    if (v.release) {
        v.previous = v.sample; v.previousPosition = v.position; v.previousStep = v.step;
        v.sample = v.release; v.position = v.releaseStart; v.step = v.sample->rate / rate_ * v.pitchRatio;
        v.blendLeft = v.blendTotal = std::max(1u,uint32_t(rate_ * v.releaseFadeMs / 1000));
    } else v.fadeStep = 1.f / float(rate_ * .08);
}
void Engine::refresh(uint8_t note) noexcept {
    if (!organ_) return;
    std::array<bool, Divisions> down{};
    for (size_t d = 0; d < Divisions; ++d) down[d] = computerHeld_[d][note];
    for (size_t i = 0; i < MaxRoutes; ++i) {
        const auto& r = config_.routes[i];
        if (!r.enabled) continue;
        int physical = int(note) - r.targetLow + r.low;
        if (physical >= r.low && physical <= r.high && held_[i][size_t(physical)]) down[r.division] = true;
    }
    for (size_t s = 0; s < organ_->stops.size(); ++s) {
        bool gate = down[organ_->stops[s].division] && ((stops_[s / 64] >> (s % 64)) & 1);
        if (gates_[s][note] == gate) continue;
        gates_[s][note] = gate;
        if (gate) for (const auto& p : organ_->stops[s].notes[note]) start(s, note, p);
        else for (size_t i = 0; i < count_; ++i) {
            auto& v = voices_[active_[i]];
            if (v.stop == s && v.note == note) release(v);
        }
    }
}
void Engine::apply(const Event& e) noexcept {
    if (e.type == EventType::Panic) { silence(); return; }
    if (e.type == EventType::ComputerKey) {
        if (e.a < 128 && e.b < Divisions) { computerHeld_[e.b][e.a] = e.value > 0; refresh(e.a); }
        return;
    }
    if (e.type == EventType::Master) { if (std::isfinite(e.value)) masterTarget_ = std::clamp(e.value, 0.f, 1.f); return; }
    if (e.type == EventType::DivisionVolume) {
        if (e.a < Divisions && std::isfinite(e.value)) divisionVolumeTarget_[e.a] = std::clamp(e.value, 0.f, 1.f);
        return;
    }
    if (e.type == EventType::Expression) {
        if (std::isfinite(e.value)) {
            auto d = config_.expression.division;
            expressionTarget_[d < 0 ? Divisions : size_t(d)] = std::clamp(e.value, 0.f, 1.f);
            reportedExpression_.store(std::clamp(e.value, 0.f, 1.f), std::memory_order_relaxed);
        }
        return;
    }
    if (e.type == EventType::Stops) { stops_ = e.stops; for (unsigned n = 0; n < 128; ++n) refresh(uint8_t(n)); return; }
    if (e.a > 127 || e.b > 127) return;
    auto ch = e.status & 0xf, kind = e.status & 0xf0;
    if (kind == 0xb0) {
        const auto& x = config_.expression;
        if ((!x.source || x.source == e.source) && (x.channel < 0 || ch == x.channel) && e.a == x.controller) {
            expressionTarget_[x.division < 0 ? Divisions : size_t(x.division)] = float(e.b) / 127.f;
            reportedExpression_.store(float(e.b)/127.f, std::memory_order_relaxed);
        }
        if (e.a == 120 || e.a == 123) {
            for (size_t i = 0; i < MaxRoutes; ++i) {
                const auto& r = config_.routes[i];
                if (r.enabled && r.channel == ch && (!r.source || r.source == e.source)) held_[i].fill(false);
            }
            if (e.a == 120) silence();
            else for (unsigned n = 0; n < 128; ++n) refresh(uint8_t(n));
        }
        return;
    }
    if (kind != 0x80 && kind != 0x90) return;
    bool down = kind == 0x90 && e.b != 0;
    for (size_t i = 0; i < MaxRoutes; ++i) {
        const auto& r = config_.routes[i];
        if (!r.enabled || ch != r.channel || (r.source && r.source != e.source) || e.a < r.low || e.a > r.high) continue;
        held_[i][e.a] = down;
        refresh(uint8_t(e.a - r.low + r.targetLow));
    }
}
static bool readSample(const Sample* s, double& pos, double step, bool loop, float& l, float& r) noexcept {
    if (!s) return false;
    const auto end = loop && s->looping() ? s->loopEnd : s->frames();
    if (pos >= end) {
        if (loop && s->looping()) pos = s->loopStart + std::fmod(pos - s->loopStart, s->loopEnd - s->loopStart);
        else return false;
    }
    auto frame = size_t(pos), next = frame + 1;
    if (next >= end) next = loop && s->looping() ? s->loopStart : frame;
    float f = float(pos - frame);
    l = (s->pcm[frame * 2] + f * (float(s->pcm[next * 2]) - s->pcm[frame * 2])) / 32768.f;
    r = (s->pcm[frame * 2 + 1] + f * (float(s->pcm[next * 2 + 1]) - s->pcm[frame * 2 + 1])) / 32768.f;
    pos += step;
    return true;
}
bool Engine::read(Voice& v, float& l, float& r) noexcept {
    if (!v.sample || v.fade <= 0) return false;
    // A fading sustain must keep looping; an explicit release always plays to its end.
    if (!readSample(v.sample, v.position, v.step, !v.releasing || v.fadeStep > 0, l, r)) return false;
    if (v.blendLeft) {
        float a = 0, b = 0;
        readSample(v.previous, v.previousPosition, v.previousStep, true, a, b);
        float mix = 1.f - float(v.blendLeft) / v.blendTotal;
        l = a + mix * (l - a); r = b + mix * (r - b); --v.blendLeft;
    }
    l *= v.gain * v.fade; r *= v.gain * v.fade;
    v.fade -= v.fadeStep;
    return true;
}
void Engine::render(float* left, float* right, size_t frames) noexcept {
    if (!left || !right) return;
    std::fill_n(left, frames, 0.f); std::fill_n(right, frames, 0.f);
    Event e;
    if (overflow_.exchange(false, std::memory_order_acq_rel)) {
        epoch_.fetch_add(1, std::memory_order_acq_rel);
        // Lost note-offs must never leave sounding pipes. Discard the bounded backlog.
        for (size_t i = 0; i < 4096 && queue_.pop(e); ++i) {}
        silence();
        return;
    }
    for (size_t i = 0; i < 512 && queue_.pop(e); ++i)
        if (e.epoch == epoch_.load(std::memory_order_relaxed)) apply(e);
    const float smoothing = float(1.0 - std::exp(-1.0 / (rate_ * .02)));
    uint32_t clipped = 0;
    for (size_t f = 0; f < frames; ++f) {
        for (size_t d = 0; d < expression_.size(); ++d) expression_[d] += smoothing * (expressionTarget_[d] - expression_[d]);
        for (size_t d = 0; d < Divisions; ++d) divisionVolume_[d] += smoothing * (divisionVolumeTarget_[d] - divisionVolume_[d]);
        master_ += smoothing * (masterTarget_ - master_);
        float l = 0, r = 0;
        for (size_t i = 0; i < count_;) {
            auto index = active_[i]; auto& v = voices_[index]; float a = 0, b = 0;
            if (!read(v, a, b)) { free_[freeCount_++] = index; active_[i] = active_[--count_]; continue; }
            float ex = expression_[v.division] * divisionVolume_[v.division]; l += a * ex; r += b * ex; ++i;
        }
        for (auto& v : tails_) if (v.sample) {
            float a = 0, b = 0;
            if (read(v, a, b)) { float gain = expression_[v.division] * divisionVolume_[v.division]; l += a * gain; r += b * gain; }
            else v.sample = nullptr;
        }
        float gain = master_ * expression_[Divisions]; l *= gain; r *= gain;
        if (std::abs(l) > 1 || std::abs(r) > 1) ++clipped;
        left[f] = std::clamp(l, -1.f, 1.f); right[f] = std::clamp(r, -1.f, 1.f);
    }
    clipped_.fetch_add(clipped, std::memory_order_relaxed);
    reportedVoices_.store(uint32_t(count_), std::memory_order_relaxed);
}
void addLowerPedalStops(Organ& organ) {
    const size_t originalCount = organ.stops.size();
    std::vector<Stop> additions;
    for (size_t i=0; i<originalCount; ++i) {
        const auto& source = organ.stops[i]; if (source.division != 0) continue;
        const std::string id = "quietorgan:pedal-lower:" + source.id;
        if (std::any_of(organ.stops.begin(),organ.stops.end(),[&](const Stop& s){return s.id == id;})) continue;
        Stop copy = source; copy.id = id; copy.name = "Lower: " + source.name; copy.division = 2;
        additions.push_back(std::move(copy));
    }
    if (originalCount + additions.size() > MaxStops) throw std::runtime_error("Too many stops to add lower-keyboard pedal sounds");
    for (auto& stop : additions) organ.stops.push_back(std::move(stop));
}
Organ makeDemoOrgan() {
    Organ bank; bank.id = "quiet-organ-demo-v1"; bank.name = "Practice organ (generated tones)";
    const char* names[] = {"Lower · Principal 8′", "Lower · Flute 4′", "Upper · Gedackt 8′", "Pedal · Subbass 16′"};
    for (int s = 0; s < 4; ++s) {
        Stop stop; stop.id = "demo-" + std::to_string(s); stop.name = names[s]; stop.division = s < 2 ? 0 : s - 1;
        for (int n = 36; n <= (s == 3 ? 67 : 96); ++n) {
            Sample sample;
            double frequency = 440 * std::pow(2., (n - 69 + (s == 1 ? 12 : s == 3 ? -12 : 0)) / 12.);
            auto period = uint32_t(std::round(sample.rate / frequency * 8));
            sample.loopStart = period; sample.loopEnd = period * 2;
            sample.pcm.resize(sample.loopEnd * 2);
            for (uint32_t f = 0; f < sample.loopEnd; ++f) {
                double phase = 2 * 3.141592653589793 * 8 * f / period;
                double envelope = std::min(1., double(f) / (sample.rate * .012));
                double tone = std::sin(phase) + (s == 0 ? .2 * std::sin(2 * phase) : .04 * std::sin(3 * phase));
                auto value = int16_t(tone * envelope * 6500);
                sample.pcm[f * 2] = sample.pcm[f * 2 + 1] = value;
            }
            stop.notes[n].push_back({uint32_t(bank.samples.size()), -1, 1}); bank.samples.push_back(std::move(sample));
        }
        bank.stops.push_back(std::move(stop));
    }
    addLowerPedalStops(bank);
    return bank;
}
} // namespace qo
