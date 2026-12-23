// ebike/feedback/haptics.hpp — device-independent haptics mapping.
//
// HapticsMixer turns BikeTelemetry (+BikeInput) into a HapticsFrame once per
// physics tick. The frame is then sent to whatever is plugged in:
//   * DualSense  -> DualSenseDevice::submit(frame)        (dualsense.hpp)
//   * Xbox       -> to_xbox(frame) -> Input.start_joy_vibration (Godot) and,
//                   optionally, ITriggerRumbleBackend    (trigger_rumble.hpp)
//
// Pure C++20, no Godot, no I/O, no allocation, fully deterministic
// (same call sequence -> bit-identical frames). Not thread-safe: call from
// one thread (the physics thread).
#pragma once
#include <algorithm>
#include <cstdint>

#include <ebike/api.hpp>
#include <ebike/feedback/surface_feel.hpp>

namespace ebike::feedback {

// Adaptive-trigger state, normalised so it is independent of the DualSense
// wire encoding (see dualsense.hpp: encode_trigger()).
struct TriggerEffect {
    enum class Mode : uint8_t {
        Off = 0,    // no resistance
        Feedback,   // constant resistance from `start` to the end of travel
        Weapon,     // resistance between `start` and `end`, then it "snaps" free
        Vibration,  // trigger buzzes at `frequency_hz` from `start` onward
    };
    Mode  mode = Mode::Off;
    float start = 0;         // 0..1 trigger travel where the effect begins
    float end = 0;           // 0..1 (Weapon only) where the resistance releases
    float strength = 0;      // 0..1 resistance (Feedback/Weapon) or amplitude (Vibration)
    float frequency_hz = 0;  // Vibration only, 1..255 Hz

    static TriggerEffect off() { return {}; }
    static TriggerEffect feedback(float start, float strength) {
        return {Mode::Feedback, start, 0.f, strength, 0.f};
    }
    static TriggerEffect weapon(float start, float end, float strength) {
        return {Mode::Weapon, start, end, strength, 0.f};
    }
    static TriggerEffect vibration(float start, float amplitude, float frequency_hz) {
        return {Mode::Vibration, start, 0.f, amplitude, frequency_hz};
    }
    bool operator==(const TriggerEffect&) const = default;
};

struct HapticsFrame {
    float low_rumble = 0;            // 0..1 heavy / low-frequency body motor (left)
    float high_rumble = 0;           // 0..1 light / high-frequency body motor (right)
    float trigger_rumble_left = 0;   // 0..1 Xbox impulse trigger LT (front lock-up)
    float trigger_rumble_right = 0;  // 0..1 Xbox impulse trigger RT (wheelspin)
    TriggerEffect left_trigger;      // DualSense L2 (front brake)
    TriggerEffect right_trigger;     // DualSense R2 (throttle)
    bool operator==(const HapticsFrame&) const = default;
};

// Xbox mapping of the same frame: dual body motors + impulse triggers.
struct XboxRumble {
    float low = 0, high = 0;                    // -> Input.start_joy_vibration(weak=high, strong=low)
    float left_trigger = 0, right_trigger = 0;  // -> ITriggerRumbleBackend::rumble_triggers
};
XboxRumble to_xbox(const HapticsFrame& f);

struct HapticsConfig {
    // Normalisation references (derive them from the BikeSpec with from_spec()).
    double ref_motor_torque = 60;   // N m at the motor shaft = "full torque"
    double ref_power_kw = 6;        // kW = "full power"
    double ref_motor_rpm = 6000;    // rpm = top of the rev range
    double ref_wheel_load = 650;    // N static load of one wheel
    // Master gains (user options menu).
    float rumble_gain = 1.0f;       // scales low/high/trigger rumble
    float trigger_gain = 1.0f;      // scales adaptive-trigger strength
    float texture_gain = 1.0f;      // scales surface texture only
    float hum_gain = 1.0f;          // scales the continuous motor hum only
    float ambient_floor = 0.0f;     // subtracted from texture + hum, so faint constant buzz is silence
    // Thresholds
    double wheelspin_slip = 0.15;   // rear slip_ratio where the R2 buzz starts
    double wheelspin_slip_full = 0.80;
    double lock_slip = -0.30;       // slip_ratio below this counts as lock-up
    double crash_silence_after = 0.6;  // s: after the crash hit everything goes quiet

    static HapticsConfig from_spec(const BikeSpec& spec);
};

class HapticsMixer {
public:
    explicit HapticsMixer(const HapticsConfig& cfg = {});

    void set_config(const HapticsConfig& cfg) { cfg_ = cfg; }
    const HapticsConfig& config() const { return cfg_; }
    void set_surface_feel(const SurfaceFeelTable& t) { feel_ = t; }

    // Clears all envelopes/smoothers (call on respawn / scene change).
    void reset();

    // Advance by dt seconds (the physics tick, e.g. 1/120 or 1/240 s) and
    // return the frame for this tick. Every float in the result is in 0..1
    // (frequency_hz in 0..255).
    const HapticsFrame& update(const BikeTelemetry& t, const BikeInput& in, double dt);

    const HapticsFrame& frame() const { return frame_; }

    // Debug/inspection of the internal envelopes (all 0..1).
    float wheelspin_level() const { return wheelspin_; }
    float front_lock_level() const { return front_lock_; }
    float landing_level() const { return landing_env_; }
    float kerb_level() const { return kerb_env_; }
    float event_level() const { return std::max(pulse_low_, pulse_high_); }

    // --- game-side events (things the bike telemetry does not carry) --------
    // One-shot hit on the body motors, e.g. the landing verdict of the stunt
    // layer (stomped = short and crisp, sketchy = long and heavy) or a rail
    // kink. Strengths 0..1, `seconds` = time to decay to ~37 %. The strongest
    // pending pulse wins; pulses do not add up.
    void pulse(float low, float high, double seconds);
    // Continuous layer while a grind is held: `level` 0..1 (0 = off, scale it
    // with speed), `roughness` 0..1 (0 = waxed steel: a smooth light hum,
    // 1 = raw concrete: a coarse heavy grate). Call every tick or on change.
    void set_grind(float level, float roughness);

private:
    HapticsConfig    cfg_;
    SurfaceFeelTable feel_;
    HapticsFrame     frame_;
    // smoothed continuous layers
    float low_s_ = 0, high_s_ = 0;
    float r2_strength_ = 0;
    float wheelspin_ = 0, front_lock_ = 0, rear_lock_ = 0, scrape_ = 0;
    // one-shot envelopes
    float landing_env_ = 0, bottom_env_ = 0, crash_env_ = 0;
    float kerb_env_ = 0, kerb_buzz_ = 0;
    int   prev_kerb_strikes_ = -1;
    float pulse_low_ = 0, pulse_high_ = 0;
    double pulse_tau_ = 0.1;
    float grind_level_ = 0, grind_rough_ = 0, grind_s_ = 0;
    // edge detectors
    double prev_landing_impact_ = 0;
    bool   prev_bottomed_[2] = {false, false};
    bool   prev_crashed_ = false;
    bool   prev_airborne_ = false;
    double crash_time_ = 0;
    // deterministic pattern state
    double distance_ = 0;   // m travelled (drives spatial texture noise)
    double time_ = 0;       // s
    uint32_t tick_ = 0;
};

}  // namespace ebike::feedback
