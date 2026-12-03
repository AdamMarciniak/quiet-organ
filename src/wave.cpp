#include "engine.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <fstream>
#include <limits>
#include <stdexcept>

namespace qo {
static uint16_t u16(const uint8_t* b) { return uint16_t(b[0]) | uint16_t(b[1]) << 8; }
static uint32_t u32(const uint8_t* b) { return uint32_t(u16(b)) | uint32_t(u16(b + 2)) << 16; }
Sample loadWave(const std::string& path, size_t maximumPCMBytes) {
    std::ifstream file(path, std::ios::binary);
    auto fail = [&](const char* what) -> void { throw std::runtime_error(path + ": " + what); };
    if (!file) fail("Cannot open WAV");
    file.seekg(0, std::ios::end); auto length = file.tellg(); file.seekg(0);
    uint8_t head[12];
    if (!file.read(reinterpret_cast<char*>(head), 12) || std::memcmp(head, "RIFF", 4) || std::memcmp(head + 8, "WAVE", 4))
        fail("Expected a RIFF/WAVE file");
    uint64_t end = uint64_t(u32(head + 4)) + 8;
    if (end < 12 || end > uint64_t(length)) fail("Truncated RIFF container");
    uint16_t format = 0, channels = 0, bits = 0, alignment = 0;
    uint32_t rate = 0, dataSize = 0, loopStart = 0, loopEnd = 0;
    uint64_t dataOffset = 0;
    bool haveFormat = false, haveData = false;
    for (uint64_t offset = 12; offset + 8 <= end;) {
        file.seekg(std::streamoff(offset)); uint8_t chunk[8];
        if (!file.read(reinterpret_cast<char*>(chunk), 8)) fail("Truncated chunk header");
        uint32_t size = u32(chunk + 4); uint64_t next = offset + 8 + size + (size & 1);
        if (next > end) fail("Chunk extends outside RIFF container");
        if (!std::memcmp(chunk, "fmt ", 4)) {
            if (size < 16 || haveFormat) fail("Missing or duplicate WAV format");
            uint8_t fmt[40]{};
            if (!file.read(reinterpret_cast<char*>(fmt), std::min(size, uint32_t(40)))) fail("Truncated format");
            format = u16(fmt); channels = u16(fmt + 2); rate = u32(fmt + 4); alignment = u16(fmt + 12); bits = u16(fmt + 14);
            if (format == 0xfffe) {
                const uint8_t guidTail[] = {0,0,0,0,0x10,0,0x80,0,0,0xaa,0,0x38,0x9b,0x71};
                if (size < 40 || u16(fmt + 16) < 22 || std::memcmp(fmt + 26, guidTail, 14) ||
                    (u16(fmt + 18) != 0 && u16(fmt + 18) != bits)) fail("Unsupported extensible WAV format");
                format = u16(fmt + 24);
            }
            haveFormat = true;
        } else if (!std::memcmp(chunk, "data", 4)) {
            if (haveData) fail("Multiple data chunks are unsupported");
            dataSize = size; dataOffset = offset + 8; haveData = true;
        } else if (!std::memcmp(chunk, "smpl", 4)) {
            if (size < 36) fail("Truncated sampler metadata");
            uint8_t sampler[60]{};
            if (!file.read(reinterpret_cast<char*>(sampler), std::min(size, uint32_t(60)))) fail("Truncated sampler metadata");
            auto loops = u32(sampler + 28);
            if (loops) {
                if (size < 60 || uint64_t(36) + uint64_t(loops) * 24 > size) fail("Truncated loop metadata");
                if (u32(sampler + 40) != 0 || u32(sampler + 52) != 0 || u32(sampler + 56) != 0)
                    fail("Only infinite forward integer-frame loops are supported");
                loopStart = u32(sampler + 44);
                if (u32(sampler + 48) == UINT32_MAX) fail("Loop end overflow");
                loopEnd = u32(sampler + 48) + 1;
            }
        }
        offset = next;
    }
    if (!haveData || !haveFormat || (channels != 1 && channels != 2) || rate < 8000 || rate > 384000 ||
        !((format == 1 && (bits == 16 || bits == 24 || bits == 32)) || (format == 3 && bits == 32)) ||
        alignment != channels * bits / 8 || dataSize % alignment) fail("Unsupported PCM layout");
    size_t frames = dataSize / alignment;
    if (frames < 2 || frames > maximumPCMBytes / 4) fail("Empty sample or sample memory budget exceeded");
    if (loopEnd && (loopEnd > frames || loopEnd <= loopStart)) fail("Invalid loop range");
    Sample sample; sample.rate = rate; sample.loopStart = loopStart; sample.loopEnd = loopEnd;
    sample.pcm.resize(frames * 2);
    file.clear(); file.seekg(std::streamoff(dataOffset));
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    if (format == 1 && bits == 16 && channels == 2) {
        if (!file.read(reinterpret_cast<char*>(sample.pcm.data()), dataSize)) fail("Truncated audio");
        return sample;
    }
#endif
    // Convert in small chunks. Peak import memory is PCM storage plus this bounded buffer.
    std::array<uint8_t, 32768> buffer{};
    size_t done = 0;
    while (done < frames) {
        size_t count = std::min(frames - done, buffer.size() / alignment);
        if (!file.read(reinterpret_cast<char*>(buffer.data()), count * alignment)) fail("Truncated audio");
        for (size_t f = 0; f < count; ++f) for (unsigned c = 0; c < 2; ++c) {
            const uint8_t* p = buffer.data() + f * alignment + std::min(c, unsigned(channels - 1)) * (bits / 8);
            int32_t value = 0;
            if (format == 3) {
                uint32_t raw = u32(p); float v; std::memcpy(&v, &raw, 4);
                if (!std::isfinite(v)) fail("Non-finite float sample");
                value = int32_t(std::lround(std::clamp(v, -1.f, 1.f) * 32767));
            } else if (bits == 16) value = int16_t(u16(p));
            else if (bits == 24) value = int16_t(u16(p + 1));
            else value = int16_t(u16(p + 2));
            sample.pcm[(done + f) * 2 + c] = int16_t(value);
        }
        done += count;
    }
    return sample;
}
} // namespace qo
