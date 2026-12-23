#include <ebike/feedback/audio_synth.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <iterator>

#if defined(__SSE__)
#include <xmmintrin.h>
#endif

namespace ebike::feedback {
namespace {

constexpr float kPi = 3.14159265358979f;
constexpr float kTwoPi = 6.28318530717959f;

inline float clamp01(double v) { return !(v > 0.0) ? 0.f : (v < 1.0 ? static_cast<float>(v) : 1.f); }
inline double fin(double v) { return std::isfinite(v) ? v : 0.0; }
inline double smoothstep(double a, double b, double x) {
    double t = std::clamp((x - a) / (b - a), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

// sin(2*pi*x) for x >= 0, max error ~1.6e-4 (7th-order odd polynomial).
inline float fsin01(float x) {
    x -= static_cast<float>(static_cast<int>(x));
    float xs = x - 0.5f;                       // [-0.5, 0.5): sin(2 pi x) = -sin(2 pi xs)
    if (xs > 0.25f) xs = 0.5f - xs;
    else if (xs < -0.25f) xs = -0.5f - xs;
    const float z = kTwoPi * xs;
    const float z2 = z * z;
    return -z * (1.f + z2 * (-1.f / 6.f + z2 * (1.f / 120.f - z2 * (1.f / 5040.f))));
}
inline float wrap01(float p) { return p - static_cast<float>(static_cast<int>(p)); }

// Bounded soft clip: linear below the knee, tanh shoulder, |y| < 1 always.
inline float soft_clip(float x) {
    constexpr float knee = 0.6f;
    const float a = std::fabs(x);
    if (a <= knee) return x;
    const float y = knee + (1.f - knee) * std::tanh((a - knee) / (1.f - knee));
    return x < 0 ? -y : y;
}

// Flush-to-zero / denormals-are-zero for the duration of render().
struct DenormalGuard {
#if defined(__SSE__)
    unsigned int saved;
    DenormalGuard() : saved(_mm_getcsr()) { _mm_setcsr(saved | 0x8040u); }
    ~DenormalGuard() { _mm_setcsr(saved); }
#else
    DenormalGuard() {}
#endif
};

inline uint32_t pack_siren(SirenMode m, float gain, float pan) {
    const auto g = static_cast<uint32_t>(std::lround(clamp01(gain) * 4095.f));
    const auto p = static_cast<uint32_t>(std::lround(clamp01((std::isfinite(pan) ? pan : 0.f) * 0.5f + 0.5f) * 4095.f));
    return (static_cast<uint32_t>(m) << 24) | (g << 12) | p;
}

}  // namespace

// ------------------------------------------------------------------ config --
SynthConfig SynthConfig::from_spec(const BikeSpec& spec) {
    SynthConfig c;
    const auto& p = spec.power;
    c.mid_drive = p.drive == DriveType::MidDrive;
    c.pole_pairs = c.mid_drive ? 4 : 23;
    if (p.motor_kv > 0) {
        const double kt = 60.0 / (6.283185307179586 * p.motor_kv);
        c.ref_motor_torque = std::max(1.0, kt * p.phase_amps_max);
        c.ref_motor_rpm = std::max(100.0, p.motor_kv * p.pack_voltage_nominal);
    }
    c.ref_power_kw = std::max(0.25, p.pack_voltage_nominal * p.battery_amps_max / 1000.0);
    c.ref_wheel_load = std::max(100.0, (spec.bike_mass + spec.rider.mass) * 9.81 * 0.5);
    return c;
}

AudioSynth::AudioSynth(const SynthConfig& cfg) : cfg_(cfg), feel_(default_surface_feel()) {
    for (auto& w : words_) w.store(0, std::memory_order_relaxed);
    for (auto& s : siren_) s.store(pack_siren(SirenMode::Off, 0, 0), std::memory_order_relaxed);
    std::memset(&prod_, 0, sizeof(prod_));
    std::memset(&snap_, 0, sizeof(snap_));
}

void AudioSynth::reset() {
    std::memset(&prod_, 0, sizeof(prod_));
    publish(prod_);
    std::memset(&snap_, 0, sizeof(snap_));
    std::fill(std::begin(seen_ev_), std::end(seen_ev_), 0u);
    std::fill(std::begin(cur_), std::end(cur_), 0.f);
    chain_armed_ = true;
    throttle_on_ = false;
    prev_bottomed_[0] = prev_bottomed_[1] = false;
    prev_crashed_ = false;
    prev_landing_impact_ = 0;
    ph_motor_ = ph_sub_ = ph_mesh_ = ph_pwm_ = ph_scrape_ = 0;
    for (Svf* f : {&f_roll_, &f_grain_, &f_scrub_, &f_squeal_, &f_wind_l_, &f_wind_r_, &f_scrape_, &f_bsq_,
                   &f_chain_, &f_crash_}) {
        f->ic1 = f->ic2 = 0;
    }
    hiss_lp_ = gust_ = gust_target_ = mesh_wobble_ = grain_env_ = 0;
    chain_env_ = thump_env_ = thunk_env_ = click_env_ = crash_env_ = 0;
    for (auto& v : sv_) v = {};
    rng_ = 0x1234567u;
}

// ---------------------------------------------------------- lock-free handoff
void AudioSynth::publish(const Snapshot& s) {
    uint32_t w[kSnapWords];
    std::memcpy(w, &s, sizeof(s));
    const uint32_t q = seq_.load(std::memory_order_relaxed);
    seq_.store(q + 1, std::memory_order_release);              // odd: write in progress
    for (int i = 0; i < kSnapWords; ++i) words_[i].store(w[i], std::memory_order_relaxed);
    seq_.store(q + 2, std::memory_order_release);
}

bool AudioSynth::fetch(Snapshot& s) const {
    uint32_t w[kSnapWords];
    for (int attempt = 0; attempt < 4; ++attempt) {
        const uint32_t q1 = seq_.load(std::memory_order_acquire);
        if (q1 & 1u) continue;
        for (int i = 0; i < kSnapWords; ++i) w[i] = words_[i].load(std::memory_order_relaxed);
        if (seq_.load(std::memory_order_acquire) == q1) {
            std::memcpy(&s, w, sizeof(s));
            return true;
        }
    }
    return false;   // writer was mid-update: keep the previous snapshot this block
}

void AudioSynth::set_siren(int index, SirenMode mode, float gain, float pan) {
    if (index < 0 || index >= kMaxSirens) return;
    siren_[index].store(pack_siren(mode, gain, pan), std::memory_order_relaxed);
}

// ------------------------------------------------- telemetry -> parameters --
void AudioSynth::set_state(const BikeTelemetry& t, const BikeInput& in) {
    Snapshot& s = prod_;
    float* p = s.p;
    const double v = std::fabs(fin(t.speed));
    const double rpm = std::fabs(fin(t.motor_rpm));
    const double tq = fin(t.motor_torque);
    const double tq_n = clamp01(std::fabs(tq) / cfg_.ref_motor_torque);
    const double pw_n = clamp01(std::fabs(fin(t.power_kw)) / cfg_.ref_power_kw);
    const double rpm_n = clamp01(rpm / cfg_.ref_motor_rpm);
    const double spinning = smoothstep(5.0, 60.0, rpm);

    // ---- motor / inverter
    p[P_MOTOR_F] = static_cast<float>(std::min(rpm * cfg_.pole_pairs / 60.0, 6000.0));
    p[P_MOTOR_A] = static_cast<float>(cfg_.motor_gain * spinning * (0.035 * std::sqrt(rpm_n) + 0.42 * std::pow(tq_n, 0.7)));
    p[P_BRIGHT] = clamp01(0.15 + 0.5 * tq_n + 0.4 * pw_n);
    p[P_REGEN] = tq < 0 ? clamp01(-tq / (0.15 * cfg_.ref_motor_torque)) : 0.f;
    p[P_MESH_F] = static_cast<float>(std::min(rpm / 60.0 * cfg_.gear_mesh_order, 9000.0));
    p[P_MESH_A] = cfg_.mid_drive
                      ? static_cast<float>(cfg_.motor_gain * 0.09 * std::sqrt(rpm_n) * (0.25 + 0.75 * tq_n))
                      : 0.f;
    p[P_PWM_F] = static_cast<float>(cfg_.pwm_carrier_hz);
    p[P_PWM_A] = static_cast<float>(cfg_.motor_gain * 0.03 * smoothstep(0.01, 0.10, tq_n) * (0.4 + 0.6 * tq_n));

    // ---- tyres
    double roll_g = 0, roll_f = 0, roll_q = 0, wsum = 0;
    double gran_rate = 0, gran_g = 0, hiss = 0, scrub = 0, squeal = 0, squeal_f = 1100;
    for (int i = 0; i < 2; ++i) {
        const WheelTelemetry& w = t.wheel[i];
        if (!w.grounded) continue;
        const SurfaceFeel& sf = feel_[w.surface];
        const double wl = std::clamp(fin(w.load) / cfg_.ref_wheel_load, 0.0, 1.5);
        const double sp = clamp01(v / 25.0);
        // sliding amount from slip ratio / slip angle (needs some contact-patch speed)
        const double patch_speed = std::max(v, std::fabs(fin(w.spin)) * 0.3);
        const double moving = smoothstep(0.5, 2.5, patch_speed);
        const double slide = moving * std::max(smoothstep(0.10, 0.50, std::fabs(fin(w.slip_ratio))),
                                               smoothstep(0.10, 0.30, std::fabs(fin(w.slip_angle))));
        const double grip = clamp01(fin(w.grip_usage));
        const double g = 0.5 * sf.roll_gain * (std::pow(sp, 0.8) + 0.5 * slide * (1.0 - sf.squeal)) * (0.4 + 0.6 * wl);
        roll_g += g;
        const double wgt = g + 1e-4;
        roll_f += wgt * sf.roll_freq * (0.5 + 0.05 * v);
        roll_q += wgt * sf.roll_q;
        wsum += wgt;
        gran_rate += sf.granular * (6.0 + 22.0 * v + 250.0 * slide);
        gran_g += 0.5 * sf.granular * (clamp01(v / 8.0) + 0.4 * slide) * (0.4 + 0.6 * wl);
        hiss += 0.5 * sf.hiss * (0.28 * sp + 0.15 * slide);
        scrub += 0.5 * sf.squeal * 0.40 * slide * (0.3 + 0.7 * grip);
        const double sq = 0.5 * sf.squeal * 0.22 * smoothstep(0.45, 1.0, slide) * grip;
        if (sq > squeal) squeal_f = 950.0 + 450.0 * slide + 180.0 * i;
        squeal += sq;
    }
    const double tg = cfg_.tyre_gain;
    p[P_ROLL_G] = static_cast<float>(tg * 0.45 * roll_g);
    p[P_ROLL_F] = static_cast<float>(wsum > 0 ? std::clamp(roll_f / wsum, 80.0, 6000.0) : 500.0);
    p[P_ROLL_Q] = static_cast<float>(wsum > 0 ? std::clamp(roll_q / wsum, 0.3, 6.0) : 0.8);
    p[P_GRAN_RATE] = static_cast<float>(std::min(gran_rate, 900.0));
    p[P_GRAN_G] = static_cast<float>(tg * 0.6 * gran_g);
    p[P_HISS_G] = static_cast<float>(tg * hiss);
    p[P_SCRUB_G] = static_cast<float>(tg * scrub);
    p[P_SQUEAL_G] = static_cast<float>(tg * squeal);
    p[P_SQUEAL_F] = static_cast<float>(squeal_f);

    // ---- wind
    p[P_WIND_G] = static_cast<float>(cfg_.wind_gain * 0.30 * std::pow(clamp01(v / 30.0), 1.6));
    p[P_WIND_F] = static_cast<float>(std::clamp(250.0 + 45.0 * v, 250.0, 2500.0));

    // ---- continuous FX
    const double ss = std::fabs(fin(t.tail_scrape_speed));
    p[P_SCRAPE_G] = (t.tail_contact && ss > 0.3) ? static_cast<float>(cfg_.fx_gain * 0.30 * clamp01(0.3 + ss / 12.0)) : 0.f;
    {
        // light brake squeal: firm braking at walking..jogging speed, wheel still turning
        double bsq = 0;
        const double lever[2] = {fin(in.front_brake), fin(in.rear_brake)};
        for (int i = 0; i < 2; ++i) {
            const WheelTelemetry& w = t.wheel[i];
            if (!w.grounded || w.locked) continue;
            bsq = std::max(bsq, smoothstep(0.3, 0.8, lever[i]) * smoothstep(0.4, 1.5, v) * (1.0 - smoothstep(4.0, 8.0, v)));
        }
        p[P_BSQ_G] = static_cast<float>(cfg_.fx_gain * 0.05 * bsq);
    }
    p[P_MASTER] = cfg_.master_gain;

    // ---- one-shot events (edge detection lives on the physics side)
    const float fxg = std::clamp(cfg_.fx_gain, 0.f, 2.f);
    auto fire = [&s, fxg](Event e, double mag) {
        s.ev_mag[e] = clamp01(mag) * fxg;
        ++s.ev_count[e];
    };
    {
        // chain slap: rear suspension velocity spikes ...
        const double sv = std::fabs(fin(t.wheel[1].susp_velocity));
        const double drive_k = cfg_.mid_drive ? 1.0 : 0.5;
        if (chain_armed_ && sv > 1.5) {
            fire(E_CHAIN, drive_k * (0.3 + sv / 5.0));
            chain_armed_ = false;
        } else if (sv < 0.7) {
            chain_armed_ = true;
        }
        // ... and on/off throttle transitions (driveline lash)
        const bool was_on = throttle_on_;
        if (in.throttle > 0.30) throttle_on_ = true;
        else if (in.throttle < 0.05) throttle_on_ = false;
        if (throttle_on_ != was_on && v > 0.5) fire(E_CHAIN, drive_k * (0.30 + 0.35 * tq_n));
    }
    for (int i = 0; i < 2; ++i) {
        const WheelTelemetry& w = t.wheel[i];
        if (w.bottomed && !prev_bottomed_[i]) fire(E_BOTTOM, 0.5 + 0.5 * fin(w.bottom_out_force) / (8.0 * cfg_.ref_wheel_load));
        prev_bottomed_[i] = w.bottomed;
    }
    {
        const double impact = fin(t.landing_impact);
        if (impact > prev_landing_impact_ + 0.25) fire(E_LANDING, 0.15 + impact / 7.0);
        prev_landing_impact_ = impact;
    }
    if (t.crashed && !prev_crashed_) fire(E_CRASH, 1.0);
    prev_crashed_ = t.crashed;

    publish(s);
}

// --------------------------------------------------------------------- DSP --
void AudioSynth::Svf::set(float freq, float q, float sr) {
    freq = std::clamp(freq, 20.f, 0.45f * sr);
    const float g = std::tan(kPi * freq / sr);
    k = 1.f / std::max(q, 0.1f);
    a1 = 1.f / (1.f + g * (g + k));
    a2 = g * a1;
    a3 = g * a2;
}

void AudioSynth::retune(float sr) {
    sr_ = sr;
    f_grain_.set(3200.f, 1.1f, sr);
    f_scrub_.set(720.f, 0.9f, sr);
    f_scrape_.set(2300.f, 1.6f, sr);
    f_bsq_.set(2750.f, 45.f, sr);
    f_chain_.set(1900.f, 2.2f, sr);
    f_crash_.set(1500.f, 0.7f, sr);
}

void AudioSynth::trigger_events(const Snapshot& s) {
    if (s.ev_count[E_CHAIN] != seen_ev_[E_CHAIN]) {
        chain_env_ = 1.f;
        chain_mag_ = s.ev_mag[E_CHAIN];
    }
    if (s.ev_count[E_BOTTOM] != seen_ev_[E_BOTTOM]) {
        thunk_env_ = 1.f; thunk_ph_ = 0; click_env_ = 1.f;
        thunk_mag_ = s.ev_mag[E_BOTTOM];
    }
    if (s.ev_count[E_LANDING] != seen_ev_[E_LANDING]) {
        thump_env_ = 1.f; thump_ph_ = 0;
        thump_mag_ = s.ev_mag[E_LANDING];
    }
    if (s.ev_count[E_CRASH] != seen_ev_[E_CRASH]) {
        crash_env_ = 1.f;
        crash_mag_ = s.ev_mag[E_CRASH];
        thump_env_ = 1.f; thump_ph_ = 0;
        thump_mag_ = std::max(thump_mag_ * thump_env_, 0.9f);
    }
    for (int e = 0; e < E_COUNT; ++e) seen_ev_[e] = s.ev_count[e];
}

void AudioSynth::render(float* out, int frames, int sample_rate) {
    if (!out || frames <= 0) return;
    if (sample_rate < 8000) {
        std::memset(out, 0, sizeof(float) * 2 * static_cast<size_t>(frames));
        return;
    }
    DenormalGuard guard;
    const float sr = static_cast<float>(sample_rate);
    if (sr != sr_) retune(sr);
    const float inv_sr = 1.f / sr;

    Snapshot fresh;
    if (fetch(fresh)) {
        snap_ = fresh;
        trigger_events(snap_);
    }
    float target[P_COUNT];
    for (int i = 0; i < P_COUNT; ++i) target[i] = std::isfinite(snap_.p[i]) ? snap_.p[i] : 0.f;
    {
        const float m = master_.load(std::memory_order_relaxed);
        target[P_MASTER] *= std::isfinite(m) ? std::clamp(m, 0.f, 4.f) : 0.f;
    }

    // siren targets (packed atomics)
    SirenMode s_mode[kMaxSirens];
    float     s_gain[kMaxSirens], s_pl[kMaxSirens], s_pr[kMaxSirens];
    bool      any_siren = false;
    for (int i = 0; i < kMaxSirens; ++i) {
        const uint32_t w = siren_[i].load(std::memory_order_relaxed);
        s_mode[i] = static_cast<SirenMode>(w >> 24);
        s_gain[i] = s_mode[i] == SirenMode::Off ? 0.f : static_cast<float>((w >> 12) & 0xFFFu) / 4095.f;
        const float pan = static_cast<float>(w & 0xFFFu) / 4095.f;   // 0..1
        s_pl[i] = std::cos(pan * 0.5f * kPi);
        s_pr[i] = std::sin(pan * 0.5f * kPi);
        if (s_gain[i] > 0.f || sv_[i].gain > 0.f) any_siren = true;
    }

    // per-sample decay factors for the one-shot envelopes
    const float d_chain = std::exp(-inv_sr / 0.016f);
    const float d_thump = std::exp(-inv_sr / 0.110f);
    const float d_thunk = std::exp(-inv_sr / 0.040f);
    const float d_click = std::exp(-inv_sr / 0.004f);
    const float d_crash = std::exp(-inv_sr / 0.230f);
    const float d_grain = std::exp(-inv_sr / 0.005f);
    const float hiss_k = 1.f - std::exp(-kTwoPi * 3500.f * inv_sr);
    const float siren_k = 1.f - std::exp(-inv_sr / 0.030f);

    uint32_t rng = rng_;
    auto noise = [&rng]() -> float {
        rng = rng * 1664525u + 1013904223u;
        return static_cast<float>(static_cast<int32_t>(rng)) * (1.f / 2147483648.f);
    };

    int done = 0;
    while (done < frames) {
        const int n = std::min(kBlock, frames - done);
        // ---- control rate: one-pole toward the target, then linear ramp
        const float kc = 1.f - std::exp(-static_cast<float>(n) * inv_sr / 0.012f);
        float inc[P_COUNT];
        float next[P_COUNT];
        for (int i = 0; i < P_COUNT; ++i) {
            float nx = cur_[i] + (target[i] - cur_[i]) * kc;
            if (target[i] == 0.f && std::fabs(nx) < 1e-6f) nx = 0.f;   // settle exactly (no denormals)
            next[i] = nx;
            inc[i] = (nx - cur_[i]) / static_cast<float>(n);
        }
        f_roll_.set(next[P_ROLL_F], next[P_ROLL_Q], sr);
        f_squeal_.set(next[P_SQUEAL_F], 30.f, sr);
        f_wind_l_.set(next[P_WIND_F], 0.9f, sr);
        f_wind_r_.set(next[P_WIND_F] * 1.13f, 0.9f, sr);
        // Nyquist fades for the motor partials
        const float nyq = 0.45f * sr, fade_w = 1.f / (0.05f * sr);
        auto fade = [&](float f) { return std::clamp((nyq - f) * fade_w, 0.f, 1.f); };
        const float fm = next[P_MOTOR_F];
        const float fd2 = fade(2 * fm), fd3 = fade(3 * fm), fd6 = fade(6 * fm), fd12 = fade(12 * fm);
        const float fdm1 = fade(next[P_MESH_F]), fdm2 = fade(2 * next[P_MESH_F]);
        const float fdp = fade(next[P_PWM_F] + 2 * fm);
        // slow random gust / wobble targets
        if (--gust_count_ <= 0) {
            gust_count_ = static_cast<int>(sr * 0.35f) / kBlock + 1;
            gust_target_ = 0.75f + 0.25f * noise();
        }
        gust_ += (gust_target_ - gust_) * 0.02f;
        mesh_wobble_ += (noise() - mesh_wobble_) * 0.05f;
        const float grain_p = next[P_GRAN_RATE] * inv_sr;   // probability per sample

        float* o = out + 2 * done;
        float  c[P_COUNT];
        std::memcpy(c, cur_, sizeof(c));
        for (int j = 0; j < n; ++j) {
            for (int i = 0; i < P_COUNT; ++i) c[i] += inc[i];
            const float n1 = noise(), n2 = noise(), n3 = noise();
            const float tiny = n3 * 1e-9f;   // keeps filter states out of the denormal range
            float lp, bp;

            // ---------------- motor / inverter
            ph_motor_ = wrap01(ph_motor_ + c[P_MOTOR_F] * inv_sr);
            ph_sub_ = wrap01(ph_sub_ + 0.5f * c[P_MOTOR_F] * inv_sr);
            const float br = c[P_BRIGHT], rg = c[P_REGEN];
            float mot = fsin01(ph_motor_)
                      + (0.30f + 0.35f * rg) * fd2 * fsin01(2.f * ph_motor_)
                      + 0.20f * br * fd3 * fsin01(3.f * ph_motor_)
                      + 0.55f * br * (1.f - 0.6f * rg) * fd6 * fsin01(6.f * ph_motor_)
                      + 0.28f * br * br * fd12 * fsin01(12.f * ph_motor_);
            mot *= 1.f + 0.35f * rg * fsin01(ph_sub_);          // regen: rougher, sub-harmonic growl
            float m = 0.42f * c[P_MOTOR_A] * mot;
            ph_pwm_ = wrap01(ph_pwm_ + c[P_PWM_F] * inv_sr);
            m += c[P_PWM_A] * fdp * fsin01(ph_pwm_) * (0.6f + 0.4f * fsin01(2.f * ph_motor_));
            ph_mesh_ = wrap01(ph_mesh_ + c[P_MESH_F] * (1.f + 0.004f * mesh_wobble_) * inv_sr);
            m += c[P_MESH_A] * (fdm1 * fsin01(ph_mesh_) + 0.4f * fdm2 * fsin01(2.f * ph_mesh_));

            // ---------------- tyres
            f_roll_.tick(n1 + tiny, lp, bp);
            m += c[P_ROLL_G] * bp * 2.4f;
            hiss_lp_ += (n2 - hiss_lp_) * hiss_k;
            m += c[P_HISS_G] * (n2 - hiss_lp_);
            grain_env_ *= d_grain;
            if (grain_p > 0.f) {
                rng = rng * 1664525u + 1013904223u;
                const float u = static_cast<float>(rng >> 8) * (1.f / 16777216.f);
                if (u < grain_p) grain_env_ = std::max(grain_env_, 0.3f + 0.7f * static_cast<float>((rng >> 3) & 0xFF) * (1.f / 255.f));
            }
            if (grain_env_ < 1e-5f) grain_env_ = 0.f;
            f_grain_.tick(n3 * grain_env_ + tiny, lp, bp);
            m += c[P_GRAN_G] * bp * 1.2f;
            f_scrub_.tick(n2 + tiny, lp, bp);
            m += c[P_SCRUB_G] * bp * 1.8f;
            f_squeal_.tick(n1 + tiny, lp, bp);
            m += c[P_SQUEAL_G] * bp * 9.f;

            // ---------------- continuous FX
            ph_scrape_ = wrap01(ph_scrape_ + 83.f * inv_sr);
            f_scrape_.tick(n2 + tiny, lp, bp);
            m += c[P_SCRAPE_G] * bp * 2.2f * (0.65f + 0.35f * fsin01(ph_scrape_) * n3);
            f_bsq_.tick(n3 + tiny, lp, bp);
            m += c[P_BSQ_G] * bp * 10.f;

            // ---------------- one-shots
            if (chain_env_ > 0.f) {
                f_chain_.tick(n1 * chain_env_ + tiny, lp, bp);
                m += chain_mag_ * 0.55f * (bp * 2.0f + 0.25f * n2 * chain_env_ * chain_env_);
                chain_env_ *= d_chain;
                if (chain_env_ < 1e-4f) { chain_env_ = 0.f; f_chain_.ic1 = f_chain_.ic2 = 0.f; }
            }
            if (thump_env_ > 0.f) {
                thump_ph_ = wrap01(thump_ph_ + (48.f + 55.f * thump_env_) * inv_sr);
                m += thump_mag_ * 0.70f * thump_env_ * fsin01(thump_ph_);
                thump_env_ *= d_thump;
                if (thump_env_ < 1e-4f) thump_env_ = 0.f;
            }
            if (thunk_env_ > 0.f) {
                thunk_ph_ = wrap01(thunk_ph_ + (85.f + 120.f * thunk_env_) * inv_sr);
                m += thunk_mag_ * 0.55f * (thunk_env_ * fsin01(thunk_ph_) + 0.5f * click_env_ * n1);
                thunk_env_ *= d_thunk;
                click_env_ *= d_click;
                if (thunk_env_ < 1e-4f) { thunk_env_ = 0.f; click_env_ = 0.f; }
            }
            if (crash_env_ > 0.f) {
                f_crash_.tick(n2 * crash_env_ + tiny, lp, bp);
                m += crash_mag_ * 0.9f * (lp * 0.9f + bp * 0.6f);
                crash_env_ *= d_crash;
                if (crash_env_ < 1e-4f) { crash_env_ = 0.f; f_crash_.ic1 = f_crash_.ic2 = 0.f; }
            }

            // ---------------- wind (decorrelated L/R)
            float wl, wr;
            f_wind_l_.tick(n1 + tiny, wl, bp);
            f_wind_r_.tick(n3 + tiny, wr, bp);
            const float wg = c[P_WIND_G] * gust_ * 1.5f;
            float l = m + wg * wl;
            float r = m + wg * wr;

            // ---------------- sirens
            if (any_siren) {
                for (int i = 0; i < kMaxSirens; ++i) {
                    SirenVoice& sv = sv_[i];
                    sv.gain += (s_gain[i] - sv.gain) * siren_k;
                    if (s_gain[i] == 0.f && sv.gain < 1e-5f) { sv.gain = 0.f; continue; }
                    sv.pan_l += (s_pl[i] - sv.pan_l) * siren_k;
                    sv.pan_r += (s_pr[i] - sv.pan_r) * siren_k;
                    float f;
                    switch (s_mode[i]) {
                        case SirenMode::Yelp:
                            sv.lfo = wrap01(sv.lfo + 3.3f * inv_sr);
                            f = 650.f + 750.f * (sv.lfo < 0.7f ? sv.lfo / 0.7f : (1.f - sv.lfo) / 0.3f);
                            break;
                        case SirenMode::HiLo:
                            sv.lfo = wrap01(sv.lfo + 0.9f * inv_sr);
                            f = sv.lfo < 0.5f ? 610.f : 460.f;
                            break;
                        case SirenMode::Wail:
                        default:   // (Off keeps the last sweep while fading out)
                            sv.lfo = wrap01(sv.lfo + 0.22f * inv_sr);
                            f = 600.f + 800.f * (0.5f - 0.5f * fsin01(sv.lfo + 0.25f));
                            break;
                    }
                    sv.phase = wrap01(sv.phase + f * inv_sr);
                    const float w = fsin01(sv.phase) + 0.33f * fsin01(3.f * sv.phase) + 0.18f * fsin01(5.f * sv.phase);
                    const float sg = 0.45f * sv.gain * w;
                    l += sg * sv.pan_l;
                    r += sg * sv.pan_r;
                }
            }

            // ---------------- master + limiter
            l = soft_clip(l * c[P_MASTER]);
            r = soft_clip(r * c[P_MASTER]);
            if (!(std::fabs(l) >= 1e-20f)) l = 0.f;   // also catches NaN
            if (!(std::fabs(r) >= 1e-20f)) r = 0.f;
            o[2 * j] = l;
            o[2 * j + 1] = r;
        }
        std::memcpy(cur_, next, sizeof(next));
        done += n;
    }
    rng_ = rng;
}

}  // namespace ebike::feedback
