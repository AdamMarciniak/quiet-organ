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
    if (!std::isfinite(config.reverb) || config.reverb < 0 || config.reverb > 1)
        throw std::runtime_error("Invalid reverb level");
    for (float volume : config.divisionVolumes)
        if (!std::isfinite(volume) || volume < 0 || volume > 1) throw std::runtime_error("Invalid keyboard volume");
    for (const auto& volume : config.couplerVolumes)
        if (!std::isfinite(volume.level) || volume.level < 0 || volume.level > 1) throw std::runtime_error("Invalid coupler volume");
    for (const auto& r : config.routes) if (r.enabled &&
        (r.channel > 15 || r.high > 127 || r.low > r.high || r.division >= Divisions ||
         int(r.targetLow) + r.high - r.low > 127)) throw std::runtime_error("Invalid MIDI mapping");
    if (config.expression.channel < -1 || config.expression.channel > 15 ||
        config.expression.controller > 127 || config.expression.division < -1 ||
        config.expression.division >= int(Divisions)) throw std::runtime_error("Invalid expression mapping");
    if (organ) {
        if (organ->stops.size() > MaxStops) throw std::runtime_error("Too many stops");
        for (const auto& sample : organ->samples) {
            if (organ->onDemand && sample.pcm.empty()) continue;
            if (sample.frames() < 2 || sample.pcm.size() % 2 || sample.rate < 8000 || sample.rate > 384000 ||
                (sample.loopEnd && !sample.looping())) throw std::runtime_error("Invalid sample");
        }
        for (size_t i = 0; i < organ->stops.size(); ++i) {
            const auto& stop = organ->stops[i];
            const bool enabled = (stops[i / 64] >> (i % 64)) & 1;
            if (stop.division >= Divisions) throw std::runtime_error("Invalid stop division");
            for (const auto* ranks : {&stop.notes, &stop.tremNotes}) {
              const bool required = enabled && (ranks == &stop.notes || config.sound.recordedTrem);
              for (const auto& pipes : *ranks) {
                if (pipes.size() > 16) throw std::runtime_error("At most 16 layers per pipe");
                for (const auto& p : pipes) {
                    if (p.attack >= organ->samples.size() || p.release < -1 ||
                        p.release >= int(organ->samples.size()) || !std::isfinite(p.gain) || p.gain < 0 || p.gain > 8 || !std::isfinite(p.pitchRatio) || p.pitchRatio < .25 || p.pitchRatio > 4 ||
                        !std::isfinite(p.releaseFadeMs) || p.releaseFadeMs < 0 || p.releaseFadeMs > 1000)
                        throw std::runtime_error("Invalid pipe");
                    for (const auto& layer : p.releases)
                        if (layer.sample >= organ->samples.size() || (required && organ->samples[layer.sample].pcm.empty()))
                            throw std::runtime_error("Invalid release layer");
                    if (required && organ->samples[p.attack].pcm.empty())
                        throw std::runtime_error("Enabled stop has an unloaded attack sample");
                    if (p.release >= 0) {
                        const auto& release = organ->samples[size_t(p.release)];
                        if ((!release.pcm.empty() || required) && p.releaseStart >= release.frames())
                            throw std::runtime_error("Invalid or unloaded release sample");
                    }
                }
            }
          }
        }
    }
    epoch_.fetch_add(1, std::memory_order_acq_rel);
    Event ignored; for (size_t i = 0; i < 4096 && queue_.pop(ignored); ++i) {}
    overflow_.store(false);
    organ_ = organ; config_ = config; rate_ = sampleRate; stops_ = stops;
    for (size_t i = 0; i < MaxStops; ++i) updateRank(i);
    pressure_.fill(0); speed_.fill(1); amplitude_.fill(1);
    phase_ = 0; swellL_ = swellR_ = 0;
    toneCoeff_ = float(1 - std::exp(-6.2831853 * 1500 / rate_));
    const auto frames = [sampleRate](double ms) { return size_t(std::lround(sampleRate*ms/1000)); };
    constexpr double delaysMs[] = {43.7,51.1,57.7,63.1,69.7,76.3,83.9,91.1};
    for (size_t i=0; i<reverbDelays_.size(); ++i) {
        reverbDelays_[i].data.resize(frames(delaysMs[i]));
        // Per-line attenuation for 3.8 s bass decay and 1.65 s treble decay.
        lowFeedback_[i] = float(std::pow(.001,delaysMs[i]/3800));
        highFeedback_[i] = float(std::pow(.001,delaysMs[i]/1650));
    }
    constexpr double reflectionMs[] = {23,31,43,54,69,81};
    for (size_t i=0; i<reflectionFrames_.size(); ++i) reflectionFrames_[i] = frames(reflectionMs[i]);
    for (auto& line : reflectionHistory_) line.data.resize(reflectionFrames_.back());
    constexpr double diffuserMs[] = {5.3,11.7,7.9,13.1};
    for (size_t i=0; i<diffusers_.size(); ++i) diffusers_[i].data.resize(frames(diffuserMs[i]));
    reverbMix_ = config.reverb;
    reverbDamping_ = float(1-std::exp(-2*M_PI*2200/rate_));
    divisionVolume_ = divisionVolumeTarget_ = config.divisionVolumes;
    for (size_t d = 0; d < coupledVolume_.size(); ++d)
        coupledVolume_[d] = config.couplerVolumes[d].enabled ? config.couplerVolumes[d].level : divisionVolume_[d];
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
void Engine::clearReverb() noexcept {
    for (auto& line : reflectionHistory_) line.reset();
    for (auto& line : reverbDelays_) line.reset();
    for (auto& line : diffusers_) line.reset();
    filtered_.fill(0);
}
void Engine::mixReverb(float& left, float& right, float smoothing) noexcept {
    reverbMix_ += smoothing * (config_.reverb - reverbMix_);
    if (config_.reverb == 0 && reverbMix_ < .00001f) {
        reverbMix_ = 0; clearReverb(); return;
    }
    auto& lh = reflectionHistory_[0]; auto& rh = reflectionHistory_[1];
    const auto& t = reflectionFrames_;
    float earlyL = .34f*lh.tap(t[0]) + .22f*rh.tap(t[2]) - .15f*lh.tap(t[4]);
    float earlyR = .32f*rh.tap(t[1]) + .24f*lh.tap(t[3]) - .16f*rh.tap(t[5]);
    float feedL = diffusers_[1].diffuse(diffusers_[0].diffuse(lh.tap(t[0]) + .4f*earlyR));
    float feedR = diffusers_[3].diffuse(diffusers_[2].diffuse(rh.tap(t[1]) + .4f*earlyL));
    lh.write(left); rh.write(right);

    std::array<float,8> taps, feedback;
    for (size_t i=0; i<taps.size(); ++i) {
        taps[i] = reverbDelays_[i].tap(reverbDelays_[i].data.size());
        filtered_[i] += reverbDamping_*(taps[i]-filtered_[i]);
        if (std::abs(filtered_[i]) < 1e-20f) filtered_[i] = 0;
        feedback[i] = highFeedback_[i]*taps[i] + (lowFeedback_[i]-highFeedback_[i])*filtered_[i];
    }
    // Normalized Hadamard feedback scatters each return into all eight paths.
    for (size_t stride=1; stride<feedback.size(); stride*=2)
        for (size_t base=0; base<feedback.size(); base+=2*stride)
            for (size_t j=base; j<base+stride; ++j) {
                float a = feedback[j], b = feedback[j+stride];
                feedback[j] = a+b; feedback[j+stride] = a-b;
            }
    constexpr float normalize = .35355339f;
    const float inputs[] = {feedL,feedR,-feedL,-feedR,feedR,-feedL,-feedR,feedL};
    for (size_t i=0; i<taps.size(); ++i) {
        float sample = normalize*feedback[i] + .24f*inputs[i];
        reverbDelays_[i].write(std::abs(sample)<1e-20f ? 0 : sample);
    }
    float lateL = normalize*(taps[0]+taps[1]-taps[2]+taps[3]-taps[4]+taps[5]+taps[6]-taps[7]);
    float lateR = normalize*(taps[0]-taps[1]+taps[2]+taps[3]+taps[4]+taps[5]-taps[6]-taps[7]);
    left += reverbMix_*(earlyL+lateL-.18f*left);
    right += reverbMix_*(earlyR+lateR-.18f*right);
}
void Engine::silence() noexcept {
    clearReverb();
    count_ = 0; freeCount_ = config_.voiceLimit;
    for (size_t i = 0; i < freeCount_; ++i) free_[i] = uint16_t(i);
    for (auto& h : held_) h.fill(false);
    for (auto& h : computerHeld_) h.fill(false);
    for (auto& g : gates_) g.fill(Gate::Closed);
    for (auto& heads : heldVoiceHeads_) heads.fill(NoVoice);
    for (auto& t : tails_) t.sample = nullptr;
    reportedVoices_.store(0, std::memory_order_relaxed);
}
void Engine::start(size_t stop, uint8_t note, const Pipe& pipe, bool recorded) noexcept {
    const auto* attack = &organ_->samples[pipe.attack];
    const auto* release = pipe.release < 0 ? nullptr : &organ_->samples[size_t(pipe.release)];
    if (organ_->onDemand && (attack->pcm.empty() || (release && release->pcm.empty()))) return;
    uint16_t index;
    if (freeCount_) { index = free_[--freeCount_]; active_[count_++] = index; }
    else {
        index = active_[0];
        for (size_t i = 1; i < count_; ++i) {
            auto candidate = active_[i];
            const auto &a = voices_[candidate], &b = voices_[index];
            if ((a.releasing && !b.releasing) || (a.releasing == b.releasing && a.age < b.age)) index = candidate;
        }
        unlinkHeldVoice(index);
        // A separate fixed tail pool avoids a discontinuity on ordinary voice stealing.
        auto& tail = tails_[tailCursor_++ % tails_.size()];
        tail = voices_[index]; tail.releasing = true; tail.release = nullptr;
        tail.fadeStep = 1.f / float(rate_ * .005);
        stolen_.fetch_add(1, std::memory_order_relaxed);
    }
    auto& v = voices_[index]; v = {};
    v.began = frameClock_; v.pipe = &pipe;
    v.sample = attack; v.recordedTrem = recorded;
    v.release = release;
    v.pitchRatio = pipe.pitchRatio; v.releaseFadeMs = pipe.releaseFadeMs;
    v.step = v.sample->rate / rate_ * v.pitchRatio; v.gain = pipe.gain; v.releaseStart = pipe.releaseStart;
    v.stop = uint8_t(stop); v.note = note; v.division = organ_->stops[stop].division; v.age = ++age_;
    v.coupled = gates_[stop][note] == Gate::Coupled;
    v.coupledBlend = v.coupled ? 1.f : 0.f;
    auto& head = heldVoiceHeads_[stop][note];
    v.nextHeld = head;
    head = index;
}
void Engine::unlinkHeldVoice(uint16_t index) noexcept {
    auto& voice = voices_[index];
    if (voice.releasing) return;
    auto* link = &heldVoiceHeads_[voice.stop][voice.note];
    while (*link != index) link = &voices_[*link].nextHeld;
    *link = voice.nextHeld;
    voice.nextHeld = NoVoice;
}
void Engine::release(Voice& v) noexcept {
    if (v.releasing) return;
    v.releasing = true;
    if (config_.sound.adaptiveRelease && v.pipe) {
        double ms = (frameClock_ - v.began) * 1000.0 / rate_;
        if (v.pipe->releases.empty()) {
            // A short note excites less room reverberation. Blend this attenuation
            // into the recorded tail during the existing release crossfade.
            v.releaseLevel = float(.35 + .65 * (1 - std::exp(-ms / 160)));
        } else for (const auto& layer : v.pipe->releases) {
            if (ms <= layer.maxMs) {
                v.release = &organ_->samples[layer.sample];
                v.releaseStart = 0; v.releaseFadeMs = layer.fadeMs;
                break;
            }
        }
    }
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
    // Index by sounding division. Both routes read the keys held on the playing division.
    const std::array<bool, Divisions> coupled{
        down[2] && (config_.couplers & GreatToPedal),
        down[0] && (config_.couplers & SwellToGreat)
    };
    for (size_t s = 0; s < organ_->stops.size(); ++s) {
        const auto& stop = organ_->stops[s];
        Gate gate = Gate::Closed;
        if ((stops_[s / 64] >> (s % 64)) & 1) {
            if (down[stop.division]) gate = Gate::Direct;
            else if (coupled[stop.division]) gate = Gate::Coupled;
        }
        Gate previous = gates_[s][note];
        if (previous == gate) continue;
        gates_[s][note] = gate;
        if (previous == Gate::Closed) {
            bool recorded = config_.sound.recordedTrem && !stop.tremNotes[note].empty();
            const auto& pipes = recorded ? stop.tremNotes[note] : stop.notes[note];
            for (const auto& p : pipes) start(s, note, p, recorded);
        } else if (gate == Gate::Closed) {
            auto& head = heldVoiceHeads_[s][note];
            while (head != NoVoice) {
                auto& voice = voices_[head];
                head = voice.nextHeld;
                voice.nextHeld = NoVoice;
                release(voice);
            }
        } else {
            // The stop's own keyboard takes precedence while it holds the same note.
            for (auto i = heldVoiceHeads_[s][note]; i != NoVoice; i = voices_[i].nextHeld)
                voices_[i].coupled = gate == Gate::Coupled;
        }
    }
}
void Engine::updateRank(size_t i) {
    rankGain_[i] = std::pow(10.f, config_.sound.levelDb[i] / 20.f);
    rankBright_[i] = std::pow(10.f, config_.sound.brightness[i] / 20.f) - 1;
}
void Engine::apply(const Event& e) noexcept {
    if (e.type == EventType::Sound) {
        if (!std::isfinite(e.value)) return;
        auto& sound = config_.sound;
        switch (e.a) {
            case 0: sound.adaptiveRelease = e.value != 0; break;
            case 1: sound.wind = std::clamp(e.value, 0.f, 1.f); break;
            case 2: sound.tremDepth = std::clamp(e.value, 0.f, 1.f); break;
            case 3: sound.tremRate = std::clamp(e.value, 2.f, 9.f); break;
            case 7: sound.recordedTrem = e.value != 0; break;
            case 4: sound.swell = e.value != 0; break;
            case 5: case 6:
                if (e.b < MaxStops) {
                    (e.a == 5 ? sound.levelDb : sound.brightness)[e.b] = std::clamp(e.value, -12.f, 12.f);
                    updateRank(e.b);
                }
                break;
        }
        return;
    }
    if (e.type == EventType::Panic) { silence(); return; }
    if (e.type == EventType::ComputerKey) {
        if (e.a < 128 && e.b < Divisions) { computerHeld_[e.b][e.a] = e.value > 0; refresh(e.a); }
        return;
    }
    if (e.type == EventType::Reverb) {
        if (std::isfinite(e.value)) config_.reverb = std::clamp(e.value,0.f,1.f);
        return;
    }
    if (e.type == EventType::Master) { if (std::isfinite(e.value)) masterTarget_ = std::clamp(e.value, 0.f, 1.f); return; }
    if (e.type == EventType::DivisionVolume) {
        if (e.a < Divisions && std::isfinite(e.value)) divisionVolumeTarget_[e.a] = std::clamp(e.value, 0.f, 1.f);
        return;
    }
    if (e.type == EventType::CouplerVolume) {
        if (e.a < config_.couplerVolumes.size() && std::isfinite(e.value))
            config_.couplerVolumes[e.a] = {e.b != 0, std::clamp(e.value, 0.f, 1.f)};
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
    if (e.type == EventType::Stops) { stops_ = e.stops; config_.couplers = e.couplers; for (unsigned n = 0; n < 128; ++n) refresh(uint8_t(n)); return; }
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
double Engine::playbackStep(const Voice& v) const noexcept {
    float speed = v.recordedTrem ? 1 - .005f * pressure_[v.division] : speed_[v.division];
    return v.step * speed;
}

// End a span exactly where the old frame-by-frame mixer would remove a voice.
// Repeating the final few cursor/fade increments preserves their rounding at the boundary.
size_t Engine::playableFrames(const Voice& v, size_t limit) const noexcept {
    if (v.fadeStep > 0 && v.fade <= (limit + 1) * v.fadeStep) {
        float fade = v.fade;
        size_t n = 0;
        while (n < limit && fade > 0) { fade -= v.fadeStep; ++n; }
        limit = n;
    }
    if ((!v.releasing || v.fadeStep > 0) && v.sample->looping()) return limit;
    const double end = v.sample->frames(), step = playbackStep(v);
    // One source frame of margin covers accumulated rounding in a 32-frame span.
    if (v.position + step * limit + 1 < end) return limit;
    double position = v.position;
    size_t n = 0;
    while (n < limit && position < end) { position += step; ++n; }
    return n;
}

size_t Engine::mixVoice(Voice& v, Stereo* bus, const float* levels, size_t frames) noexcept {
    const double step = playbackStep(v);
    const float amplitude = v.recordedTrem ? 1 - .09f * pressure_[v.division] : amplitude_[v.division];
    const float brightness = rankBright_[v.stop];
    const float rankGain = rankGain_[v.stop];
    // Sustains and the long portion of a recorded release have constant gain within a span.
    if (!v.blendLeft && !v.fadeStep && brightness == 0) {
        const float gain = v.gain * v.fade * rankGain * amplitude;
        for (size_t i = 0; i < frames; ++i) {
            float l, r;
            if (!readSample(v.sample, v.position, step, !v.releasing, l, r)) return i;
            if (v.releasing) { l *= v.releaseLevel; r *= v.releaseLevel; }
            bus[i].left += (l * gain) * levels[i];
            bus[i].right += (r * gain) * levels[i];
        }
        return frames;
    }
    for (size_t i = 0; i < frames; ++i) {
        float l, r;
        if (v.fade <= 0 || !readSample(v.sample, v.position, step, !v.releasing || v.fadeStep > 0, l, r))
            return i;
        if (v.releasing) { l *= v.releaseLevel; r *= v.releaseLevel; }
        if (v.blendLeft) {
            float a = 0, b = 0;
            readSample(v.previous, v.previousPosition, v.previousStep, true, a, b);
            float mix = 1.f - float(v.blendLeft) / v.blendTotal;
            l = a + mix * (l - a); r = b + mix * (r - b); --v.blendLeft;
        }
        if (brightness != 0) {
            v.lowL += toneCoeff_ * (l - v.lowL); v.lowR += toneCoeff_ * (r - v.lowR);
            l += brightness * (l - v.lowL); r += brightness * (r - v.lowR);
        }
        float gain = v.gain * v.fade * rankGain * amplitude;
        bus[i].left += (l * gain) * levels[i];
        bus[i].right += (r * gain) * levels[i];
        v.fade -= v.fadeStep;
    }
    return frames;
}
void Engine::render(float* left, float* right, size_t frames) noexcept {
    renderedInputTime_ = 0;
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
        if (e.epoch == epoch_.load(std::memory_order_relaxed)) {
            auto previousAge = age_;
            apply(e);
            if (e.inputHostTime && age_ != previousAge) renderedInputTime_ = e.inputHostTime;
        }
    const float smoothing = float(1.0 - std::exp(-1.0 / (rate_ * .02)));
    const float handoverStep = float(1.0 / (rate_ * .005));
    const auto& sound = config_.sound;
    std::array<float, Divisions> demand{};
    if (sound.wind > 0) for (size_t i = 0; i < count_; ++i) {
        const auto& v = voices_[active_[i]];
        if (!v.releasing) demand[v.division] += v.note < 48 ? 1.6f : 1.f;
    }
    for (auto& d : demand) d = sound.wind * d / (24 + d);
    float blockPeak = 0;
    uint32_t clipped = 0;
    for (size_t offset = 0; offset < frames;) {
        const size_t phaseFrame = frameClock_ % ModulationFrames;
        if (phaseFrame == 0) {
            phase_ += ModulationFrames * sound.tremRate / rate_; phase_ -= std::floor(phase_);
            float trem = !sound.recordedTrem && sound.tremDepth > 0 ? sound.tremDepth * std::sin(6.2831853 * phase_) : 0;
            for (size_t d = 0; d < Divisions; ++d) {
                float response = float(ModulationFrames / (rate_ * (demand[d] > pressure_[d] ? .08 : .24)));
                pressure_[d] += response * (demand[d] - pressure_[d]);
                speed_[d] = 1 - .005f * pressure_[d] + (d == 1 ? .004f * trem : 0);
                amplitude_[d] = 1 - .09f * pressure_[d] + (d == 1 ? .13f * trem : 0);
            }
        }
        size_t span = std::min(frames - offset, ModulationFrames - phaseFrame);
        for (size_t i = 0; i < count_;) {
            const uint16_t index = active_[i];
            const size_t playable = playableFrames(voices_[index], span);
            if (playable == 0) {
                unlinkHeldVoice(index);
                free_[freeCount_++] = index;
                active_[i] = active_[--count_];
            } else {
                span = playable;
                ++i;
            }
        }
        std::array<Stereo, ModulationFrames> main{}, upper{};
        std::array<std::array<float, ModulationFrames>, Divisions> levels;
        std::array<std::array<float, ModulationFrames>, 2> coupledLevels;
        for (size_t d = 0; d < Divisions; ++d) {
            const float coupledTarget = d < coupledLevels.size() && config_.couplerVolumes[d].enabled
                ? config_.couplerVolumes[d].level : divisionVolumeTarget_[d];
            for (size_t i = 0; i < span; ++i) {
                expression_[d] += smoothing * (expressionTarget_[d] - expression_[d]);
                divisionVolume_[d] += smoothing * (divisionVolumeTarget_[d] - divisionVolume_[d]);
                levels[d][i] = expression_[d] * divisionVolume_[d];
                if (d < coupledLevels.size()) {
                    coupledVolume_[d] += smoothing * (coupledTarget - coupledVolume_[d]);
                    coupledLevels[d][i] = expression_[d] * coupledVolume_[d];
                }
            }
        }
        auto mix = [&](Voice& v) {
            auto& bus = sound.swell && v.division == 1 ? upper : main;
            const auto& direct = levels[v.division];
            const float target = v.coupled ? 1.f : 0.f;
            if (v.coupledBlend == target)
                return mixVoice(v, bus.data(), v.coupled ? coupledLevels[v.division].data() : direct.data(), span);
            // Crossfade the level only when a held pipe changes hands. Its sample keeps playing.
            std::array<float, ModulationFrames> blended;
            for (size_t i = 0; i < span; ++i) {
                v.coupledBlend = std::clamp(v.coupledBlend + (v.coupled ? handoverStep : -handoverStep), 0.f, 1.f);
                blended[i] = direct[i] + v.coupledBlend * (coupledLevels[v.division][i] - direct[i]);
            }
            return mixVoice(v, bus.data(), blended.data(), span);
        };
        for (size_t i = 0; i < count_; ++i) mix(voices_[active_[i]]);
        for (auto& tail : tails_)
            if (tail.sample && mix(tail) < span) tail.sample = nullptr;

        for (size_t i = 0; i < span; ++i) {
            float l = main[i].left, r = main[i].right;
            expression_[Divisions] += smoothing * (expressionTarget_[Divisions] - expression_[Divisions]);
            master_ += smoothing * (masterTarget_ - master_);
            if (sound.swell) {
                float open = expression_[Divisions];
                float coeff = .035f + .965f * open * open;
                swellL_ += coeff * (upper[i].left - swellL_); swellR_ += coeff * (upper[i].right - swellR_);
                l += swellL_ * (.15f + .85f * open); r += swellR_ * (.15f + .85f * open);
            }
            if (config_.reverb > 0 || reverbMix_ > 0) mixReverb(l,r,smoothing);
            float gain = master_ * (sound.swell ? 1.f : expression_[Divisions]); l *= gain; r *= gain;
            float peak = std::max(std::abs(l),std::abs(r));
            blockPeak = std::max(blockPeak,peak);
            if (peak > 1) ++clipped;
            left[offset + i] = std::clamp(l, -1.f, 1.f); right[offset + i] = std::clamp(r, -1.f, 1.f);
        }
        frameClock_ += span;
        offset += span;
    }
    float previous = outputPeak_.load(std::memory_order_relaxed);
    while (blockPeak > previous && !outputPeak_.compare_exchange_weak(previous,blockPeak,std::memory_order_relaxed)) {}
    clipped_.fetch_add(clipped, std::memory_order_relaxed);
    reportedVoices_.store(uint32_t(count_), std::memory_order_relaxed);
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
    return bank;
}
} // namespace qo
