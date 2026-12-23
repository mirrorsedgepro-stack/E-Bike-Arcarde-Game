// ebike_audio_demo — renders the scripted 12 s ride to a 16-bit stereo WAV so a
// human can audition the procedural audio, and prints haptics stats for the
// same ride.   usage: ebike_audio_demo [out.wav] [sample_rate]
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <vector>

#include <ebike/feedback/audio_synth.hpp>
#include <ebike/feedback/haptics.hpp>

#include "demo_ride.hpp"

#ifndef EBIKE_DEMO_DEFAULT_WAV
#define EBIKE_DEMO_DEFAULT_WAV "ebike_audio_demo.wav"
#endif

using namespace ebike;
using namespace ebike::feedback;

static void put_u32(std::FILE* f, uint32_t v) { uint8_t b[4] = {uint8_t(v), uint8_t(v >> 8), uint8_t(v >> 16), uint8_t(v >> 24)}; std::fwrite(b, 1, 4, f); }
static void put_u16(std::FILE* f, uint16_t v) { uint8_t b[2] = {uint8_t(v), uint8_t(v >> 8)}; std::fwrite(b, 1, 2, f); }

int main(int argc, char** argv) {
    const char* path = argc > 1 ? argv[1] : EBIKE_DEMO_DEFAULT_WAV;
    const int   sr = argc > 2 ? std::atoi(argv[2]) : 48000;
    if (sr < 8000 || sr > 192000) { std::fprintf(stderr, "bad sample rate\n"); return 2; }

    const int    tick_hz = 240;                 // physics rate
    const double dt = 1.0 / tick_hz;
    const int    frames_per_tick = sr / tick_hz;
    const int    ticks = static_cast<int>(demo::kRideSeconds * tick_hz);

    AudioSynth   synth;
    HapticsMixer mixer;
    std::vector<float>   block(static_cast<size_t>(frames_per_tick) * 2);
    std::vector<int16_t> pcm;
    pcm.reserve(static_cast<size_t>(ticks) * frames_per_tick * 2);

    float  peak = 0;
    double sumsq = 0;
    float  max_low = 0, max_high = 0;
    int    r2_vib = 0, l2_vib = 0;
    BikeTelemetry tel;
    BikeInput     in;
    for (int k = 0; k < ticks; ++k) {
        const double t = k * dt;
        demo::ride(t, tel, in);
        // a police unit passes left -> right near the end
        if (t > 9.8 && t < 11.9) {
            const float u = static_cast<float>((t - 9.8) / 2.1);
            synth.set_siren(0, u < 0.5f ? SirenMode::Wail : SirenMode::Yelp, 0.35f * std::sin(u * 3.14159f), u * 2.f - 1.f);
        } else {
            synth.set_siren(0, SirenMode::Off, 0, 0);
        }
        synth.set_state(tel, in);
        const HapticsFrame& hf = mixer.update(tel, in, dt);
        max_low = std::max(max_low, hf.low_rumble);
        max_high = std::max(max_high, hf.high_rumble);
        r2_vib += hf.right_trigger.mode == TriggerEffect::Mode::Vibration;
        l2_vib += hf.left_trigger.mode == TriggerEffect::Mode::Vibration;

        synth.render(block.data(), frames_per_tick, sr);
        for (float s : block) {
            peak = std::max(peak, std::fabs(s));
            sumsq += static_cast<double>(s) * s;
            pcm.push_back(static_cast<int16_t>(std::lround(std::clamp(s, -1.f, 1.f) * 32767.f)));
        }
    }

    std::FILE* f = std::fopen(path, "wb");
    if (!f) { std::perror(path); return 1; }
    const uint32_t data_bytes = static_cast<uint32_t>(pcm.size() * 2);
    std::fwrite("RIFF", 1, 4, f); put_u32(f, 36 + data_bytes); std::fwrite("WAVE", 1, 4, f);
    std::fwrite("fmt ", 1, 4, f); put_u32(f, 16); put_u16(f, 1); put_u16(f, 2);
    put_u32(f, static_cast<uint32_t>(sr)); put_u32(f, static_cast<uint32_t>(sr) * 4); put_u16(f, 4); put_u16(f, 16);
    std::fwrite("data", 1, 4, f); put_u32(f, data_bytes);
    for (int16_t s : pcm) put_u16(f, static_cast<uint16_t>(s));
    const bool ok = std::fclose(f) == 0;

    std::printf("wrote %s  (%.1f s, %d Hz stereo, 16-bit)\n", path, demo::kRideSeconds, sr);
    std::printf("audio  : peak %.3f  rms %.3f\n", peak, std::sqrt(sumsq / std::max<size_t>(pcm.size(), 1)));
    std::printf("haptics: max low %.2f  max high %.2f  R2-vibration ticks %d  L2-vibration ticks %d\n",
                max_low, max_high, r2_vib, l2_vib);
    return ok ? 0 : 1;
}
