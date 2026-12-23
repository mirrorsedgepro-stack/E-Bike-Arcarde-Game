#include <ebike/feedback/haptics.hpp>

#include <algorithm>
#include <cmath>

namespace ebike::feedback {
namespace {

constexpr double kTwoPi = 6.283185307179586;

inline float clamp01(double v) {
    if (!(v > 0.0)) return 0.f;   // also maps NaN -> 0
    return v < 1.0 ? static_cast<float>(v) : 1.f;
}
inline double smoothstep(double a, double b, double x) {
    double t = std::clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}
inline uint32_t hash32(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x;
}
inline float hash01(uint32_t x) { return static_cast<float>(hash32(x) >> 8) * (1.0f / 16777216.0f); }
// 1-D value noise in 0..1, deterministic.
inline float value_noise(double x) {
    double fl = std::floor(x);
    auto   i = static_cast<uint32_t>(static_cast<int64_t>(fl));
    auto   f = static_cast<float>(x - fl);
    float  a = hash01(i), b = hash01(i + 1);
    float  u = f * f * (3.f - 2.f * f);
    return a + (b - a) * u;
}
// One-pole follower with separate attack / release time constants.
inline float follow(float cur, float target, double dt, double tau_up, double tau_down) {
    double tau = target > cur ? tau_up : tau_down;
    double k = tau > 0 ? 1.0 - std::exp(-dt / tau) : 1.0;
    float  v = cur + static_cast<float>((target - cur) * k);
    return (target == 0.f && v < 1e-3f) ? 0.f : v;   // settle exactly at rest
}
inline float decay(float env, double dt, double tau) {
    env *= static_cast<float>(std::exp(-dt / tau));
    return env < 1e-4f ? 0.f : env;
}
inline bool finite(double v) { return std::isfinite(v); }

}  // namespace

XboxRumble to_xbox(const HapticsFrame& f) {
    return {f.low_rumble, f.high_rumble, f.trigger_rumble_left, f.trigger_rumble_right};
}

HapticsConfig HapticsConfig::from_spec(const BikeSpec& spec) {
    HapticsConfig c;
    const auto& p = spec.power;
    if (p.motor_kv > 0) {
        double kt = 60.0 / (kTwoPi * p.motor_kv);            // N m / A
        c.ref_motor_torque = std::max(1.0, kt * p.phase_amps_max);
        c.ref_motor_rpm = std::max(100.0, p.motor_kv * p.pack_voltage_nominal);
    }
    c.ref_power_kw = std::max(0.25, p.pack_voltage_nominal * p.battery_amps_max / 1000.0);
    c.ref_wheel_load = std::max(100.0, (spec.bike_mass + spec.rider.mass) * 9.81 * 0.5);
    return c;
}

HapticsMixer::HapticsMixer(const HapticsConfig& cfg) : cfg_(cfg), feel_(default_surface_feel()) {}

void HapticsMixer::reset() {
    frame_ = {};
    low_s_ = high_s_ = r2_strength_ = 0;
    wheelspin_ = front_lock_ = rear_lock_ = scrape_ = 0;
    landing_env_ = bottom_env_ = crash_env_ = 0;
    kerb_env_ = kerb_buzz_ = pulse_low_ = pulse_high_ = 0;
    grind_level_ = grind_rough_ = grind_s_ = 0;
    prev_kerb_strikes_ = -1;
    prev_landing_impact_ = 0;
    prev_bottomed_[0] = prev_bottomed_[1] = false;
    prev_crashed_ = prev_airborne_ = false;
    crash_time_ = 0;
    distance_ = 0;
    time_ = 0;
    tick_ = 0;
}

void HapticsMixer::pulse(float low, float high, double seconds) {
    if (!(low == low) || !(high == high)) return;
    low = clamp01(low); high = clamp01(high);
    if (std::max(low, high) < std::max(pulse_low_, pulse_high_)) return;   // the stronger pending hit wins
    pulse_low_ = low; pulse_high_ = high;
    pulse_tau_ = std::clamp(seconds == seconds ? seconds : 0.1, 0.02, 1.0);
}

void HapticsMixer::set_grind(float level, float roughness) {
    grind_level_ = level == level ? clamp01(level) : 0.f;
    grind_rough_ = roughness == roughness ? clamp01(roughness) : 0.f;
}

const HapticsFrame& HapticsMixer::update(const BikeTelemetry& t, const BikeInput& in, double dt) {
    if (!(dt > 0.0) || !finite(dt)) dt = 0.0;
    dt = std::min(dt, 0.1);
    time_ += dt;
    ++tick_;
    const double speed = finite(t.speed) ? std::fabs(t.speed) : 0.0;
    distance_ += speed * dt;
    if (distance_ > 1.0e6) distance_ -= 1.0e6;   // keep float precision of the noise lookup

    const WheelTelemetry& fw = t.wheel[0];
    const WheelTelemetry& rw = t.wheel[1];

    // ---------------------------------------------------- one-shot envelopes
    landing_env_ = decay(landing_env_, dt, 0.16);
    bottom_env_ = decay(bottom_env_, dt, 0.05);
    crash_env_ = decay(crash_env_, dt, 0.22);
    kerb_env_ = decay(kerb_env_, dt, 0.07);
    pulse_low_ = decay(pulse_low_, dt, pulse_tau_);
    pulse_high_ = decay(pulse_high_, dt, pulse_tau_);

    // Kerb strike (core v3): a short sharp knock on the light motor, harder
    // with the closing speed; riding along the kerb face keeps a light buzz.
    if (prev_kerb_strikes_ >= 0 && t.kerb_strike_count != prev_kerb_strikes_) {
        const double ks = finite(t.kerb_strike_speed) ? std::fabs(t.kerb_strike_speed) : 0.0;
        kerb_env_ = std::max(kerb_env_, clamp01(0.35 + ks / 3.0));
    }
    prev_kerb_strikes_ = t.kerb_strike_count;
    kerb_buzz_ = follow(kerb_buzz_, (t.kerb_contact && speed > 1.0) ? clamp01(0.12 + speed / 60.0) : 0.f, dt, 0.01, 0.08);

    // Grind layer (set by the game): grit modulated with distance so it reads
    // as metal on an edge, not as a constant motor hum.
    {
        const float target = clamp01(grind_level_);
        grind_s_ = follow(grind_s_, target, dt, 0.015, 0.08);
    }

    // landing_impact is "closing speed of the last touchdown (decays)": a
    // rising edge marks a new touchdown.
    const double impact = finite(t.landing_impact) ? t.landing_impact : 0.0;
    if (impact > prev_landing_impact_ + 0.25) {
        landing_env_ = std::max(landing_env_, clamp01(0.15 + (impact - 0.5) / 6.0));
    }
    prev_landing_impact_ = impact;

    for (int i = 0; i < 2; ++i) {
        const WheelTelemetry& w = t.wheel[i];
        if (w.bottomed && !prev_bottomed_[i]) {
            double f = finite(w.bottom_out_force) ? w.bottom_out_force : 0.0;
            bottom_env_ = std::max(bottom_env_, clamp01(0.6 + 0.4 * f / (8.0 * cfg_.ref_wheel_load)));
        }
        prev_bottomed_[i] = w.bottomed;
    }

    if (t.crashed && !prev_crashed_) {
        crash_env_ = 1.f;
        crash_time_ = 0;
    }
    crash_time_ = t.crashed ? crash_time_ + dt : 0.0;
    prev_crashed_ = t.crashed;
    prev_airborne_ = t.airborne;

    // ------------------------------------------------------- surface texture
    double low = 0, high = 0;
    if (speed > 0.3) {
        const double speed_f = std::sqrt(std::min(speed / 20.0, 1.0));
        for (int i = 0; i < 2; ++i) {
            const WheelTelemetry& w = t.wheel[i];
            if (!w.grounded) continue;
            const SurfaceFeel& sf = feel_[w.surface];
            const double load_f = std::clamp((finite(w.load) ? w.load : 0.0) / cfg_.ref_wheel_load, 0.0, 1.5);
            const double base = 0.6 * sf.haptic_gain * speed_f * load_f * cfg_.texture_gain;
            // irregular chatter (mean 1): gravel swings 0.1..1.9, mud barely moves
            const double n = value_noise(distance_ * sf.spatial_freq + i * 17.31);
            double mod = 1.0 - sf.chatter + sf.chatter * 2.0 * n;
            // periodic thrum (plank gaps / grate bars)
            if (sf.thrum > 0) {
                const double pulse = 0.5 + 0.5 * std::sin(kTwoPi * distance_ * sf.spatial_freq * 0.3 + i * 1.3);
                mod += (2.0 * pulse - mod) * sf.thrum;
            }
            low += base * sf.low_mix * mod;
            high += base * sf.high_mix * mod;
        }
    }

    // -------------------------------------------------------------- motor hum
    const double rpm_n = clamp01(std::fabs(finite(t.motor_rpm) ? t.motor_rpm : 0.0) / cfg_.ref_motor_rpm);
    const double pw_n = clamp01(std::fabs(finite(t.power_kw) ? t.power_kw : 0.0) / cfg_.ref_power_kw);
    high += cfg_.hum_gain * 0.07 * std::sqrt(rpm_n) * (0.25 + 0.75 * pw_n);
    low += cfg_.hum_gain * 0.03 * pw_n * (1.0 - rpm_n);     // low-rpm, high-load grunt
    // Everything above is continuous while riding; below the floor it is
    // silence so the pad is not buzzing the whole ride.
    low = std::max(0.0, low - cfg_.ambient_floor);
    high = std::max(0.0, high - cfg_.ambient_floor);

    // ------------------------------------------------- rear lock (L1 -> body)
    {
        const double slip = finite(rw.slip_ratio) ? rw.slip_ratio : 0.0;
        const bool   active = rw.grounded && speed > 1.0 && (rw.locked || slip < cfg_.lock_slip);
        rear_lock_ = follow(rear_lock_, active ? clamp01(0.5 + speed / 20.0) : 0.f, dt, 0.015, 0.07);
        const double pulse = 0.5 + 0.5 * std::sin(kTwoPi * 14.0 * time_);
        low += rear_lock_ * (0.35 + 0.25 * pulse);
        high += rear_lock_ * 0.30 * pulse;
    }

    // ------------------------------------------------------------ tail scrape
    {
        const double ss = finite(t.tail_scrape_speed) ? std::fabs(t.tail_scrape_speed) : 0.0;
        const bool   active = t.tail_contact && ss > 0.3;
        scrape_ = follow(scrape_, active ? clamp01(0.35 + ss / 15.0) : 0.f, dt, 0.01, 0.05);
        const float grit = hash01(tick_ * 2654435761U);
        const float grit2 = hash01(tick_ * 40503U + 77U);
        high += scrape_ * (0.35 + 0.65 * grit);
        low += scrape_ * 0.25 * (0.5 + 0.5 * grit2);
    }

    low_s_ = follow(low_s_, clamp01(low), dt, 0.025, 0.025);
    high_s_ = follow(high_s_, clamp01(high), dt, 0.012, 0.012);

    // --------------------------------------------------------------- triggers
    // R2 / throttle: light progressive tension that follows motor torque and
    // sags when the thermal derate cuts power.
    {
        const double tq = finite(t.motor_torque) ? std::max(t.motor_torque, 0.0) : 0.0;
        const double torque_n = clamp01(tq / cfg_.ref_motor_torque);
        const double derate = std::clamp(finite(t.thermal_derate) ? t.thermal_derate : 1.0, 0.0, 1.0);
        const double target = (0.10 + 0.40 * torque_n) * (0.35 + 0.65 * derate);
        r2_strength_ = follow(r2_strength_, static_cast<float>(target), dt, 0.04, 0.04);

        const double slip = finite(rw.slip_ratio) ? rw.slip_ratio : 0.0;
        const bool   spin = rw.grounded && in.throttle > 0.05 && slip > cfg_.wheelspin_slip;
        const float  lvl = spin ? static_cast<float>(0.3 + 0.7 * smoothstep(cfg_.wheelspin_slip,
                                                                           cfg_.wheelspin_slip_full, slip))
                                : 0.f;
        wheelspin_ = follow(wheelspin_, lvl, dt, 0.015, 0.06);
    }
    // L2 / front brake lock-up
    {
        const double slip = finite(fw.slip_ratio) ? fw.slip_ratio : 0.0;
        const bool   lock = fw.grounded && speed > 1.0 && in.front_brake > 0.02 &&
                            (fw.locked || slip < cfg_.lock_slip);
        front_lock_ = follow(front_lock_, lock ? clamp01(0.6 + speed / 25.0) : 0.f, dt, 0.01, 0.06);
    }

    // ---------------------------------------------------------------- compose
    HapticsFrame f;
    const bool silent = t.crashed && crash_time_ > cfg_.crash_silence_after;
    if (silent) {
        // big hit, then silence: zero everything and drop the smoothers so we
        // do not "resume" a stale rumble when the rider respawns.
        low_s_ = high_s_ = wheelspin_ = front_lock_ = rear_lock_ = scrape_ = 0;
        landing_env_ = bottom_env_ = crash_env_ = 0;
        kerb_env_ = kerb_buzz_ = pulse_low_ = pulse_high_ = grind_s_ = 0;
        r2_strength_ = 0;
    } else if (t.crashed) {
        f.low_rumble = clamp01(crash_env_ * cfg_.rumble_gain);
        f.high_rumble = clamp01(crash_env_ * 0.8f * cfg_.rumble_gain);
    } else {
        const float rg = std::max(cfg_.rumble_gain, 0.f);
        const float tg = std::max(cfg_.trigger_gain, 0.f);
        // grind: smooth materials live on the light motor, rough ones add the heavy one
        const float g_grit = 0.5f + 0.5f * static_cast<float>(std::sin(distance_ * (40.0 + 80.0 * grind_rough_)) *
                                                              std::sin(distance_ * 13.7));
        const float g_high = grind_s_ * (0.25f + 0.45f * grind_rough_) * (1.f - grind_rough_ * (1.f - g_grit));
        const float g_low = grind_s_ * grind_rough_ * 0.45f * g_grit;
        f.low_rumble = clamp01((low_s_ + landing_env_ + 0.9f * bottom_env_ + crash_env_ +
                                0.45f * kerb_env_ + pulse_low_ + g_low) * rg);
        f.high_rumble = clamp01((high_s_ + 0.35f * landing_env_ + bottom_env_ + crash_env_ +
                                 kerb_env_ + kerb_buzz_ + pulse_high_ + g_high) * rg);
        f.trigger_rumble_right = clamp01(wheelspin_ * rg);
        f.trigger_rumble_left = clamp01(front_lock_ * rg);

        if (wheelspin_ > 0.05f && tg > 0.f) {
            f.right_trigger = TriggerEffect::vibration(0.10f, clamp01((0.3f + 0.7f * wheelspin_) * tg),
                                                       25.f + 65.f * wheelspin_);
        } else if (r2_strength_ * tg >= 0.02f) {
            f.right_trigger = TriggerEffect::feedback(0.10f, clamp01(r2_strength_ * tg));
        }
        if (front_lock_ > 0.05f && tg > 0.f) {
            f.left_trigger = TriggerEffect::vibration(0.15f, clamp01((0.5f + 0.5f * front_lock_) * tg),
                                                      12.f + 18.f * clamp01(speed / 25.0));
        } else if (tg > 0.f) {
            // firm bite point at ~30 % travel
            f.left_trigger = TriggerEffect::feedback(0.30f, clamp01(0.70f * tg));
        }
    }
    frame_ = f;
    return frame_;
}

}  // namespace ebike::feedback
