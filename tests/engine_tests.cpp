#include "engine.hpp"
#include <algorithm>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <memory>
#include <thread>

static std::atomic<size_t> allocations{0};
#if !__has_feature(address_sanitizer) && !__has_feature(thread_sanitizer)
void* operator new(std::size_t n) { allocations.fetch_add(1); if (void* p = std::malloc(n ? n : 1)) return p; throw std::bad_alloc(); }
void* operator new[](std::size_t n) { return ::operator new(n); }
void operator delete(void* p) noexcept { std::free(p); }
void operator delete[](void* p) noexcept { std::free(p); }
#endif

using namespace qo;
static Event midi(uint8_t status, uint8_t a, uint8_t b = 100, int32_t source = 7) {
    Event e; e.type = EventType::Midi; e.status = status; e.a = a; e.b = b; e.source = source; return e;
}
static Configuration config() {
    Configuration c; c.routes[0] = {7, 0, 36, 96, 36, 0, true}; return c;
}
static Organ organ(bool explicitRelease = false) {
    Organ o; o.id = "test"; o.name = "Test";
    Sample s; s.pcm.resize(200 * 2, 8192); s.loopStart = 20; s.loopEnd = 200; o.samples.push_back(s);
    if (explicitRelease) { s.loopEnd = 0; s.pcm.assign(480 * 2, 4096); o.samples.push_back(s); }
    Stop stop; stop.id = "a"; stop.division = 0;
    for (auto& n : stop.notes) n.push_back({0, explicitRelease ? 1 : -1, 1});
    o.stops.push_back(stop); return o;
}
static std::array<float, 512> left{}, right{};
static void render(Engine& engine, unsigned blocks = 1) { while (blocks--) engine.render(left.data(), right.data(), left.size()); }
static void tests() {
    auto bank = organ(); auto e = std::make_unique<Engine>(); auto c = config();
    e->configure(&bank, c, 48000, {1, 0}, .5f);
    e->push(midi(0x91, 60)); render(*e); assert(e->activeVoices() == 0);
    e->push(midi(0x90, 60, 100, 8)); render(*e); assert(e->activeVoices() == 0);
    e->push(midi(0x90, 60)); size_t before = allocations.load(); render(*e);
    assert(allocations.load() == before); assert(e->activeVoices() == 1); assert(left[100] > .1);
    e->push(midi(0x90, 60)); render(*e); assert(e->activeVoices() == 1); // duplicate note-on is idempotent
    e->push(midi(0x90, 60, 0)); render(*e, 12); assert(e->activeVoices() == 0);

    // A registration change starts pipes for already-held keys, and releases disabled stops.
    Event stops; stops.type = EventType::Stops;
    e->push(stops); e->push(midi(0x90, 61)); render(*e); assert(e->activeVoices() == 0);
    stops.stops[0] = 1; e->push(stops); render(*e); assert(e->activeVoices() == 1);
    stops.stops[0] = 0; e->push(stops); render(*e, 12); assert(e->activeVoices() == 0);

    // Overlapping routes must retain a note until both physical keys are released.
    c.routes[1] = {8, 1, 36, 96, 36, 0, true}; e->configure(&bank, c, 44100, {1, 0}, .5f);
    e->push(midi(0x90, 60)); e->push(midi(0x91, 60, 100, 8)); render(*e); assert(e->activeVoices() == 1);
    e->push(midi(0x80, 60)); render(*e, 12); assert(e->activeVoices() == 1);
    e->push(midi(0x81, 60, 0, 8)); render(*e, 12); assert(e->activeVoices() == 0);

    // Computer notes bypass learned MIDI routes, but share gates safely with MIDI.
    c = config(); e->configure(&bank,c,48000,{1,0},.5f);
    Event key; key.type = EventType::ComputerKey; key.a = 60; key.b = 0; key.value = 1;
    e->push(key); render(*e); assert(e->activeVoices() == 1);
    e->push(key); render(*e); assert(e->activeVoices() == 1);
    e->push(midi(0x90,60)); key.value = 0; e->push(key); render(*e,12); assert(e->activeVoices() == 1);
    e->push(midi(0x80,60)); render(*e,12); assert(e->activeVoices() == 0);
    key.b = 1; key.value = 1; e->push(key); render(*e); assert(e->activeVoices() == 0);
    key.b = 0; e->push(key); render(*e); assert(e->activeVoices() == 1);
    e->push(Event{}); render(*e); assert(e->activeVoices() == 0);

    // Endpoint/channel/range calibration maps contiguous semitones, not stretched pitches.
    Calibration learning; Route r;
    assert(!learning.capture(123, 4, 48, 1, 36, r));
    assert(!learning.capture(124, 4, 96, 1, 36, r));
    assert(!learning.capture(123, 4, 40, 1, 36, r));
    assert(learning.capture(123, 4, 108, 1, 36, r));
    assert(r.low == 48 && r.high == 108 && r.targetLow == 36 && r.source == 123 && r.channel == 4);
    c = config(); c.routes[0] = r; c.routes[0].division = 0;
    e->configure(&bank, c, 48000, {1, 0}, .5f); e->push(midi(0x94, 48, 80, 123)); render(*e); assert(e->activeVoices() == 1);
    e->push(midi(0xb4, 123, 0, 123)); render(*e, 12); assert(e->activeVoices() == 0);

    // Explicit release samples terminate even when their source contains a loop.
    auto releaseBank = organ(true); c = config(); e->configure(&releaseBank, c, 48000, {1, 0}, .5f);
    e->push(midi(0x90, 60)); render(*e); e->push(midi(0x80, 60)); render(*e, 3); assert(e->activeVoices() == 0);

    // Embedded release begins at its cue, without replaying the attack or loop.
    auto embedded = organ(); embedded.samples[0].pcm.resize(4000 * 2, -8192);
    embedded.stops[0].notes[60][0] = {0, 0, 1, 3000};
    e->configure(&embedded, c, 48000, {1,0}, .5f);
    e->push(midi(0x90,60)); render(*e); assert(left.back() > 0);
    e->push(midi(0x80,60)); render(*e); assert(left.back() < 0);
    render(*e,2); assert(e->activeVoices() == 0);
    embedded.stops[0].notes[60][0].releaseStart = 4000;
    bool invalidCue = false;
    try { e->configure(&embedded,c,48000,{1,0},.5f); } catch (...) { invalidCue = true; }
    assert(invalidCue);

    // Expression is smoothed and retained while an audio device is rebuilt.
    e->configure(&bank, c, 48000, {1, 0}, .5f); e->push(midi(0x90, 60)); render(*e);
    float loud = left.back(); e->push(midi(0xb0, 11, 0)); render(*e); assert(left[0] > left.back());
    render(*e, 50); assert(left.back() < loud * .001);
    e->configure(&bank, c, 48000, {1, 0}, .5f); e->push(midi(0x90, 60)); render(*e); assert(left.back() < .001);
    e->push(midi(0xb0, 11, 127)); render(*e, 50);

    // Overflow cannot strand held notes. Render never allocates, including voice stealing.
    for (int i = 0; i < 5000; ++i) e->push(midi(0x90, 60));
    render(*e); assert(e->droppedEvents() > 0); assert(e->activeVoices() == 0);
    c.voiceLimit = 4; e->configure(&bank, c, 48000, {1, 0}, .5f);
    for (uint8_t n = 36; n < 60; ++n) e->push(midi(0x90, n));
    before = allocations.load(); render(*e); assert(allocations.load() == before);
    assert(e->activeVoices() == 4 && e->stolenVoices() >= 20);
    e->push(Event{}); render(*e); assert(e->activeVoices() == 0 && left.back() == 0);
    for (int cycle = 0; cycle < 1000; ++cycle) {
        e->configure(&bank, c, cycle % 2 ? 44100 : 48000, {1, 0}, .3f);
        render(*e); assert(e->activeVoices() == 0);
        e->push(midi(0x90, 60)); render(*e); assert(e->activeVoices() == 1);
    }

    MidiParser parser; std::vector<Event> parsed;
    uint8_t bytes[] = {0x90, 60, 0xf8, 100, 61, 0, 0xf0, 1, 2, 0xf7, 63, 100, 0xb2, 11, 99, 0xc0, 4};
    for (auto byte : bytes) parser.feed(&byte, 1, [&](auto status, auto a, auto b) { parsed.push_back(midi(status, a, b)); });
    assert(parsed.size() == 4 && parsed[1].a == 61 && parsed[1].b == 0 && parsed[2].status == 0xb2);

    std::vector<OutputDevice> devices{{10,"built-in",true,true,48000},{20,"usb",false,true,48000}};
    assert(chooseOutput(devices, "usb") == 20);
    devices[1].alive = false; assert(chooseOutput(devices, "usb") == 10);
    devices[1] = {99,"usb",false,true,44100}; assert(chooseOutput(devices, "usb") == 99);
    devices[0].alive = devices[1].alive = false; assert(chooseOutput(devices, "usb") == 0);
    bool threw = false; c.routes[0].high = 255;
    try { e->configure(&bank, c, 48000, {1, 0}, .1); } catch (...) { threw = true; } assert(threw);
}
static void queueTest() {
    auto queue = std::make_unique<EventQueue<1024>>();
    constexpr size_t each = 10000, writers = 4;
    std::array<std::thread, writers> threads;
    for (size_t w = 0; w < writers; ++w) threads[w] = std::thread([&, w] {
        for (size_t i = 0; i < each; ++i) { Event e; e.source = int32_t(w); e.value = float(i); while (!queue->push(e)) std::this_thread::yield(); }
    });
    std::array<size_t, writers> expected{};
    for (size_t got = 0; got < each * writers;) {
        Event e; if (!queue->pop(e)) { std::this_thread::yield(); continue; }
        assert(e.source >= 0 && e.source < int(writers)); assert(e.value == expected[e.source]++); ++got;
    }
    for (auto& thread : threads) thread.join();
}
static void divisionVolumeTest() {
    auto bank = organ();
    bank.stops.resize(3, bank.stops[0]);
    auto c = config();
    for (unsigned d = 0; d < 3; ++d) {
        bank.stops[d].division = uint8_t(d);
        c.routes[d] = {7,uint8_t(d),36,96,36,uint8_t(d),true};
    }
    auto e = std::make_unique<Engine>();
    e->configure(&bank,c,48000,{7,0},.5);
    // Equal constant samples make division isolation and gain multiplication exact.
    for (unsigned d = 0; d < 3; ++d) e->push(midi(uint8_t(0x90+d),60));
    render(*e); assert(std::abs(left.back()-.375f) < .00001f);
    Event volume; volume.type = EventType::DivisionVolume; volume.a = 1; volume.value = 0;
    e->push(volume); auto before = allocations.load(); render(*e);
    assert(allocations.load() == before); assert(left.front() > left.back());
    render(*e,50); assert(std::abs(left.back()-.25f) < .00001f);
    volume.a = 0; volume.value = .5; e->push(volume);
    volume.a = 2; volume.value = .25; e->push(volume);
    render(*e,50); assert(std::abs(left.back()-.09375f) < .00001f);
    // Global expression multiplies the three independently set volumes.
    e->push(midi(0xb0,11,0)); render(*e,50); assert(left.back() < .00001f);
    e->push(midi(0xb0,11,127)); render(*e,50);
    c.divisionVolumes = {.5f,0,.25f,1};
    e->configure(&bank,c,44100,{7,0},.5);
    for (unsigned d = 0; d < 3; ++d) e->push(midi(uint8_t(0x90+d),60));
    render(*e); assert(std::abs(left.back()-.09375f) < .00001f);
    // Invalid commands cannot index outside the volume array.
    volume.a = 255; volume.value = .9; e->push(volume); render(*e);
    assert(std::abs(left.back()-.09375f) < .00001f);
}
static void waveTest(const std::string& path) {
    std::vector<uint8_t> wav;
    auto word = [&](uint32_t n, unsigned bytes) { for (unsigned i = 0; i < bytes; ++i) wav.push_back(uint8_t(n >> (i * 8))); };
    auto tag = [&](const char* s) { for (int i = 0; i < 4; ++i) wav.push_back(s[i]); };
    tag("RIFF"); word(0,4); tag("WAVE"); tag("fmt "); word(16,4); word(1,2); word(1,2); word(48000,4); word(144000,4); word(3,2); word(24,2);
    tag("data"); word(6,4); word(0x7fffff,3); word(0x800000,3);
    tag("smpl"); word(60,4); for (int i = 0; i < 7; ++i) word(0,4); word(1,4); word(0,4);
    word(0,4); word(0,4); word(0,4); word(1,4); word(0,4); word(0,4);
    uint32_t size = uint32_t(wav.size()) - 8; for (int i = 0; i < 4; ++i) wav[4+i] = uint8_t(size >> (8*i));
    auto write = [&] { std::ofstream f(path, std::ios::binary); f.write(reinterpret_cast<char*>(wav.data()), wav.size()); };
    write(); auto s = loadWave(path, 8);
    assert(s.frames() == 2 && s.pcm[0] == 32767 && s.pcm[1] == 32767 && s.pcm[2] == -32768 && s.loopEnd == 2);
    bool threw = false; try { loadWave(path, 4); } catch (...) { threw = true; } assert(threw);
    wav.resize(wav.size() - 3); write(); threw = false; try { loadWave(path, 8); } catch (...) { threw = true; } assert(threw);
    std::remove(path.c_str());
}
static void pedalBorrowTest() {
    auto bank=organ(); size_t sampleCount=bank.samples.size(); addLowerPedalStops(bank);
    assert(bank.stops.size()==2 && bank.samples.size()==sampleCount);
    addLowerPedalStops(bank); assert(bank.stops.size()==2);
    assert(bank.stops[1].division==2 && bank.stops[1].notes[60][0].attack==0);
    auto c=config(); c.routes[1]={7,2,36,67,36,2,true};
    auto e=std::make_unique<Engine>(); e->configure(&bank,c,48000,{2,0},.5f);
    e->push(midi(0x90,60)); render(*e); assert(e->activeVoices()==0);
    e->push(midi(0x92,60)); render(*e); assert(e->activeVoices()==1);
    Event stops; stops.type=EventType::Stops; stops.stops[0]=3; e->push(stops); render(*e); assert(e->activeVoices()==2);
    e->push(midi(0x80,60)); render(*e,12); assert(e->activeVoices()==1);
    e->push(midi(0x82,60)); render(*e,12); assert(e->activeVoices()==0);
    c.divisionVolumes[2]=0; e->configure(&bank,c,48000,{2,0},.5f);
    e->push(midi(0x92,60)); render(*e); assert(e->activeVoices()==1 && left.back()==0);
}
static void tuningTest() {
    auto bank = organ(); auto e = std::make_unique<Engine>(); auto c = config();
    auto& sample = bank.samples[0]; sample.pcm.resize(2000);
    for (int f=0;f<1000;f++) sample.pcm[f*2] = sample.pcm[f*2+1] = int16_t(f*16);
    sample.loopStart=100;sample.loopEnd=900;
    bank.stops[0].notes[60][0] = {0,0,1,500,2,100};
    e->configure(&bank,c,48000,{1,0},1);e->push(midi(0x90,60));e->render(left.data(),right.data(),10);
    assert(std::abs(left[1]-32.f/32768)<.000001);
    e->push(midi(0x80,60));render(*e,20);assert(e->activeVoices()==0);
    bank.stops[0].notes[60][0].pitchRatio = 0;
    bool failed=false;try{e->configure(&bank,c,48000,{1,0},1);}catch(...){failed=true;}assert(failed);
}
static void benchmark() {
    auto bank = organ(); bank.stops.resize(8, bank.stops[0]);
    auto c = config(); c.routes[0].low = 0; c.routes[0].high = 127; c.routes[0].targetLow = 0;
    auto e = std::make_unique<Engine>(); e->configure(&bank, c, 48000, {255, 0}, .01f);
    for (unsigned n = 0; n < 128; ++n) e->push(midi(0x90, uint8_t(n)));
    render(*e); assert(e->activeVoices() == 1024);
    std::vector<double> times; times.reserve(500);
    for (int i = 0; i < 500; ++i) {
        auto start = std::chrono::steady_clock::now(); render(*e);
        times.push_back(std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count());
    }
    std::sort(times.begin(), times.end());
    std::cout << "1024 voices / 512 frames / 48kHz: median " << times[250] << " ms, p99 " << times[495]
              << " ms; callback budget 10.667 ms. This is the build machine, NOT the 2013 Mac.\n";
}
int main(int argc, char** argv) {
    tests(); pedalBorrowTest(); tuningTest(); divisionVolumeTest(); queueTest(); waveTest(argc > 1 ? argv[1] : "/tmp/quiet-organ-test.wav");
    std::cout << "PASS: routing, calibration, registrations, release, expression, overflow, voice limits,\n"
                 "independent division volumes, 1000 audio rebuilds, MIDI parser, device fallback, concurrent queue, WAV bounds, RT allocations.\n";
    if (argc > 2) benchmark();
}
