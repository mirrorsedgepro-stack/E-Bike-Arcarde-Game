// ebike/feedback/audio_synth.hpp — procedural audio DSP for the e-bike.
//
// Threads:
//   physics thread : set_state(telemetry, input) every tick (also set_config,
//                    set_surface_feel). Maps telemetry -> a small block of
//                    synthesis parameters and publishes it lock-free.
//   game thread    : set_siren(...), set_master_gain(...) (plain atomics).
//   audio thread   : render(out, frames, sample_rate). No locks, no
//                    allocation, no syscalls; parameters are smoothed and
//                    ramped per sample so there is no zipper noise.
// One writer per entry point; set_state and render may run concurrently.
//
// Output: interleaved stereo float in [-1, 1] (soft-clip limiter), written
// (not mixed) into `out`. Godot: a PackedVector2Array's memory is exactly this
// layout when real_t is float (the default build).
#pragma once
#include <atomic>
#include <cstdint>

#include <ebike/api.hpp>
#include <ebike/feedback/surface_feel.hpp>

namespace ebike::feedback {

struct SynthConfig {
    // Motor: electrical frequency = motor_rpm * pole_pairs / 60.
    int    pole_pairs = 4;          // mid-drive PMSM ~4-5; direct hub motors ~20-28
    bool   mid_drive = true;        // adds gear/chain mesh whine + louder chain slap
    double gear_mesh_order = 14;    // teeth on the motor pinion: mesh Hz = rpm/60 * order
    double pwm_carrier_hz = 8000;   // inverter switching partial
    // Normalisation references (see from_spec()).
    double ref_motor_torque = 60;   // N m
    double ref_power_kw = 6;
    double ref_motor_rpm = 6000;
    double ref_wheel_load = 650;    // N
    // Mix
    float master_gain = 0.8f;
    float motor_gain = 1.0f;
    float tyre_gain = 1.0f;
    float wind_gain = 1.0f;
    float fx_gain = 1.0f;           // chain slap, thunks, scrape, squeal, crash

    // pole_pairs is NOT part of BikeSpec: from_spec picks 4 (mid-drive) or 23 (hub).
    static SynthConfig from_spec(const BikeSpec& spec);
};

enum class SirenMode : uint8_t { Off = 0, Wail, Yelp, HiLo };

class AudioSynth {
public:
    static constexpr int kMaxSirens = 4;
    static constexpr int kBlock = 32;   // internal control-rate block (frames)

    explicit AudioSynth(const SynthConfig& cfg = {});

    // ---- physics thread
    void set_config(const SynthConfig& cfg) { cfg_ = cfg; }
    const SynthConfig& config() const { return cfg_; }
    void set_surface_feel(const SurfaceFeelTable& t) { feel_ = t; }
    void set_state(const BikeTelemetry& t, const BikeInput& in);

    // ---- game thread (any ONE thread)
    // index 0..kMaxSirens-1. gain 0..1 is the final loudness (do distance
    // attenuation in the caller; there is no doppler). pan -1 = left .. +1 = right.
    void set_siren(int index, SirenMode mode, float gain, float pan);
    void set_master_gain(float g) { master_.store(g, std::memory_order_relaxed); }

    // ---- audio thread
    // Writes frames*2 floats. sample_rate may change between calls (filters
    // are re-tuned). Real-time safe.
    void render(float* interleaved_stereo, int frames, int sample_rate);

    // Not real-time safe: call only while render() is not running.
    void reset();

private:
    enum Param : int {
        P_MOTOR_F = 0, P_MOTOR_A, P_BRIGHT, P_REGEN, P_MESH_F, P_MESH_A, P_PWM_F, P_PWM_A,
        P_ROLL_G, P_ROLL_F, P_ROLL_Q, P_GRAN_RATE, P_GRAN_G, P_HISS_G,
        P_SCRUB_G, P_SQUEAL_G, P_SQUEAL_F, P_WIND_G, P_WIND_F,
        P_SCRAPE_G, P_BSQ_G, P_MASTER, P_COUNT
    };
    enum Event : int { E_CHAIN = 0, E_BOTTOM, E_LANDING, E_CRASH, E_COUNT };
    struct Snapshot {
        float    p[P_COUNT];
        float    ev_mag[E_COUNT];
        uint32_t ev_count[E_COUNT];
    };
    static constexpr int kSnapWords = sizeof(Snapshot) / sizeof(uint32_t);

    struct Svf {   // TPT state-variable filter
        float ic1 = 0, ic2 = 0, a1 = 0, a2 = 0, a3 = 0, k = 1;
        void set(float freq, float q, float sr);
        inline void tick(float v0, float& lp, float& bp) {
            const float v3 = v0 - ic2;
            const float v1 = a1 * ic1 + a2 * v3;
            const float v2 = ic2 + a2 * ic1 + a3 * v3;
            ic1 = 2.f * v1 - ic1;
            ic2 = 2.f * v2 - ic2;
            lp = v2;
            bp = v1 * k;   // unity peak gain band-pass
        }
    };
    struct SirenVoice {
        float phase = 0, lfo = 0, gain = 0, pan_l = 0.707f, pan_r = 0.707f;
    };

    void publish(const Snapshot& s);
    bool fetch(Snapshot& s) const;
    void retune(float sr);
    void trigger_events(const Snapshot& s);

    // ---- producer (physics thread) state
    SynthConfig      cfg_;
    SurfaceFeelTable feel_;
    Snapshot         prod_{};
    bool   chain_armed_ = true;
    bool   throttle_on_ = false;
    bool   prev_bottomed_[2] = {false, false};
    bool   prev_crashed_ = false;
    double prev_landing_impact_ = 0;

    // ---- lock-free handoff (seqlock over atomic words: no data race, no lock)
    std::atomic<uint32_t> seq_{0};
    std::atomic<uint32_t> words_[kSnapWords];
    std::atomic<uint32_t> siren_[kMaxSirens];   // packed mode|gain|pan
    std::atomic<float>    master_{1.0f};

    // ---- consumer (audio thread) state
    Snapshot snap_{};
    uint32_t seen_ev_[E_COUNT] = {0, 0, 0, 0};
    float    cur_[P_COUNT] = {};
    float    sr_ = 0;
    uint32_t rng_ = 0x1234567u;
    // oscillators
    float ph_motor_ = 0, ph_sub_ = 0, ph_mesh_ = 0, ph_pwm_ = 0, ph_scrape_ = 0;
    // filters
    Svf   f_roll_, f_grain_, f_scrub_, f_squeal_, f_wind_l_, f_wind_r_, f_scrape_, f_bsq_, f_chain_, f_crash_;
    float hiss_lp_ = 0, gust_ = 0, gust_target_ = 0, mesh_wobble_ = 0;
    int   gust_count_ = 0;
    float grain_env_ = 0;
    // one-shots
    float chain_env_ = 0, chain_mag_ = 0;
    float thump_env_ = 0, thump_ph_ = 0, thump_mag_ = 0;
    float thunk_env_ = 0, thunk_ph_ = 0, thunk_mag_ = 0, click_env_ = 0;
    float crash_env_ = 0, crash_mag_ = 0;
    SirenVoice sv_[kMaxSirens];
};

}  // namespace ebike::feedback
