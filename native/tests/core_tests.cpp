// Headless verification of the ebike physics core.
//   ebike_core_tests            run everything
//   ebike_core_tests c e        run only the named scenario letters
// Exit code != 0 when any CHECK fails.
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <utility>
#include <vector>

#include "ebike/api.hpp"

using namespace ebike;

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kDeg = kPi / 180.0;
constexpr double DT = 1.0 / 240.0;
constexpr double G = 9.81;

int g_checks = 0, g_fail = 0;
#define CHECK(cond, ...)                                                        \
    do {                                                                        \
        ++g_checks;                                                             \
        if (!(cond)) {                                                          \
            ++g_fail;                                                           \
            std::printf("    FAIL %s:%d  %s  -- ", __FILE__, __LINE__, #cond);  \
            std::printf(__VA_ARGS__);                                           \
            std::printf("\n");                                                  \
        }                                                                       \
    } while (0)

double kmh(double ms) { return ms * 3.6; }
double clampd(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }

// --------------------------------------------------------------- ground -----
// Analytic height field. s = -z is "distance travelled forward".
struct TestGround : IGroundQuery {
    Surface base = Surface::DryAsphalt;
    struct Strip { double s0, s1; Surface surf; };
    std::vector<Strip> strips;
    double grade = 0;                       // rise per metre travelled forward
    double whoop_amp = 0, whoop_len = 2.0, whoop_s0 = 0, whoop_s1 = 0;
    double ramp_s0 = 0, ramp_len = 0, ramp_slope = 0, ramp_blend = 0.6;   // kicker ramp, drop after the lip
    double lip_s0 = 0, lip_len = 0, lip_h = 0;                            // square-edged kerb strip

    bool is_plane() const { return whoop_amp == 0 && ramp_len == 0 && lip_len == 0; }
    double ramp_height() const {
        double b = ramp_blend * ramp_len;
        return ramp_slope * (ramp_len - b * 0.5);
    }
    double height(double /*x*/, double z) const {
        double s = -z;
        double h = grade * s;
        if (whoop_amp != 0 && s > whoop_s0 && s < whoop_s1)
            h += whoop_amp * (1.0 - std::cos(2.0 * kPi * (s - whoop_s0) / whoop_len));
        if (ramp_len > 0 && s > ramp_s0 && s < ramp_s0 + ramp_len) {
            double u = s - ramp_s0, b = ramp_blend * ramp_len;      // quadratic lead-in, then constant slope
            h += u < b ? ramp_slope * u * u / (2.0 * b) : ramp_slope * (u - b * 0.5);
        }
        if (lip_len > 0 && s > lip_s0 && s < lip_s0 + lip_len) h += lip_h;
        return h;
    }
    Surface surface_at(double /*x*/, double z) const {
        double s = -z;
        for (const Strip& st : strips)
            if (s >= st.s0 && s < st.s1) return st.surf;
        return base;
    }
    Vec3 normal_at(double x, double z) const {
        const double e = 1e-3;
        double dz = (height(x, z + e) - height(x, z - e)) / (2 * e);
        dz = clampd(dz, -3.0, 3.0);
        double l = std::sqrt(1.0 + dz * dz);
        return {0, 1.0 / l, -dz / l};
    }
    bool raycast(const Vec3& o, const Vec3& d, double max_dist, GroundHit& out) const override {
        if (is_plane()) {
            // y + grade*z = 0
            double den = d.y + grade * d.z;
            double num = -(o.y + grade * o.z);
            if (num >= 0) {             // origin at/below the surface
                out.distance = 0;
                out.point = o;
            } else {
                if (den >= -1e-12) return false;
                double t = num / den;
                if (t > max_dist) return false;
                out.distance = t;
                out.point = {o.x + d.x * t, o.y + d.y * t, o.z + d.z * t};
            }
            double l = std::sqrt(1.0 + grade * grade);
            out.normal = {0, 1.0 / l, grade / l};
            out.surface = surface_at(out.point.x, out.point.z);
            return true;
        }
        auto f = [&](double t) { return o.y + d.y * t - height(o.x + d.x * t, o.z + d.z * t); };
        double t0 = 0, f0 = f(0);
        if (f0 <= 0) {
            out.distance = 0; out.point = o;
        } else {
            const double step = 0.02;
            bool found = false;
            double t1 = 0;
            while (t0 < max_dist) {
                t1 = t0 + step < max_dist ? t0 + step : max_dist;
                double f1 = f(t1);
                if (f1 <= 0) { found = true; break; }
                if (t1 >= max_dist) break;
                t0 = t1; f0 = f1;
            }
            if (!found) return false;
            for (int i = 0; i < 24; ++i) {
                double tm = 0.5 * (t0 + t1);
                if (f(tm) <= 0) t1 = tm; else t0 = tm;
            }
            out.distance = 0.5 * (t0 + t1);
            out.point = {o.x + d.x * out.distance, o.y + d.y * out.distance, o.z + d.z * out.distance};
        }
        out.normal = normal_at(out.point.x, out.point.z);
        out.surface = surface_at(out.point.x, out.point.z);
        return true;
    }
};

// ------------------------------------------------------------------ rig -----
struct Rig {
    BikeSpec spec;
    SimConfig cfg;
    TestGround g;
    BikeSim sim;
    ChassisState cs;
    double t = 0;

    explicit Rig(const BikeSpec& s, const SimConfig& c = {}) : spec(s), cfg(c), sim(s, c) {}
    void place(double speed = 0) {
        cs = ChassisState{};
        double a = std::atan(g.grade);
        cs.rot = {std::sin(a / 2), 0, 0, std::cos(a / 2)};
        cs.pos = {0, g.height(0, 0) + spec.geo.com_height * std::cos(a), spec.geo.com_height * std::sin(a)};
        cs.lin_vel = {0, speed * std::sin(a), -speed * std::cos(a)};
        sim.reset(cs);
        t = 0;
    }
    const BikeTelemetry& step(const BikeInput& in) {
        sim.advance(DT, 1, in, g, cs);
        t += DT;
        return sim.telemetry();
    }
    double dist() const { return -cs.pos.z; }
    bool finite() const {
        return std::isfinite(cs.pos.x) && std::isfinite(cs.pos.y) && std::isfinite(cs.pos.z) &&
               std::isfinite(cs.lin_vel.x) && std::isfinite(cs.lin_vel.y) && std::isfinite(cs.lin_vel.z) &&
               std::isfinite(cs.ang_vel.x) && std::isfinite(cs.ang_vel.y) && std::isfinite(cs.ang_vel.z) &&
               std::isfinite(cs.rot.w);
    }
};

// simple test "rider" helpers
double cruise_throttle(const BikeTelemetry& t, double v_target) {
    return clampd(0.5 * (v_target - t.forward_speed) + 0.08, 0.0, 1.0);
}
// full throttle with a wheelie limiter (rolls off as the front comes up)
double launch_throttle(const BikeTelemetry& t) {
    return clampd(1.0 - (t.pitch_angle - 3.0 * kDeg) / (9.0 * kDeg) - 0.25 * (t.pitch_angle > 0 ? 1 : 0) * 0.0, 0.0, 1.0);
}
const char* crash_name(CrashReason r) {
    switch (r) {
    case CrashReason::None: return "none";
    case CrashReason::LowSide: return "lowside";
    case CrashReason::HighSide: return "highside";
    case CrashReason::LoopOut: return "loopout";
    case CrashReason::Endo: return "endo";
    case CrashReason::Impact: return "impact";
    case CrashReason::TrickBail: return "trickbail";
    case CrashReason::Forced: return "forced";
    }
    return "?";
}
const BikePreset kPresets[4] = {BikePreset::DiyHub1000W, BikePreset::LightEmoto6kW,
                                BikePreset::Emoto20kW, BikePreset::Apex60kW};

// ================================================================== a =======
void test_rest() {
    std::printf("\n[a] rest stability (10 s, zero input; then 6 %% slope with brakes)\n");
    std::printf("    %-18s %9s %9s %9s %9s %9s %10s\n", "bike", "drift_cm", "lean_deg", "sagF", "sagR", "loadR%", "slope_cm");
    for (BikePreset p : kPresets) {
        Rig r(make_preset(p));
        r.place();
        BikeInput in;
        bool ok = true;
        double max_lean = 0;
        for (int i = 0; i < 2400; ++i) {
            const BikeTelemetry& t = r.step(in);
            ok = ok && r.finite();
            max_lean = std::fmax(max_lean, std::fabs(t.lean_angle));
        }
        const BikeTelemetry& t = r.sim.telemetry();
        double drift = std::hypot(r.cs.pos.x, r.cs.pos.z);
        double load_share = t.wheel[1].load / (t.wheel[0].load + t.wheel[1].load + 1e-9);
        // slope hold
        Rig s(make_preset(p));
        s.g.grade = 0.06;
        s.place();
        BikeInput br;
        br.front_brake = 1; br.rear_brake = 1;
        for (int i = 0; i < 480; ++i) s.step(br);           // settle
        Vec3 p0 = s.cs.pos;
        for (int i = 0; i < 2400; ++i) s.step(br);
        double sdrift = std::hypot(s.cs.pos.x - p0.x, s.cs.pos.z - p0.z);
        std::printf("    %-18s %9.3f %9.3f %9.2f %9.2f %9.1f %10.3f\n", r.spec.name, drift * 100, max_lean / kDeg,
                    t.wheel[0].susp_travel_norm, t.wheel[1].susp_travel_norm, load_share * 100, sdrift * 100);
        CHECK(ok, "non-finite state");
        CHECK(drift < 0.02, "drift %.4f m", drift);
        CHECK(max_lean < 1.0 * kDeg, "lean %.3f deg", max_lean / kDeg);
        CHECK(!t.crashed, "crashed at rest");
        CHECK(std::fabs(r.cs.pos.y - r.spec.geo.com_height) < 0.02, "height %.4f vs %.4f", r.cs.pos.y, r.spec.geo.com_height);
        for (int w = 0; w < 2; ++w) {
            CHECK(t.wheel[w].grounded, "wheel %d not grounded", w);
            CHECK(t.wheel[w].susp_travel_norm > 0.05 && t.wheel[w].susp_travel_norm < 0.6, "sag %d = %.3f", w, t.wheel[w].susp_travel_norm);
        }
        CHECK(std::fabs(load_share - r.spec.geo.com_rear_bias) < 0.03, "rear load share %.3f", load_share);
        CHECK(std::fabs(t.speed) < 0.01, "speed at rest %.4f", t.speed);
        CHECK(sdrift < 0.02 && s.finite() && !s.sim.telemetry().crashed, "slope drift %.4f m", sdrift);
    }
}

// ================================================================== b =======
struct AccelResult { double top = 0, t40 = -1, t50 = -1, max_lean = 0; bool crashed = false; };
AccelResult run_accel(BikePreset p, double seconds) {
    Rig r(make_preset(p));
    r.place();
    AccelResult res;
    BikeInput in;
    in.power_map = PowerMap::Full;
    in.body_fore = 0.8;
    int n = static_cast<int>(seconds / DT);
    for (int i = 0; i < n; ++i) {
        const BikeTelemetry& t = r.sim.telemetry();
        in.throttle = i < 120 ? 0.0 : launch_throttle(t);
        const BikeTelemetry& tn = r.step(in);
        double tt = r.t - 0.5;
        if (res.t40 < 0 && kmh(tn.forward_speed) >= 40) res.t40 = tt;
        if (res.t50 < 0 && kmh(tn.forward_speed) >= 50) res.t50 = tt;
        res.max_lean = std::fmax(res.max_lean, std::fabs(tn.lean_angle));
        res.top = std::fmax(res.top, tn.forward_speed);
        if (tn.crashed) { res.crashed = true; break; }
    }
    return res;
}
void test_accel() {
    std::printf("\n[b] straight-line acceleration (Full map, launch-throttle rider)\n");
    std::printf("    %-18s %9s %9s %9s %9s\n", "bike", "top_kmh", "t0-40", "t0-50", "lean_deg");
    const double top_lo[4] = {42, 66, 90, 118}, top_hi[4] = {53, 86, 115, 150};
    const double t40_lo[4] = {4.5, 1.6, 1.2, 1.1}, t40_hi[4] = {14, 4.5, 3.2, 2.8};
    AccelResult res[4];
    for (int k = 0; k < 4; ++k) {
        res[k] = run_accel(kPresets[k], k == 0 ? 60 : 40);
        std::printf("    %-18s %9.1f %9.2f %9.2f %9.2f\n", make_preset(kPresets[k]).name, kmh(res[k].top), res[k].t40,
                    res[k].t50, res[k].max_lean / kDeg);
        CHECK(!res[k].crashed, "crashed");
        CHECK(res[k].max_lean < 3 * kDeg, "lean %.2f deg", res[k].max_lean / kDeg);
        CHECK(kmh(res[k].top) > top_lo[k] && kmh(res[k].top) < top_hi[k], "top speed %.1f km/h", kmh(res[k].top));
        CHECK(res[k].t40 > t40_lo[k] && res[k].t40 < t40_hi[k], "0-40 %.2f s", res[k].t40);
    }
    for (int k = 1; k < 4; ++k) {
        CHECK(res[k].top > res[k - 1].top + 2.0, "top speed tier order %d", k);
        CHECK(res[k].t40 < res[k - 1].t40, "0-40 tier order %d: %.2f vs %.2f", k, res[k].t40, res[k - 1].t40);
        if (k >= 2) CHECK(res[k].t50 < res[k - 1].t50, "0-50 tier order %d", k);
    }
}

// ================================================================== c =======
struct CornerResult { double lean = 0, alat = 0, lean_sd = 0, tel_alat = 0, speed = 0; bool crashed = false; };
CornerResult run_corner(BikePreset p, double steer, double v) {
    Rig r(make_preset(p));
    r.place(v);
    BikeInput in;
    CornerResult res;
    double sl = 0, sa = 0, sl2 = 0, st = 0, sv = 0;
    int n = 0;
    for (int i = 0; i < 13 * 240; ++i) {
        const BikeTelemetry& t0 = r.sim.telemetry();
        in.throttle = cruise_throttle(t0, v);
        in.steer = r.t > 3.0 ? steer : 0.0;
        const BikeTelemetry& t = r.step(in);
        if (t.crashed) { res.crashed = true; break; }
        if (r.t > 10.0) {
            sl += t.lean_angle; sl2 += t.lean_angle * t.lean_angle;
            sa += t.forward_speed * t.yaw_rate; st += t.accel_lat; sv += t.forward_speed;
            ++n;
        }
    }
    if (n > 0) {
        res.lean = sl / n; res.alat = sa / n; res.tel_alat = st / n; res.speed = sv / n;
        res.lean_sd = std::sqrt(std::fmax(0.0, sl2 / n - res.lean * res.lean));
    }
    return res;
}
void test_corner() {
    std::printf("\n[c] steady cornering (steer 0.5 @ 40 km/h, last 3 s of 10 s)\n");
    std::printf("    %-18s %9s %9s %10s %10s %9s %9s\n", "bike", "leanR", "leanL", "v*yaw", "g*tan", "err%", "lean_sd");
    for (BikePreset p : kPresets) {
        double v = 40 / 3.6;
        CornerResult R = run_corner(p, 0.5, v), L = run_corner(p, -0.5, v);
        double expect = G * std::tan(R.lean);
        double err = (R.alat - expect) / expect;
        std::printf("    %-18s %9.2f %9.2f %10.3f %10.3f %9.1f %9.3f\n", make_preset(p).name, R.lean / kDeg, L.lean / kDeg,
                    R.alat, expect, err * 100, R.lean_sd / kDeg);
        CHECK(!R.crashed && !L.crashed, "crashed");
        CHECK(R.lean > 12 * kDeg && R.lean < 35 * kDeg, "lean %.2f", R.lean / kDeg);
        CHECK(R.lean_sd < 1.0 * kDeg, "lean not steady: sd %.3f deg", R.lean_sd / kDeg);
        CHECK(std::fabs(err) < 0.15, "lat accel %.3f vs g*tan(lean) %.3f", R.alat, expect);
        CHECK(std::fabs(R.tel_alat - R.alat) < 0.15 * R.alat, "telemetry accel_lat %.3f vs %.3f", R.tel_alat, R.alat);
        CHECK(std::fabs(R.lean + L.lean) < 1.0 * kDeg, "asymmetric: %.3f vs %.3f", R.lean / kDeg, L.lean / kDeg);
        CHECK(std::fabs(R.alat + L.alat) < 0.05 * R.alat, "asymmetric lat accel");
        CHECK(std::fabs(R.speed - v) < 1.0, "speed %.2f", R.speed);
    }
}

// ================================================================== d =======
void test_slalom() {
    std::printf("\n[d] slalom (steer +-0.7 every 1.5 s @ 40 km/h) + countersteer\n");
    std::printf("    %-18s %9s %9s %12s %12s\n", "bike", "leanMax", "leanMin", "cs_steer_deg", "t_lean5_s");
    for (BikePreset p : kPresets) {
        Rig r(make_preset(p));
        double v = 40 / 3.6;
        r.place(v);
        BikeInput in;
        double lmax = 0, lmin = 0, cs_min = 0, t_lean5 = -1;
        bool crashed = false;
        for (int i = 0; i < 15 * 240; ++i) {
            in.throttle = cruise_throttle(r.sim.telemetry(), v);
            double tt = r.t - 3.0;
            in.steer = tt < 0 ? 0.0 : ((static_cast<int>(tt / 1.5) % 2 == 0) ? 0.7 : -0.7);
            const BikeTelemetry& t = r.step(in);
            if (t.crashed) { crashed = true; break; }
            lmax = std::fmax(lmax, t.lean_angle); lmin = std::fmin(lmin, t.lean_angle);
            if (tt > 0 && tt < 0.4) cs_min = std::fmin(cs_min, t.steer_angle);
            if (tt > 0 && t_lean5 < 0 && t.lean_angle > 5 * kDeg) t_lean5 = tt;
        }
        std::printf("    %-18s %9.2f %9.2f %12.3f %12.3f\n", r.spec.name, lmax / kDeg, lmin / kDeg, cs_min / kDeg, t_lean5);
        CHECK(!crashed, "crashed in slalom");
        CHECK(lmax > 12 * kDeg && lmin < -12 * kDeg, "lean range %.1f..%.1f", lmin / kDeg, lmax / kDeg);
        CHECK(cs_min < -0.15 * kDeg, "no countersteer: min steer %.3f deg", cs_min / kDeg);
        CHECK(t_lean5 > 0 && t_lean5 < 1.0, "lean response %.3f s", t_lean5);
    }
}

// ================================================================== e =======
struct BrakeResult { double dist = 0, time = 0, peak = 0; bool crashed = false; };
BrakeResult run_brake(BikePreset p, Surface surf) {
    Rig r(make_preset(p));
    r.g.base = Surface::DryAsphalt;
    const double v0 = 50 / 3.6;
    r.g.strips.push_back({40.0, 1e9, surf});
    r.place(v0);
    BikeInput in;
    BrakeResult res;
    // ride to the test surface at 50 km/h
    while (r.dist() < 45.0) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
    in.throttle = 0; in.regen_level = 0;
    double s0 = r.dist(), t0 = r.t, lf = 0, lr = 0;
    const double fz_r0 = (r.spec.bike_mass + r.spec.rider.mass) * G * r.spec.geo.com_rear_bias;
    in.body_fore = -0.6;                                    // rider braces rearward
    for (int i = 0; i < 20 * 240; ++i) {
        const BikeTelemetry& t = r.sim.telemetry();
        // threshold braking: back off on lock-up / rear lift
        if (t.wheel[0].slip_ratio < -0.13 || t.wheel[0].locked || t.wheel[1].load < 0.10 * fz_r0) lf -= 8.0 * DT;
        else lf += 4.0 * DT;
        if (t.wheel[1].slip_ratio < -0.13 || t.wheel[1].locked) lr -= 8.0 * DT; else lr += 4.0 * DT;
        lf = clampd(lf, 0, 1); lr = clampd(lr, 0, 1);
        in.front_brake = lf; in.rear_brake = lr;
        const BikeTelemetry& tn = r.step(in);
        res.peak = std::fmax(res.peak, -tn.accel_long);
        if (tn.crashed) { res.crashed = true; break; }
        if (tn.forward_speed < 0.3) break;
    }
    res.dist = r.dist() - s0;
    res.time = r.t - t0;
    return res;
}
void test_brake() {
    std::printf("\n[e] braking 50->0 km/h (threshold-braking rider)\n");
    std::printf("    %-18s %9s %9s %9s   (dist m / mean g)\n", "bike", "dry", "wet", "paint");
    for (BikePreset p : kPresets) {
        BrakeResult d = run_brake(p, Surface::DryAsphalt), w = run_brake(p, Surface::WetAsphalt), pm = run_brake(p, Surface::PaintMetal);
        const double v0 = 50 / 3.6;
        std::printf("    %-18s %5.1f/%4.2f %5.1f/%4.2f %5.1f/%4.2f\n", make_preset(p).name, d.dist, v0 * v0 / (2 * d.dist * G),
                    w.dist, v0 * v0 / (2 * w.dist * G), pm.dist, v0 * v0 / (2 * pm.dist * G));
        CHECK(!d.crashed && !w.crashed && !pm.crashed, "crashed while braking (%d %d %d)", d.crashed, w.crashed, pm.crashed);
        if (p == BikePreset::DiyHub1000W) {
            // weak brakes: brake-limited, not grip-limited
            CHECK(d.dist > 14 && d.dist < 40, "diy dry distance %.1f", d.dist);
            CHECK(pm.dist > d.dist, "paint not longer than dry");
        } else {
            CHECK(d.dist > 9 && d.dist < 14, "dry distance %.1f", d.dist);
            CHECK(w.dist > d.dist * 1.1 && w.dist < 26, "wet distance %.1f (dry %.1f)", w.dist, d.dist);
            CHECK(pm.dist > w.dist * 1.2 && pm.dist < 55, "paint distance %.1f (wet %.1f)", pm.dist, w.dist);
        }
    }
    // stoppie / rear unload under full front brake on dry asphalt
    for (BikePreset p : {BikePreset::LightEmoto6kW, BikePreset::Apex60kW}) {
        Rig r(make_preset(p));
        const double v0 = 50 / 3.6;
        r.place(v0);
        BikeInput in;
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
        in.throttle = 0; in.front_brake = 1.0; in.body_fore = 0.5;
        const double fz_r0 = (r.spec.bike_mass + r.spec.rider.mass) * G * r.spec.geo.com_rear_bias;
        double min_load = 1e9, min_pitch = 0;
        bool lifted = false;
        for (int i = 0; i < 360; ++i) {
            const BikeTelemetry& t = r.step(in);
            if (t.forward_speed < 2.0 || t.crashed) break;
            if (i > 24) min_load = std::fmin(min_load, t.wheel[1].load);
            if (!t.wheel[1].grounded && i > 24) lifted = true;
            min_pitch = std::fmin(min_pitch, t.pitch_angle);
        }
        std::printf("    stoppie %-14s rear load min %.0f N (static %.0f), lifted=%d, min pitch %.1f deg\n", r.spec.name,
                    min_load, fz_r0, lifted, min_pitch / kDeg);
        CHECK(lifted || min_load < 0.35 * fz_r0, "rear not unloaded: %.0f of %.0f N", min_load, fz_r0);
        CHECK(min_pitch < -1.0 * kDeg, "no dive/pitch: %.2f", min_pitch / kDeg);
    }
    // front lock on paint
    {
        Rig r(make_preset(BikePreset::LightEmoto6kW));
        r.g.strips.push_back({30.0, 1e9, Surface::PaintMetal});
        const double v0 = 50 / 3.6;
        r.place(v0);
        BikeInput in;
        while (r.dist() < 34.0) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
        in.throttle = 0; in.front_brake = 1.0;
        bool locked = false;
        double t_lock = -1, t0 = r.t;
        for (int i = 0; i < 240; ++i) {
            const BikeTelemetry& t = r.step(in);
            if (t.wheel[0].locked && !locked) { locked = true; t_lock = r.t - t0; }
        }
        std::printf("    front lock on paint: locked=%d after %.3f s\n", locked, t_lock);
        CHECK(locked && t_lock < 0.5, "front did not lock on paint");
    }
}

// ================================================================== f =======
void test_wheelie() {
    std::printf("\n[f] wheelies\n");
    const double v0 = 20 / 3.6;
    // --- power wheelie + balance-point hold (Apex, Full map)
    {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.place(v0);
        // The test rider's PD below counts on closed-throttle regen to help
        // bring the front down; regen tapers out above 95-98 % SoC (v2).
        r.sim.set_state_of_charge(0.90);
        BikeInput in;
        in.power_map = PowerMap::Full;
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
        double t0 = r.t, t30 = -1;
        in.body_fore = -1.0;
        const double target = 60 * kDeg;
        bool holding = false, crashed = false;
        double hold_t0 = 0, pmin = 1e9, pmax = -1e9, psum = 0, max_lean = 0, vsum = 0;
        int n = 0;
        for (int i = 0; i < 12 * 240; ++i) {
            const BikeTelemetry& t = r.sim.telemetry();
            double pitch_rate = r.cs.ang_vel.x * 1.0;       // heading stays ~ -z in this test
            if (!holding) {
                in.throttle = 1.0; in.rear_brake = 0;
                if (t.pitch_angle > 15 * kDeg) { holding = true; hold_t0 = r.t; }
            }
            if (holding) {
                // test-side PD on throttle / rear brake around the balance point
                double u = 0.15 + 2.5 * (target - t.pitch_angle) - 0.9 * pitch_rate;
                in.throttle = clampd(u, 0, 1);
                in.rear_brake = clampd(-u * 0.8, 0, 1);
                // disturb the roll axis: steer input for 1 s, body lean for 1 s
                in.steer = (r.t - hold_t0 > 2.0 && r.t - hold_t0 < 3.0) ? 0.5 : 0.0;
                in.body_lat = (r.t - hold_t0 > 3.5 && r.t - hold_t0 < 4.5) ? -1.0 : 0.0;
            }
            const BikeTelemetry& tn = r.step(in);
            if (t30 < 0 && tn.pitch_angle > 30 * kDeg) t30 = r.t - t0;
            if (tn.crashed) { crashed = true; std::printf("    crash: %s at t=%.2f pitch %.1f\n", crash_name(tn.crash_reason), r.t - t0, tn.pitch_angle / kDeg); break; }
            if (holding && r.t - hold_t0 > 1.0 && r.t - hold_t0 <= 6.0) {
                pmin = std::fmin(pmin, tn.pitch_angle); pmax = std::fmax(pmax, tn.pitch_angle);
                psum += tn.pitch_angle; vsum += tn.forward_speed; ++n;
                max_lean = std::fmax(max_lean, std::fabs(tn.lean_angle));
            }
            if (holding && r.t - hold_t0 > 6.0) break;
        }
        double pmean = n ? psum / n : 0;
        std::printf("    apex: pitch>30deg after %.2f s; hold 5 s: pitch mean %.1f (min %.1f, max %.1f) deg, |lean| max %.2f deg, mean speed %.1f km/h\n",
                    t30, pmean / kDeg, pmin / kDeg, pmax / kDeg, max_lean / kDeg, n ? kmh(vsum / n) : 0);
        CHECK(t30 > 0 && t30 < 2.0, "no power wheelie within 2 s (t30=%.2f)", t30);
        CHECK(!crashed, "crashed while holding the wheelie");
        CHECK(n >= 5 * 240 - 2, "hold phase too short (%d samples)", n);
        CHECK(pmean > 55 * kDeg && pmean < 65 * kDeg, "mean pitch %.1f", pmean / kDeg);
        CHECK(pmin > 45 * kDeg && pmax < 75 * kDeg, "pitch excursion %.1f..%.1f", pmin / kDeg, pmax / kDeg);
        CHECK(max_lean < 12 * kDeg && max_lean > 0.2 * kDeg, "roll during wheelie %.2f deg", max_lean / kDeg);
    }
    // --- throttle pinned, no brake -> loop-out
    {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.place(v0);
        BikeInput in;
        in.power_map = PowerMap::Full;
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
        in.throttle = 1; in.body_fore = -1;
        bool crashed = false, tail = false;
        CrashReason why = CrashReason::None;
        double tc = 0, t0 = r.t, pmax = 0;
        for (int i = 0; i < 5 * 240; ++i) {
            const BikeTelemetry& t = r.step(in);
            pmax = std::fmax(pmax, t.pitch_angle);
            tail = tail || t.tail_contact;
            if (t.crashed && !crashed) { crashed = true; why = t.crash_reason; tc = r.t - t0; }
        }
        std::printf("    apex pinned: crash=%s at %.2f s, max pitch %.1f deg, tail_contact=%d, finite=%d\n", crash_name(why), tc,
                    pmax / kDeg, tail, r.finite());
        CHECK(crashed && why == CrashReason::LoopOut, "expected loop-out, got %s", crash_name(why));
        CHECK(r.finite(), "state blew up after the crash");
    }
    // --- every map can lift the front with the rider's weight back (Apex)
    for (PowerMap m : {PowerMap::Eco, PowerMap::Street, PowerMap::Race}) {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.place(v0);
        BikeInput in;
        in.power_map = m;
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
        in.throttle = 1; in.body_fore = -1;
        double pmax = 0;
        for (int i = 0; i < 3 * 240; ++i) {
            const BikeTelemetry& t = r.step(in);
            pmax = std::fmax(pmax, t.pitch_angle);
            if (t.crashed) break;
        }
        std::printf("    apex map %d: max pitch %.1f deg\n", static_cast<int>(m), pmax / kDeg);
        CHECK(pmax > 20 * kDeg, "map %d cannot wheelie (max pitch %.1f)", static_cast<int>(m), pmax / kDeg);
    }
    // --- optional wheelie_assist: pinned throttle must not loop out
    {
        BikeSpec spec = make_preset(BikePreset::Apex60kW);
        spec.assist.wheelie_assist = 1.0;
        Rig r(spec);
        r.place(v0);
        BikeInput in;
        in.power_map = PowerMap::Full;
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
        in.throttle = 1; in.body_fore = -1;
        double pmax = 0, pend = 0;
        bool crashed = false;
        for (int i = 0; i < 5 * 240; ++i) {
            const BikeTelemetry& t = r.step(in);
            pmax = std::fmax(pmax, t.pitch_angle); pend = t.pitch_angle;
            if (t.crashed) { crashed = true; break; }
        }
        std::printf("    apex pinned + wheelie_assist=1: max pitch %.1f deg, pitch after 5 s %.1f deg, crashed=%d, speed %.0f km/h\n", pmax / kDeg,
                    pend / kDeg, crashed, kmh(r.sim.telemetry().forward_speed));
        CHECK(!crashed, "wheelie assist failed to prevent the loop-out");
        CHECK(pmax > 20 * kDeg && pmax < 85 * kDeg, "assisted wheelie max pitch %.1f", pmax / kDeg);
    }
    // --- tier 1 must not power-wheelie on throttle alone
    {
        Rig r(make_preset(BikePreset::DiyHub1000W));
        r.place(10 / 3.6);
        BikeInput in;
        in.power_map = PowerMap::Full;
        in.throttle = 1;
        double pmax = 0, fmin = 1e9;
        for (int i = 0; i < 6 * 240; ++i) {
            const BikeTelemetry& t = r.step(in);
            pmax = std::fmax(pmax, t.pitch_angle);
            if (i > 60) fmin = std::fmin(fmin, t.wheel[0].load);
        }
        std::printf("    diy pinned: max pitch %.2f deg, min front load %.0f N\n", pmax / kDeg, fmin);
        CHECK(pmax < 6 * kDeg, "tier-1 wheelied: %.1f deg", pmax / kDeg);
        CHECK(fmin > 50, "tier-1 front wheel unloaded (%.0f N)", fmin);
    }
}

// ================================================================== g =======
struct SurfResult { double lat = 0, acc = 0; bool assisted_crash = false; double assisted_lat = 0; };
// path-normal (centripetal) acceleration from two successive velocities
double centripetal(const Vec3& v0, const Vec3& v1) {
    double ax = (v1.x - v0.x) / DT, az = (v1.z - v0.z) / DT;
    double sp = std::hypot(v1.x, v1.z);
    if (sp < 0.5) return 0;
    return std::fabs(ax * v1.z - az * v1.x) / sp;
}
SurfResult run_surface(TireType tire, Surface surf) {
    SurfResult res;
    BikeSpec spec = make_preset(BikePreset::Emoto20kW);
    spec.wheel[0].tire = spec.wheel[1].tire = tire;
    // default assists: full stick must stay rideable on every surface
    {
        Rig r(spec);
        r.g.base = surf;
        const double v = 10.0;
        r.place(v);
        BikeInput in;
        double sum = 0, tc = 1.0; int n = 0;
        for (int i = 0; i < 12 * 240; ++i) {
            // rider holds speed but feathers the throttle when the rear spins up
            const BikeTelemetry& tp = r.sim.telemetry();
            tc = clampd(tc + (tp.wheel[1].slip_ratio > 0.2 ? -6.0 : 2.0) * DT, 0.0, 1.0);
            in.throttle = cruise_throttle(tp, v) * tc;
            in.steer = clampd((r.t - 2.0) / 4.0, 0.0, 1.0);
            Vec3 v0 = r.cs.lin_vel;
            const BikeTelemetry& t = r.step(in);
            if (t.crashed) { res.assisted_crash = true; break; }
            if (r.t > 9.0) { sum += centripetal(v0, r.cs.lin_vel); ++n; }
        }
        res.assisted_lat = n ? sum / n : 0;
    }
    spec.assist.max_lean_deg = 62;
    spec.assist.grip_lean_margin = 0;       // raw: lean until the tyres let go
    // lateral: ramp the stick, record the best 0.5 s-averaged lateral acceleration
    {
        Rig r(spec);
        r.g.base = surf;
        const double v = 10.0;
        r.place(v);
        BikeInput in;
        std::vector<double> buf;
        for (int i = 0; i < 14 * 240; ++i) {
            in.throttle = cruise_throttle(r.sim.telemetry(), v);
            in.steer = clampd((r.t - 2.0) / 9.0, 0.0, 1.0);
            Vec3 v0 = r.cs.lin_vel;
            const BikeTelemetry& t = r.step(in);
            if (t.crashed) break;
            buf.push_back(centripetal(v0, r.cs.lin_vel));
            if (buf.size() >= 120) {
                double s = 0;
                for (size_t k = buf.size() - 120; k < buf.size(); ++k) s += buf[k];
                res.lat = std::fmax(res.lat, s / 120);
            }
        }
    }
    // traction: pinned from 18 km/h, best 0.4 s-averaged forward acceleration
    {
        Rig r(spec);
        r.g.base = surf;
        const double v = 5.0;
        r.place(v);
        BikeInput in;
        in.power_map = PowerMap::Full;
        in.body_fore = 1.0;
        std::vector<double> buf;
        for (int i = 0; i < 5 * 240; ++i) {
            const BikeTelemetry& t0 = r.sim.telemetry();
            in.throttle = r.t < 1.5 ? cruise_throttle(t0, v) : launch_throttle(t0);
            const BikeTelemetry& t = r.step(in);
            if (t.crashed) break;
            if (r.t < 1.5) continue;
            buf.push_back(t.accel_long);
            if (buf.size() >= 96) {
                double s = 0;
                for (size_t k = buf.size() - 96; k < buf.size(); ++k) s += buf[k];
                res.acc = std::fmax(res.acc, s / 96);
            }
        }
    }
    return res;
}
void test_surfaces() {
    std::printf("\n[g] surface matrix (20 kW bike; raw max sustained lateral g / drive g; last column: steady lateral g at full stick with default assists)\n");
    std::printf("    %-12s | %-13s | %-13s | %-13s | mu_eff(knobby)\n", "surface", "slick", "dual-sport", "knobby");
    const int NS = static_cast<int>(Surface::Count);
    SurfResult res[3][16];
    for (int s = 0; s < NS; ++s) {
        for (int t = 0; t < 3; ++t) res[t][s] = run_surface(static_cast<TireType>(t), static_cast<Surface>(s));
        const SurfaceParams& sp = surface_params(static_cast<Surface>(s));
        std::printf("    %-12s | %5.2f / %5.2f | %5.2f / %5.2f | %5.2f / %5.2f | %.2f\n", sp.name, res[0][s].lat / G, res[0][s].acc / G,
                    res[1][s].lat / G, res[1][s].acc / G, res[2][s].lat / G, res[2][s].acc / G,
                    sp.mu_lat * tire_surface_grip(TireType::Knobby, static_cast<Surface>(s)));
        std::printf("    %-12s   assisted full stick: %.2f / %.2f / %.2f g, crash %d%d%d\n", "", res[0][s].assisted_lat / G, res[1][s].assisted_lat / G,
                    res[2][s].assisted_lat / G, res[0][s].assisted_crash, res[1][s].assisted_crash, res[2][s].assisted_crash);
        // Rideability claim: full stick with default assists never crashes, for
        // knobbies everywhere and for road/dual tyres on anything firmer than
        // mud or sand (there they cannot even hold the test speed: drive-limited).
        const bool soft = static_cast<Surface>(s) == Surface::Mud || static_cast<Surface>(s) == Surface::Sand;
        for (int t = 0; t < 3; ++t)
            if (t == 2 || !soft) CHECK(!res[t][s].assisted_crash, "%s tyre %d: crashed at full stick with default assists", sp.name, t);
    }
    // ordering must follow the effective friction wherever it differs clearly
    for (int t = 0; t < 3; ++t) {
        for (int a = 0; a < NS; ++a)
            for (int b = 0; b < NS; ++b) {
                Surface sa = static_cast<Surface>(a), sb = static_cast<Surface>(b);
                TireType tt = static_cast<TireType>(t);
                double ma = surface_params(sa).mu_lat * tire_surface_grip(tt, sa);
                double mb = surface_params(sb).mu_lat * tire_surface_grip(tt, sb);
                if (ma > mb * 1.15)
                    CHECK(res[t][a].lat > res[t][b].lat, "tyre %d lateral: %s (%.2f g) should beat %s (%.2f g)", t,
                          surface_params(sa).name, res[t][a].lat / G, surface_params(sb).name, res[t][b].lat / G);
                double la = surface_params(sa).mu_long * tire_surface_grip(tt, sa);
                double lb = surface_params(sb).mu_long * tire_surface_grip(tt, sb);
                // sinkage drag eats traction on soft ground: only compare when it cannot flip the order
                if (la > lb * 1.25 && surface_params(sa).sinkage <= surface_params(sb).sinkage)
                    CHECK(res[t][a].acc > res[t][b].acc, "tyre %d traction: %s (%.2f g) should beat %s (%.2f g)", t,
                          surface_params(sa).name, res[t][a].acc / G, surface_params(sb).name, res[t][b].acc / G);
            }
    }
    const int S = 0, K = 2;
    auto idx = [](Surface s) { return static_cast<int>(s); };
    for (Surface s : {Surface::Mud, Surface::Gravel}) {
        CHECK(res[K][idx(s)].lat > res[S][idx(s)].lat * 1.1, "knobby should out-corner slick on %s", surface_params(s).name);
        CHECK(res[K][idx(s)].acc > res[S][idx(s)].acc * 1.1, "knobby should out-drive slick on %s", surface_params(s).name);
    }
    CHECK(res[S][idx(Surface::DryAsphalt)].lat > res[K][idx(Surface::DryAsphalt)].lat * 1.03, "slick should out-corner knobby on dry asphalt");
    for (int s = 0; s < NS; ++s) {
        const SurfaceParams& sp = surface_params(static_cast<Surface>(s));
        double mu = sp.mu_lat * tire_surface_grip(TireType::Knobby, static_cast<Surface>(s));
        CHECK(res[K][s].lat > 0.6 * mu * G && res[K][s].lat < 1.05 * mu * G, "%s: lateral %.2f g vs mu %.2f", sp.name, res[K][s].lat / G, mu);
        CHECK(res[K][s].acc > 0.05 * G, "%s: cannot accelerate (%.2f g)", sp.name, res[K][s].acc / G);
    }
}

// ================================================================== h =======
struct WhoopResult { double load_sd = 0, air_frac = 0, travel_sd = 0; bool crashed = false; };
WhoopResult run_whoops(double rear_unsprung, double amp = 0.05, double pitch_len = 2.0) {
    BikeSpec spec = make_preset(BikePreset::LightEmoto6kW);
    spec.wheel[1].unsprung_mass = rear_unsprung;
    Rig r(spec);
    r.g.base = Surface::Hardpack;
    r.g.whoop_amp = amp; r.g.whoop_len = pitch_len; r.g.whoop_s0 = 20; r.g.whoop_s1 = 100;
    const double v = 30 / 3.6;
    r.place(v);
    BikeInput in;
    WhoopResult res;
    double s1 = 0, s2 = 0, x1 = 0, x2 = 0;
    int n = 0, air = 0;
    while (r.dist() < 90 && r.t < 30) {
        in.throttle = cruise_throttle(r.sim.telemetry(), v);
        const BikeTelemetry& t = r.step(in);
        if (t.crashed) { res.crashed = true; break; }
        if (r.dist() > 30) {
            s1 += t.wheel[1].load; s2 += t.wheel[1].load * t.wheel[1].load;
            x1 += t.wheel[1].susp_travel; x2 += t.wheel[1].susp_travel * t.wheel[1].susp_travel;
            if (!t.wheel[1].grounded) ++air;
            ++n;
        }
    }
    if (n) {
        double m = s1 / n;
        res.load_sd = std::sqrt(std::fmax(0.0, s2 / n - m * m));
        res.air_frac = static_cast<double>(air) / n;
        double mx = x1 / n;
        res.travel_sd = std::sqrt(std::fmax(0.0, x2 / n - mx * mx));
    }
    return res;
}
void test_unsprung() {
    std::printf("\n[h] unsprung mass over whoops (5 cm amplitude, 2 m pitch, 30 km/h)\n");
    WhoopResult a = run_whoops(9.0), b = run_whoops(17.0);
    std::printf("    rear unsprung  9 kg: load sd %.0f N, airborne %.1f %%, travel sd %.1f mm\n", a.load_sd, a.air_frac * 100, a.travel_sd * 1000);
    std::printf("    rear unsprung 17 kg: load sd %.0f N, airborne %.1f %%, travel sd %.1f mm\n", b.load_sd, b.air_frac * 100, b.travel_sd * 1000);
    CHECK(!a.crashed && !b.crashed, "crashed in the whoops");
    // big whoops throw the whole bike around, so the unsprung effect is modest here: direction only
    CHECK(b.load_sd > a.load_sd, "heavier hub should increase load variation: %.0f vs %.0f", b.load_sd, a.load_sd);
    CHECK(b.air_frac >= a.air_frac, "heavier hub should not spend less time airborne");
    // washboard near the wheel-hop frequency: the chassis barely moves, the wheel has to follow
    WhoopResult c = run_whoops(9.0, 0.008, 0.6), e = run_whoops(17.0, 0.008, 0.6);
    std::printf("    washboard (8 mm, 0.6 m):  9 kg load sd %.0f N, airborne %.1f %% | 17 kg load sd %.0f N, airborne %.1f %%\n", c.load_sd,
                c.air_frac * 100, e.load_sd, e.air_frac * 100);
    CHECK(!c.crashed && !e.crashed, "crashed on the washboard");
    CHECK(e.load_sd > c.load_sd * 1.10, "washboard: heavier hub should increase load variation: %.0f vs %.0f", e.load_sd, c.load_sd);
}

// ================================================================== i =======
struct JumpResult {
    bool airborne = false, crashed = false, bottomed = false;
    double air_max = 0, impact = 0, dq = 0, bottom_force = 0;
    CrashReason why = CrashReason::None;
};
// mode: 0 neutral, 1 throttle in the air, 2 rear brake in the air
JumpResult run_jump(BikePreset p, int mode, double v, double ramp_len, double slope, double body_fore = 0.0) {
    Rig r(make_preset(p));
    r.g.ramp_s0 = 30; r.g.ramp_len = ramp_len; r.g.ramp_slope = slope;
    r.place(v);
    BikeInput in;
    in.power_map = PowerMap::Full;
    in.regen_level = 0;                 // regen with a closed throttle is a rear brake in the air
    in.body_fore = body_fore;
    JumpResult res;
    double q0 = 0, t_air0 = -1;
    bool measured = false;
    while (r.t < 12) {
        const BikeTelemetry& t0 = r.sim.telemetry();
        in.throttle = cruise_throttle(t0, v);
        in.rear_brake = 0;
        if (t0.airborne) {
            in.throttle = 0.0;
            if (mode == 1) in.throttle = 1.0;
            if (mode == 2) in.rear_brake = 1.0;
        }
        if (res.airborne && !t0.airborne && r.t - t_air0 > 0.3) in.throttle = 0;   // roll out after landing
        const BikeTelemetry& t = r.step(in);
        if (t.airborne && r.dist() > 30) {
            if (t_air0 < 0) { t_air0 = r.t; q0 = r.cs.ang_vel.x; }
            res.airborne = true;
            res.air_max = std::fmax(res.air_max, t.air_time);
            if (!measured && r.t - t_air0 >= 0.25) { res.dq = r.cs.ang_vel.x - q0; measured = true; }
        }
        res.impact = std::fmax(res.impact, t.landing_impact);
        for (int w = 0; w < 2; ++w) {
            if (t.wheel[w].bottomed && res.airborne) res.bottomed = true;
            res.bottom_force = std::fmax(res.bottom_force, t.wheel[w].bottom_out_force);
        }
        if (t.crashed) { res.crashed = true; res.why = t.crash_reason; break; }
        if (res.airborne && !t.airborne && r.t - t_air0 > 2.5) break;
    }
    return res;
}
void test_jump() {
    std::printf("\n[i] jump (kicker ramp), in-air throttle / rear-brake pitch control\n");
    const double v = 30 / 3.6;
    JumpResult n = run_jump(BikePreset::LightEmoto6kW, 0, v, 3.0, 0.25);
    JumpResult th = run_jump(BikePreset::LightEmoto6kW, 1, v, 3.0, 0.25);
    JumpResult br = run_jump(BikePreset::LightEmoto6kW, 2, v, 3.0, 0.25);
    std::printf("    neutral : air %.2f s, landing %.2f m/s, d(pitch rate) %+.3f rad/s, crash=%s\n", n.air_max, n.impact, n.dq, crash_name(n.why));
    std::printf("    throttle: air %.2f s, landing %.2f m/s, d(pitch rate) %+.3f rad/s\n", th.air_max, th.impact, th.dq);
    std::printf("    brake   : air %.2f s, landing %.2f m/s, d(pitch rate) %+.3f rad/s\n", br.air_max, br.impact, br.dq);
    CHECK(n.airborne && n.air_max > 0.3, "air time %.3f", n.air_max);
    CHECK(n.impact > 1.0, "landing impact %.2f", n.impact);
    CHECK(!n.crashed, "neutral jump crashed (%s)", crash_name(n.why));
    CHECK(th.dq > n.dq + 0.15, "throttle should pitch up: %.3f vs %.3f", th.dq, n.dq);
    CHECK(br.dq < n.dq - 0.15, "rear brake should pitch down: %.3f vs %.3f", br.dq, n.dq);
    // hard case: short-travel tier-1 bike off a bigger kicker, rider's weight back
    JumpResult h = run_jump(BikePreset::DiyHub1000W, 0, 36 / 3.6, 5.0, 0.36, -0.3);
    std::printf("    hard (diy): air %.2f s, landing %.2f m/s, bottomed=%d (%.0f N), crash=%s\n", h.air_max, h.impact, h.bottomed,
                h.bottom_force, crash_name(h.why));
    CHECK(h.airborne && h.impact > n.impact * 0.8 && h.impact > 2.0, "hard landing impact %.2f", h.impact);
    CHECK(h.bottomed && h.bottom_force > 500, "hard landing should bottom out");
}

// ================================================================== j =======
void test_powertrain() {
    std::printf("\n[j] powertrain\n");
    for (BikePreset p : kPresets) {
        Rig r(make_preset(p));
        r.place();
        BikeInput in;
        in.power_map = PowerMap::Full;
        in.body_fore = 0.8;
        for (int i = 0; i < 240; ++i) r.step(in);
        double v_rest = r.sim.telemetry().battery_voltage, v_min = v_rest, p_max = 0, over = 0, i_max = 0, tq_max = 0;
        for (int i = 0; i < 8 * 240; ++i) {
            in.throttle = launch_throttle(r.sim.telemetry());
            const BikeTelemetry& t = r.step(in);
            v_min = std::fmin(v_min, t.battery_voltage);
            p_max = std::fmax(p_max, t.power_kw);
            i_max = std::fmax(i_max, t.battery_current);
            tq_max = std::fmax(tq_max, t.wheel_torque);
            over = std::fmax(over, t.power_kw * 1000 - r.spec.power.battery_amps_max * t.battery_voltage);
        }
        std::printf("    %-18s V rest %.1f -> min %.1f, peak %.1f kW, %.0f A (limit %.0f), wheel torque %.0f N m, soc %.4f\n",
                    r.spec.name, v_rest, v_min, p_max, i_max, r.spec.power.battery_amps_max, tq_max, r.sim.telemetry().soc);
        CHECK(v_min < v_rest - 0.01 * v_rest, "no voltage sag: %.2f -> %.2f", v_rest, v_min);
        CHECK(over < 0.03 * r.spec.power.battery_amps_max * v_rest, "power above the battery limit by %.0f W", over);
        CHECK(i_max <= r.spec.power.battery_amps_max * 1.03, "battery current %.1f above limit", i_max);
        CHECK(p_max > 0.75 * r.spec.power.battery_amps_max * v_min * 1e-3, "never reached rated power: %.1f kW", p_max);
        CHECK(r.sim.telemetry().soc < 1.0, "soc did not drop");
    }
    // sustained overload: tier-1 hub motor on a long steep (18 %) climb
    {
        Rig r(make_preset(BikePreset::DiyHub1000W));
        r.g.grade = 0.18;
        r.place(3.0);
        BikeInput in;
        in.power_map = PowerMap::Full;
        in.throttle = 1;
        double t_derate = -1, temp_max = 0, v_end = 0;
        const double temp0 = r.sim.telemetry().motor_temp;
        for (int i = 0; i < 1500 * 240; ++i) {
            const BikeTelemetry& t = r.step(in);
            temp_max = std::fmax(temp_max, t.motor_temp);
            v_end = t.forward_speed;
            if (t.crashed) break;
            if (t.thermal_derate < 0.9 && t_derate < 0) { t_derate = r.t; }
            if (t_derate > 0 && r.t > t_derate + 60) break;
        }
        std::printf("    diy on 18 %% grade: motor %.0f -> %.0f C, derate<0.9 after %.0f s, final derate %.2f, speed %.1f km/h, soc %.2f\n",
                    temp0, temp_max, t_derate, r.sim.telemetry().thermal_derate, kmh(v_end), r.sim.telemetry().soc);
        CHECK(temp_max > temp0 + 40, "motor did not heat up: %.1f", temp_max);
        CHECK(t_derate > 30, "derate should take a while and must happen (t=%.0f)", t_derate);
        CHECK(temp_max < r.spec.power.motor_temp_limit + 2, "derating failed to protect the motor: %.1f C", temp_max);
        CHECK(!r.sim.telemetry().crashed, "crashed on the climb");
    }
    // regen
    {
        double decel[2] = {0, 0}, ib[2] = {0, 0};
        int lv[2] = {0, 3};
        for (int k = 0; k < 2; ++k) {
            Rig r(make_preset(BikePreset::LightEmoto6kW));
            const double v = 60 / 3.6;
            r.place(v);
            r.sim.set_state_of_charge(0.90);        // a full pack takes no regen (v2)
            BikeInput in;
            in.regen_level = lv[k];
            for (int i = 0; i < 720; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v); r.step(in); }
            in.throttle = 0;
            double v0 = r.sim.telemetry().forward_speed, imin = 0;
            for (int i = 0; i < 480; ++i) { const BikeTelemetry& t = r.step(in); imin = std::fmin(imin, t.battery_current); }
            decel[k] = (v0 - r.sim.telemetry().forward_speed) / 2.0;
            ib[k] = imin;
        }
        std::printf("    regen: level 0 decel %.2f m/s^2 (I %.1f A), level 3 decel %.2f m/s^2 (I %.1f A)\n", decel[0], ib[0], decel[1], ib[1]);
        CHECK(decel[1] > decel[0] + 0.3, "regen 3 should decelerate harder");
        CHECK(ib[1] < -5.0 && ib[0] > -0.01, "battery current sign: %.2f / %.2f", ib[1], ib[0]);
        CHECK(-ib[1] <= make_preset(BikePreset::LightEmoto6kW).power.regen_amps_max * 1.03, "regen current above limit");
    }
}

// ================================================================== k =======
struct Digest { ChassisState cs; double steer, rot0, rot1, soc, temp; };
Digest run_scripted(int steps) {
    Rig r(make_preset(BikePreset::Emoto20kW));
    r.g.base = Surface::Hardpack;
    r.g.whoop_amp = 0.03; r.g.whoop_len = 3.0; r.g.whoop_s0 = 40; r.g.whoop_s1 = 90;
    r.g.strips.push_back({100, 140, Surface::Gravel});
    r.place(8.0);
    BikeInput in;
    for (int i = 0; i < steps; ++i) {
        double t = i / 60.0;
        in.throttle = 0.5 + 0.4 * std::sin(0.7 * t);
        in.steer = 0.5 * std::sin(0.9 * t);
        in.front_brake = std::fmod(t, 7.0) > 6.3 ? 0.5 : 0.0;
        in.rear_brake = std::fmod(t, 5.0) > 4.6 ? 0.6 : 0.0;
        in.body_fore = 0.5 * std::sin(1.3 * t);
        in.body_lat = 0.4 * std::sin(1.1 * t);
        in.crouch = std::fmod(t, 4.0) > 3.5 ? 1.0 : 0.0;
        in.power_map = static_cast<PowerMap>((i / 600) % 4);
        r.sim.advance(1.0 / 60.0, 4, in, r.g, r.cs);
    }
    const BikeTelemetry& t = r.sim.telemetry();
    return {r.cs, r.sim.steer_angle(), r.sim.wheel_rotation(0), r.sim.wheel_rotation(1), t.soc, t.motor_temp};
}
void test_determinism() {
    std::printf("\n[k] determinism + micro-benchmark\n");
    Digest a = run_scripted(60 * 40), b = run_scripted(60 * 40);
    bool same = std::memcmp(&a, &b, sizeof(Digest)) == 0;
    std::printf("    40 s scripted ride: final pos (%.6f, %.6f, %.6f), bit-identical=%d\n", a.cs.pos.x, a.cs.pos.y, a.cs.pos.z, same);
    CHECK(same, "two identical runs diverged");
    CHECK(std::isfinite(a.cs.pos.x) && std::isfinite(a.cs.pos.z) && std::isfinite(a.steer), "non-finite");

    Rig r(make_preset(BikePreset::LightEmoto6kW));
    r.place(10.0);
    BikeInput in;
    const int N = 240 * 600;                         // 10 simulated minutes
    auto t0 = std::chrono::steady_clock::now();
    for (int i = 0; i < N; ++i) {
        in.throttle = cruise_throttle(r.sim.telemetry(), 12.0);
        in.steer = 0.4 * std::sin(i * DT * 0.8);
        r.step(in);
    }
    double sec = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
    double sps = N / sec;
    std::printf("    benchmark: %.0f sub-steps/s  = %.0fx real time at 240 Hz  (%.2f us/step)\n", sps, sps / 240.0, 1e6 / sps);
    CHECK(sps / 240.0 > 100.0, "slower than 100x real time: %.0fx", sps / 240.0);
    CHECK(!r.sim.telemetry().crashed && r.finite(), "benchmark ride crashed");
}

// ================================================================== l =======
void test_misc() {
    std::printf("\n[l] low-speed handling, rider body, robustness soak\n");
    for (BikePreset p : kPresets) {
        // pull away from rest, walking-pace full-lock circle, stop, hold
        Rig r(make_preset(p));
        r.place();
        BikeInput in;
        bool crashed = false;
        double max_lean = 0, yaw = 0;
        for (int i = 0; i < 25 * 240; ++i) {
            const BikeTelemetry& t0 = r.sim.telemetry();
            double tt = r.t;
            double vt = tt < 1 ? 0 : (tt < 16 ? 2.5 : 0.0);
            in.throttle = vt > 0 ? clampd(0.6 * (vt - t0.forward_speed), 0, 0.5) : 0;
            in.rear_brake = (tt >= 16) ? 0.5 : 0.0;
            in.front_brake = (tt >= 16) ? 0.3 : 0.0;
            in.steer = (tt > 3 && tt < 9) ? 1.0 : ((tt >= 9 && tt < 15) ? -1.0 : 0.0);
            const BikeTelemetry& t = r.step(in);
            if (t.crashed) { crashed = true; break; }
            max_lean = std::fmax(max_lean, std::fabs(t.lean_angle));
            yaw += t.yaw_rate * DT;
        }
        const BikeTelemetry& t = r.sim.telemetry();
        std::printf("    %-18s low-speed: max |lean| %.1f deg, net yaw %.0f deg, end speed %.3f m/s, crashed=%d\n", r.spec.name,
                    max_lean / kDeg, yaw / kDeg, t.speed, crashed);
        CHECK(!crashed && r.finite(), "crashed at walking pace");
        CHECK(max_lean < 25 * kDeg, "fell over at low speed: %.1f deg", max_lean / kDeg);
        CHECK(t.speed < 0.05, "did not come to rest: %.3f m/s", t.speed);
    }
    // hang-off: same stick, rider's weight inside -> more lateral g for the same bike lean
    {
        double ratio[2] = {0, 0};
        for (int k = 0; k < 2; ++k) {
            Rig r(make_preset(BikePreset::Emoto20kW));
            const double v = 40 / 3.6;
            r.place(v);
            BikeInput in;
            double sa = 0, sl = 0; int n = 0;
            for (int i = 0; i < 12 * 240; ++i) {
                in.throttle = cruise_throttle(r.sim.telemetry(), v);
                in.steer = r.t > 2 ? 0.5 : 0;
                in.body_lat = (k == 1 && r.t > 2) ? 1.0 : 0.0;
                const BikeTelemetry& t = r.step(in);
                if (r.t > 9) { sa += t.forward_speed * t.yaw_rate; sl += t.lean_angle; ++n; }
            }
            ratio[k] = (sa / n) / (G * std::tan(sl / n));
        }
        std::printf("    hang-off: lateral g / g*tan(bike lean) = %.3f neutral, %.3f hanging off\n", ratio[0], ratio[1]);
        CHECK(ratio[1] > ratio[0] * 1.04, "hanging off should add lateral g at the same bike lean");
    }
    // preload hop: crouch, then spring up -> the bike unweights
    {
        Rig r(make_preset(BikePreset::LightEmoto6kW));
        const double v = 20 / 3.6;
        r.place(v);
        BikeInput in;
        double minload = 1e9, maxload = 0;
        const double W = (r.spec.bike_mass + r.spec.rider.mass) * G;
        for (int i = 0; i < 6 * 240; ++i) {
            in.throttle = cruise_throttle(r.sim.telemetry(), v);
            in.crouch = (r.t > 3.0 && r.t < 3.45) ? 1.0 : 0.0;
            const BikeTelemetry& t = r.step(in);
            if (r.t > 3.0 && r.t < 4.2) {
                double l = t.wheel[0].load + t.wheel[1].load;
                minload = std::fmin(minload, l); maxload = std::fmax(maxload, l);
            }
        }
        std::printf("    preload hop: wheel load range %.0f..%.0f N (static %.0f), crashed=%d\n", minload, maxload, W, r.sim.telemetry().crashed);
        CHECK(maxload > 1.25 * W && minload < 0.6 * W, "preload should load then unweight the bike");
        CHECK(!r.sim.telemetry().crashed, "crashed after the hop");
    }
    // soak: pseudo-random rider on mixed terrain; must stay finite and bounded (crashes allowed)
    for (BikePreset p : kPresets) {
        Rig r(make_preset(p));
        r.g.base = Surface::Hardpack;
        r.g.whoop_amp = 0.04; r.g.whoop_len = 2.5; r.g.whoop_s0 = 30; r.g.whoop_s1 = 60;
        r.g.ramp_s0 = 80; r.g.ramp_len = 4; r.g.ramp_slope = 0.3;
        r.g.strips.push_back({100, 130, Surface::Mud});
        r.g.strips.push_back({130, 160, Surface::PaintMetal});
        r.g.strips.push_back({160, 220, Surface::Sand});
        r.place(5.0);
        BikeInput in;
        uint32_t seed = 12345u + static_cast<uint32_t>(p);
        auto rnd = [&]() { seed = seed * 1664525u + 1013904223u; return (seed >> 8) * (1.0 / 16777216.0); };
        bool ok = true;
        int crashes = 0;
        double vmax = 0;
        for (int i = 0; i < 120 * 240; ++i) {
            if (i % 96 == 0) {
                in.throttle = rnd() < 0.7 ? rnd() : 0.0;
                in.steer = rnd() < 0.5 ? 0.0 : 2.0 * rnd() - 1.0;
                in.front_brake = rnd() < 0.15 ? rnd() : 0.0;
                in.rear_brake = rnd() < 0.15 ? rnd() : 0.0;
                in.body_fore = 2.0 * rnd() - 1.0;
                in.body_lat = 2.0 * rnd() - 1.0;
                in.crouch = rnd() < 0.2 ? 1.0 : 0.0;
                in.power_map = static_cast<PowerMap>(static_cast<int>(rnd() * 4) % 4);
                in.regen_level = static_cast<int>(rnd() * 4) % 4;
            }
            const BikeTelemetry& t = r.step(in);
            vmax = std::fmax(vmax, t.speed);
            if (!r.finite() || t.speed > 90 || std::fabs(r.cs.pos.y) > 60 || std::fabs(r.cs.ang_vel.x) > 200 ||
                std::fabs(r.cs.ang_vel.y) > 200 || std::fabs(r.cs.ang_vel.z) > 200) { ok = false; break; }
            if (t.crashed && t.speed < 0.5) {       // respawn like the game would
                ++crashes;
                double z = r.cs.pos.z;
                r.cs = ChassisState{};
                r.cs.pos = {0, r.g.height(0, z) + r.spec.geo.com_height, z};
                r.sim.reset(r.cs);
            }
        }
        std::printf("    soak %-18s 120 s: finite/bounded=%d, crashes=%d, vmax %.0f km/h, travelled %.0f m\n", r.spec.name, ok, crashes,
                    kmh(vmax), r.dist());
        CHECK(ok, "state blew up (t=%.2f)", r.t);
    }
}


// ================================================================== m =======
// Phase-1 finding: from 70 km/h, front 0.6 + rear 0.2 unloaded and locked the
// rear and the bike high-sided near 20 km/h. Root cause: the lean controller
// was blind to the rear stepping out (see "steer into the slide" in
// bike_sim.cpp). A short steer tap while braking is the disturbance that used
// to trigger it; without any disturbance the run is perfectly symmetric.
struct BrakeStab {
    bool crashed = false, stopped = false;
    CrashReason why = CrashReason::None;
    double max_lean = 0, max_drift = 0, max_yaw = 0, stop_time = 0, dist = 0, rear_locked_s = 0, front_min_slip = 0, v_crash = 0;
};
BrakeStab run_brake_split(BikePreset p, Surface surf, double v0_kmh, double fb, double rb, double tap, bool host120 = false) {
    Rig r(make_preset(p));
    r.g.base = surf;
    const double v0 = v0_kmh / 3.6;
    r.place(v0);
    // Regen (default level 1) is part of the finding: on a nearly unloaded
    // rear wheel it adds to the rear brake and helps lock it. A full pack
    // takes no regen (v2), so run with some charge used.
    r.sim.set_state_of_charge(0.90);
    BikeInput in;
    for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v0); r.step(in); }
    in.throttle = 0; in.front_brake = fb; in.rear_brake = rb;
    BrakeStab res;
    const double t0 = r.t, s0 = r.dist();
    while (r.t - t0 < 14.0) {
        const double tt = r.t - t0;
        in.steer = (tt > 0.3 && tt < 0.6) ? tap : 0.0;
        double h = DT;
        if (host120) { h = 1.0 / 120.0; r.sim.advance(h, 2, in, r.g, r.cs); r.t += h; }   // as the Godot host steps it
        else r.step(in);
        const BikeTelemetry& t = r.sim.telemetry();
        res.max_lean = std::fmax(res.max_lean, std::fabs(t.lean_angle));
        if (t.speed > 2.0) res.max_drift = std::fmax(res.max_drift, std::fabs(t.drift_angle));
        if (t.speed > 5.0) res.max_yaw = std::fmax(res.max_yaw, std::fabs(t.yaw_rate));     // at speed: a snap, not the last metre
        res.front_min_slip = std::fmin(res.front_min_slip, t.wheel[0].slip_ratio);
        if (t.wheel[1].locked) res.rear_locked_s += h;
        if (t.crashed) { res.crashed = true; res.why = t.crash_reason; res.v_crash = t.speed; break; }
        if (t.speed < 0.1) { res.stopped = true; break; }
    }
    res.stop_time = r.t - t0;
    res.dist = r.dist() - s0;
    return res;
}
void test_brake_stability() {
    std::printf("\n[m] braking stability (steer tap while braking, down to a full stop)\n");
    // the reported case
    for (BikePreset p : {BikePreset::LightEmoto6kW, BikePreset::Apex60kW}) {
        for (bool host : {false, true}) {
            BrakeStab b = run_brake_split(p, Surface::DryAsphalt, 70, 0.6, 0.2, 0.2, host);
            std::printf("    %-16s 70 km/h F0.6 R0.2 tap 0.2 %s: stop %.2f s / %.1f m, rear locked %.2f s, max lean %.1f, drift %.1f deg, yaw %.2f rad/s, front slip min %.2f, crash=%s\n",
                        make_preset(p).name, host ? "(120 Hz x2)" : "(240 Hz)   ", b.stop_time, b.dist, b.rear_locked_s, b.max_lean / kDeg,
                        b.max_drift / kDeg, b.max_yaw, b.front_min_slip, crash_name(b.why));
            CHECK(!b.crashed && b.stopped, "reported case crashed (%s at %.0f km/h) or did not stop", crash_name(b.why), kmh(b.v_crash));
            CHECK(b.rear_locked_s > 0.5, "the rear should still unload and lock here (%.2f s)", b.rear_locked_s);
            // (drift limit 25 deg, was 15: the bike now answers the 0.3 s stick tap
            // at 70 km/h - 6 deg of lean instead of 3 - and with the rear wheel
            // locked the tail wags that much wider in the last metres, below
            // 10 km/h. The splits table below is the same or calmer than before.)
            CHECK(b.max_lean < 15 * kDeg && b.max_drift < 25 * kDeg, "lean %.1f / drift %.1f deg", b.max_lean / kDeg, b.max_drift / kDeg);
            CHECK(b.front_min_slip > -0.5, "front wheel locked (slip %.2f)", b.front_min_slip);
        }
    }
    // front/rear splits, all bikes, dry asphalt
    const double splits[][2] = {{0.6, 0.2}, {0.5, 0.5}, {0.3, 0.7}, {0.4, 0.0}, {0.6, 0.6}, {0.2, 1.0}};
    std::printf("    %-18s", "dry 70 km/h");
    for (const auto& sp : splits) std::printf("  F%.1f/R%.1f     ", sp[0], sp[1]);
    std::printf("  (worst of tap +0.2 / -0.5: max lean / max drift, deg)\n");
    for (BikePreset p : kPresets) {
        std::printf("    %-18s", make_preset(p).name);
        for (const auto& sp : splits) {
            double lean = 0, drift = 0;
            for (double tap : {0.2, -0.5}) {
                BrakeStab b = run_brake_split(p, Surface::DryAsphalt, 70, sp[0], sp[1], tap);
                lean = std::fmax(lean, b.max_lean); drift = std::fmax(drift, b.max_drift);
                CHECK(!b.crashed, "%s F%.1f R%.1f tap %.1f: %s at %.0f km/h", make_preset(p).name, sp[0], sp[1], tap, crash_name(b.why), kmh(b.v_crash));
                CHECK(b.stopped, "%s F%.1f R%.1f tap %.1f: did not stop (%.1f s)", make_preset(p).name, sp[0], sp[1], tap, b.stop_time);
                CHECK(b.max_lean < 20 * kDeg && b.max_drift < 35 * kDeg, "%s F%.1f R%.1f tap %.1f: lean %.1f drift %.1f", make_preset(p).name,
                      sp[0], sp[1], tap, b.max_lean / kDeg, b.max_drift / kDeg);
            }
            std::printf("  %5.1f / %-5.1f  ", lean / kDeg, drift / kDeg);
        }
        std::printf("\n");
    }
    // moderate braking on low grip (a locked FRONT on wet/gravel still falls: no ABS)
    for (BikePreset p : kPresets) {
        for (Surface sf : {Surface::WetAsphalt, Surface::Gravel}) {
            for (const auto& sp : {std::pair<double, double>{0.3, 0.2}, std::pair<double, double>{0.25, 0.6}}) {
                BrakeStab b = run_brake_split(p, sf, 60, sp.first, sp.second, 0.2);
                CHECK(!b.crashed && b.stopped, "%s on %s F%.2f R%.2f: %s", make_preset(p).name, surface_params(sf).name, sp.first, sp.second, crash_name(b.why));
            }
        }
    }
    // full rear lock at 50 km/h, straight: the rear slides and steps out
    // progressively, the bike stays up and stops
    std::printf("    full rear lock from 50 km/h (tap 0.2 / 0.5): rear locked s, max lean, max drift (deg), max yaw rate above 18 km/h\n");
    for (BikePreset p : kPresets) {
        std::printf("    %-18s", make_preset(p).name);
        for (Surface sf : {Surface::DryAsphalt, Surface::WetAsphalt, Surface::Gravel}) {
            BrakeStab w;
            for (double tap : {0.2, 0.5}) {
                BrakeStab b = run_brake_split(p, sf, 50, 0.0, 1.0, tap);
                CHECK(!b.crashed && b.stopped, "%s rear lock on %s tap %.1f: %s at %.0f km/h", make_preset(p).name, surface_params(sf).name, tap,
                      crash_name(b.why), kmh(b.v_crash));
                CHECK(b.max_lean < 30 * kDeg, "%s rear lock on %s: lean %.1f", make_preset(p).name, surface_params(sf).name, b.max_lean / kDeg);
                CHECK(b.max_yaw < 2.0, "%s rear lock on %s: snapped round at %.2f rad/s", make_preset(p).name, surface_params(sf).name, b.max_yaw);
                if (sf != Surface::DryAsphalt || p != BikePreset::DiyHub1000W)
                    CHECK(b.rear_locked_s > 0.5, "%s on %s: rear never locked (%.2f s)", make_preset(p).name, surface_params(sf).name, b.rear_locked_s);
                w.rear_locked_s = std::fmax(w.rear_locked_s, b.rear_locked_s); w.max_lean = std::fmax(w.max_lean, b.max_lean);
                w.max_drift = std::fmax(w.max_drift, b.max_drift); w.max_yaw = std::fmax(w.max_yaw, b.max_yaw);
            }
            std::printf(" | %-11s %.1f s %4.1f %4.1f %.2f", surface_params(sf).name, w.rear_locked_s, w.max_lean / kDeg, w.max_drift / kDeg, w.max_yaw);
        }
        std::printf("\n");
    }
}

// ================================================================== n =======
struct TrickResult {
    bool crashed = false;
    CrashReason why = CrashReason::None;
    double air = 0, impact = 0, impact_at_crash = 0, max_lean = 0, max_lean_rate = 0, t_crash_after_td = -1;
    int landings = 0, bottoms = 0, crashes = 0;
};
// Kicker jump; limbs come off `t_off` s into the flight and go back on
// `t_on_before` >= 0 ... never (-1) / stay off until 0.6 s after touchdown.
TrickResult run_trick(BikePreset p, double feet, double hands, bool back_on_in_time = false, bool crash_detection = true,
                      double v = 30 / 3.6, double ramp_len = 3.0, double slope = 0.25) {
    SimConfig cfg;
    cfg.crash_detection = crash_detection;
    Rig r(make_preset(p), cfg);
    r.g.ramp_s0 = 30; r.g.ramp_len = ramp_len; r.g.ramp_slope = slope;
    r.place(v);
    BikeInput in;
    in.regen_level = 0;
    TrickResult res;
    double t_td = -1;
    bool flown = false;
    while (r.t < 12) {
        const BikeTelemetry& t0 = r.sim.telemetry();
        in.throttle = t0.airborne ? 0.0 : cruise_throttle(t0, v);
        const bool was_air = t0.airborne;
        bool off = was_air ? (t0.air_time > 0.06 && !(back_on_in_time && t0.air_time > 0.18)) : (t_td > 0 && r.t - t_td < 0.6 && !back_on_in_time);
        in.feet_off = off ? feet : 0.0;
        in.hands_off = off ? hands : 0.0;
        const BikeTelemetry& t = r.step(in);
        if (t.airborne) { flown = true; res.air = std::fmax(res.air, t.air_time); }
        if (was_air && !t.airborne && t_td < 0) t_td = r.t;
        res.impact = std::fmax(res.impact, t.landing_impact);
        if (t_td > 0) {
            res.max_lean = std::fmax(res.max_lean, std::fabs(t.lean_angle));
            res.max_lean_rate = std::fmax(res.max_lean_rate, std::fabs(r.cs.ang_vel.z));   // heading ~ -z
        }
        if (t.crashed && !res.crashed) { res.crashed = true; res.why = t.crash_reason; res.impact_at_crash = t.landing_impact; res.t_crash_after_td = r.t - t_td; }
        if (res.crashed && r.t - t_td > 1.0) break;
        if (flown && t_td > 0 && r.t - t_td > 3.0) break;
    }
    const BikeTelemetry& t = r.sim.telemetry();
    res.landings = t.landing_count; res.bottoms = t.bottom_out_count; res.crashes = t.crash_count;
    return res;
}
void test_flight_and_tricks() {
    std::printf("\n[n] flight bookkeeping, counters, trick landings (feet_off / hands_off)\n");
    // --- wheels skipping over a 2 cm kerb, or both wheels hopping for a few
    //     tens of ms over bumps spaced to hit them together, are not flights
    struct Skip { BikePreset p; int kind; double amp, v_kmh; };   // kind 0 = kerb, 1 = in-phase bumps (crest height 2 * amp)
    const Skip skips[] = {{BikePreset::DiyHub1000W, 0, 0.02, 45},   {BikePreset::LightEmoto6kW, 0, 0.02, 45},
                          {BikePreset::DiyHub1000W, 1, 0.02, 45},   {BikePreset::LightEmoto6kW, 1, 0.02, 45},
                          {BikePreset::LightEmoto6kW, 1, 0.01, 30}, {BikePreset::LightEmoto6kW, 1, 0.03, 30}};
    for (const Skip& sk : skips) {
        Rig r(make_preset(sk.p));
        if (sk.kind == 0) { r.g.lip_s0 = 30; r.g.lip_len = 0.5; r.g.lip_h = sk.amp; }
        else { r.g.whoop_amp = sk.amp; r.g.whoop_len = 0.5 * r.spec.geo.wheelbase; r.g.whoop_s0 = 30; r.g.whoop_s1 = 30 + 12 * r.g.whoop_len; }
        const double v = sk.v_kmh / 3.6;
        r.place(v);
        BikeInput in;
        int raw = 0, air = 0, raw_run = 0, raw_run_max = 0, one_wheel = 0;
        double at_max = 0, impact = 0;
        while (r.dist() < 80 && r.t < 30) {
            in.throttle = cruise_throttle(r.sim.telemetry(), v);
            const BikeTelemetry& t = r.step(in);
            const bool unloaded = !t.wheel[0].grounded && !t.wheel[1].grounded;
            raw += unloaded; air += t.airborne;
            one_wheel += t.wheel[0].grounded != t.wheel[1].grounded;
            raw_run = unloaded ? raw_run + 1 : 0;
            raw_run_max = raw_run > raw_run_max ? raw_run : raw_run_max;
            at_max = std::fmax(at_max, t.air_time);
            impact = std::fmax(impact, t.landing_impact);
        }
        const BikeTelemetry& t = r.sim.telemetry();
        std::printf("    %-16s %s %2.0f mm at %2.0f km/h: one wheel unloaded %3d ticks, both %3d ticks (longest %2.0f ms) -> airborne ticks %2d, landings %d\n",
                    r.spec.name, sk.kind == 0 ? "kerb " : "bumps", (sk.kind == 0 ? 1 : 2) * sk.amp * 1000, sk.v_kmh, one_wheel, raw, raw_run_max * DT * 1000,
                    air, t.landing_count);
        CHECK(one_wheel > 0, "the obstacle should at least unload a wheel");
        if (sk.kind == 1) CHECK(raw > 0, "in-phase bumps should unload both wheels at times");
        if (raw_run_max * DT < 0.039) {
            CHECK(air == 0 && at_max == 0, "skipping wheels flagged airborne for %d ticks", air);
        } else {
            CHECK(air > 0 && air < raw && at_max >= 0.04, "a %.0f ms hop should read airborne, minus the debounce", raw_run_max * DT * 1000);
            CHECK(raw_run_max * DT < 0.1, "test terrain is meant to give hops shorter than a landing (%.0f ms)", raw_run_max * DT * 1000);
        }
        CHECK(t.landing_count == 0 && impact == 0, "hops under 0.1 s counted as a landing (%d, impact %.2f)", t.landing_count, impact);
        CHECK(!t.crashed, "crashed");
    }
    // --- a real jump: one landing, air_time from lift-off, ground_time, wheel_speed
    {
        Rig r(make_preset(BikePreset::LightEmoto6kW));
        r.g.ramp_s0 = 30; r.g.ramp_len = 3.0; r.g.ramp_slope = 0.25;
        const double v = 30 / 3.6;
        r.place(v);
        BikeInput in;
        in.regen_level = 0;
        double raw_t = 0, air_first = -1, air_last = 0, raw_at_td = 0, t_td = -1, gt_err = 0, impact_peak = 0, ws_err = 0;
        int air_edges = 0, land_edges = 0;
        bool prev_air = false, gt_zero_in_air = true;
        while (r.t < 9) {
            const BikeTelemetry& t0 = r.sim.telemetry();
            in.throttle = t0.airborne ? 0.0 : cruise_throttle(t0, v);
            const BikeTelemetry& t = r.step(in);
            const bool unloaded = !t.wheel[0].grounded && !t.wheel[1].grounded;
            raw_t = unloaded ? raw_t + DT : 0;
            if (t.airborne && !prev_air) { ++air_edges; if (air_first < 0) air_first = t.air_time; }
            if (t.airborne) { air_last = t.air_time; raw_at_td = raw_t; gt_zero_in_air = gt_zero_in_air && t.ground_time == 0; }
            if (!t.airborne && prev_air) { ++land_edges; if (t_td < 0) t_td = r.t; }
            if (t_td > 0 && !t.airborne) gt_err = std::fmax(gt_err, std::fabs(t.ground_time - (r.t - t_td)));
            if (t_td < 0 && !t.airborne) CHECK(t.air_time == 0, "air_time %.3f on the ground", t.air_time);
            impact_peak = std::fmax(impact_peak, t.landing_impact);
            for (int w = 0; w < 2; ++w)
                ws_err = std::fmax(ws_err, std::fabs(t.wheel[w].wheel_speed - t.wheel[w].spin * r.spec.wheel[w].radius));
            prev_air = t.airborne;
        }
        const BikeTelemetry& t = r.sim.telemetry();
        std::printf("    jump: airborne edges %d, first airborne air_time %.3f s, flight %.3f s (raw %.3f), landings %d, impact peak %.2f m/s, ground_time %.2f s, rear wheel_speed %.2f vs v %.2f m/s\n",
                    air_edges, air_first, air_last, raw_at_td, t.landing_count, impact_peak, t.ground_time, t.wheel[1].wheel_speed, t.forward_speed);
        CHECK(air_edges == 1 && land_edges == 1 && t.landing_count == 1, "one jump gave %d airborne edges, %d landings (count %d)", air_edges, land_edges, t.landing_count);
        CHECK(air_first >= 0.04 && air_first < 0.05, "airborne should turn true 40 ms after lift-off with air_time already counted (%.3f)", air_first);
        CHECK(std::fabs(air_last - raw_at_td) < 1.5 * DT && air_last > 0.3, "air_time %.3f vs raw flight %.3f", air_last, raw_at_td);
        CHECK(gt_zero_in_air && gt_err < 1.5 * DT, "ground_time off by %.3f s", gt_err);
        CHECK(impact_peak > 1.0, "landing impact %.2f", impact_peak);
        CHECK(ws_err < 1e-9 && std::fabs(t.wheel[1].wheel_speed - t.forward_speed) < 0.05 * t.forward_speed, "wheel_speed");
        CHECK(t.crash_count == 0 && !t.crashed, "clean jump crashed");
        // counters are monotonic across reset()
        const int lc = t.landing_count;
        r.place(v);
        CHECK(r.sim.telemetry().landing_count == lc && r.sim.telemetry().ground_time == 0, "reset() rewound the counters");
    }
    // --- trick landings
    struct Case { const char* name; double feet, hands; bool back_on; };
    const Case cases[] = {{"clean", 0, 0, false},           {"feet 0.4", 0.4, 0, false},       {"feet 0.6", 0.6, 0, false},
                          {"feet 1.0", 1.0, 0, false},      {"hands 0.4", 0, 0.4, false},      {"hands 1.0", 0, 1.0, false},
                          {"superman 1/1", 1.0, 1.0, false}, {"feet 1.0, back on", 1.0, 0, true}, {"hands 1.0, back on", 0, 1.0, true}};
    TrickResult res[9];
    std::printf("    light e-moto off the 3 m kicker (flat landing):\n");
    for (int k = 0; k < 9; ++k) {
        res[k] = run_trick(BikePreset::LightEmoto6kW, cases[k].feet, cases[k].hands, cases[k].back_on);
        std::printf("      %-20s impact %.2f m/s, max lean %5.2f deg, roll rate %.2f rad/s after touchdown, crash=%s%s\n", cases[k].name,
                    res[k].crashed ? res[k].impact_at_crash : res[k].impact, res[k].max_lean / kDeg, res[k].max_lean_rate, crash_name(res[k].why),
                    res[k].crashed ? (res[k].t_crash_after_td < 0.02 ? " (first wheel)" : " (second wheel)") : "");
        CHECK(res[k].landings >= 1 && res[k].air > 0.25, "%s: no flight", cases[k].name);
    }
    CHECK(!res[0].crashed, "clean landing crashed (%s)", crash_name(res[0].why));
    CHECK(!res[1].crashed && !res[2].crashed, "partial feet-off landing should be survivable at this impact");
    CHECK(res[2].max_lean_rate > res[0].max_lean_rate + 0.3 && res[2].max_lean > res[0].max_lean + 1.0 * kDeg,
          "feet-off landing should destabilise the bike: roll rate %.2f vs %.2f, lean %.2f vs %.2f deg", res[2].max_lean_rate,
          res[0].max_lean_rate, res[2].max_lean / kDeg, res[0].max_lean / kDeg);
    CHECK(res[2].max_lean > res[1].max_lean, "kick should grow with feet_off");
    CHECK(res[3].crashed && res[3].why == CrashReason::TrickBail && res[3].crashes == 1, "feet fully off should bail, got %s", crash_name(res[3].why));
    CHECK(!res[4].crashed, "hands 0.4 should not bail");
    CHECK(res[5].crashed && res[5].why == CrashReason::TrickBail, "hands fully off should bail, got %s", crash_name(res[5].why));
    CHECK(res[5].impact_at_crash < res[3].impact_at_crash - 0.5, "hands-off should bail at a lower impact than feet-off (%.2f vs %.2f)",
          res[5].impact_at_crash, res[3].impact_at_crash);
    CHECK(res[6].crashed && res[6].why == CrashReason::TrickBail, "superman landing should bail");
    CHECK(!res[7].crashed && !res[8].crashed, "limbs back on before touchdown must be a clean landing");
    {
        TrickResult off = run_trick(BikePreset::LightEmoto6kW, 1.0, 1.0, false, false);
        CHECK(!off.crashed && off.crashes == 0, "crash_detection=false must not bail");
        // clear_crash(): telemetry reads clean at once, the counter keeps its value
        Rig rc(make_preset(BikePreset::LightEmoto6kW));
        rc.g.ramp_s0 = 30; rc.g.ramp_len = 3.0; rc.g.ramp_slope = 0.25;
        rc.place(30 / 3.6);
        BikeInput bi;
        bi.hands_off = 1;
        int landings_at_crash = -1;
        while (rc.t < 12) {
            bi.throttle = rc.sim.telemetry().airborne ? 0.0 : cruise_throttle(rc.sim.telemetry(), 30 / 3.6);
            const BikeTelemetry& t = rc.step(bi);
            if (t.crashed && landings_at_crash < 0) landings_at_crash = t.landing_count;
        }
        const BikeTelemetry& tc = rc.sim.telemetry();
        CHECK(tc.crashed && tc.crash_reason == CrashReason::TrickBail && tc.crash_count == 1, "hands-off jump should bail once");
        CHECK(tc.landing_count == landings_at_crash && landings_at_crash == 1, "a crashed bike tumbling counted landings (%d -> %d)", landings_at_crash, tc.landing_count);
        rc.sim.clear_crash();
        CHECK(!tc.crashed && tc.crash_reason == CrashReason::None && tc.crash_count == 1, "clear_crash() telemetry");
        // short hops are not trick landings: feet off over the 2 cm kerb must not bail
        Rig r(make_preset(BikePreset::LightEmoto6kW));
        r.g.lip_s0 = 30; r.g.lip_len = 0.5; r.g.lip_h = 0.02;
        r.place(45 / 3.6);
        BikeInput in;
        in.feet_off = 1; in.hands_off = 0.6;
        while (r.dist() < 60 && r.t < 20) { in.throttle = cruise_throttle(r.sim.telemetry(), 45 / 3.6); r.step(in); }
        CHECK(!r.sim.telemetry().crashed, "feet off over a kerb crashed (%s)", crash_name(r.sim.telemetry().crash_reason));
    }
    // --- big hit: bottom-out counter
    {
        TrickResult h = run_trick(BikePreset::DiyHub1000W, 0, 0, false, true, 36 / 3.6, 5.0, 0.36);
        std::printf("    hard landing (diy): impact %.2f m/s, bottom_out_count %d, landings %d, crash=%s\n", h.impact, h.bottoms, h.landings, crash_name(h.why));
        CHECK(h.bottoms >= 1 && h.bottoms <= 8, "bottom_out_count %d", h.bottoms);
        CHECK(h.landings == 1, "hard landing counted %d times", h.landings);
    }
    // --- feet off the pegs: no preload authority, less roll authority
    {
        double swing[2];
        for (int k = 0; k < 2; ++k) {
            Rig r(make_preset(BikePreset::LightEmoto6kW));
            r.place(20 / 3.6);
            BikeInput in;
            in.feet_off = k;
            for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), 20 / 3.6); r.step(in); }
            double lo = 1e9, hi = 0;
            for (int i = 0; i < 360; ++i) {
                in.crouch = i < 96 ? 1.0 : 0.0;
                in.throttle = cruise_throttle(r.sim.telemetry(), 20 / 3.6);
                const BikeTelemetry& t = r.step(in);
                const double load = t.wheel[0].load + t.wheel[1].load;
                lo = std::fmin(lo, load); hi = std::fmax(hi, load);
            }
            swing[k] = hi - lo;
        }
        std::printf("    preload hop: wheel-load swing %.0f N feet on, %.0f N feet off\n", swing[0], swing[1]);
        CHECK(swing[1] < 0.4 * swing[0], "feet off should take most of the preload away (%.0f vs %.0f N)", swing[1], swing[0]);
    }
    // --- hands off the bars: the stick no longer steers; hands half off still does
    {
        double lean[3];
        const double hands[3] = {0.0, 0.5, 1.0};
        bool crashed = false;
        for (int k = 0; k < 3; ++k) {
            Rig r(make_preset(BikePreset::LightEmoto6kW));
            const double v = 40 / 3.6;
            r.place(v);
            BikeInput in;
            for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v); r.step(in); }
            in.hands_off = hands[k];
            in.steer = 0.6;
            for (int i = 0; i < 240; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v); r.step(in); }
            lean[k] = r.sim.telemetry().lean_angle;
            crashed = crashed || r.sim.telemetry().crashed;
        }
        std::printf("    stick 0.6 for 1 s at 40 km/h: lean %.1f deg hands on, %.1f half off, %.2f hands off\n", lean[0] / kDeg, lean[1] / kDeg, lean[2] / kDeg);
        CHECK(!crashed, "crashed");
        CHECK(lean[0] > 15 * kDeg && lean[1] > 10 * kDeg && lean[1] < lean[0], "steering authority with hands on / half off");
        CHECK(std::fabs(lean[2]) < 1.0 * kDeg, "hands off should leave the bars free (lean %.2f deg)", lean[2] / kDeg);
    }
}

// ================================================================== o =======
struct SlideResult { bool crashed = false; CrashReason why = CrashReason::None; double max_lean = 0, max_drift = 0, t_crash = -1, v_end = 0; };
// Corner at `stick`, then break the rear loose for `dur` s: mode 0 = rear brake
// locked, 1 = full throttle. leg = BikeInput::leg_out while cornering.
SlideResult run_slide(BikePreset p, Surface surf, double stick, int mode, double dur, double leg) {
    Rig r(make_preset(p));
    r.g.base = surf;
    const double v = 40 / 3.6;
    r.place(v);
    r.sim.set_state_of_charge(0.9);
    BikeInput in;
    in.power_map = PowerMap::Full;
    SlideResult res;
    while (r.t < 12) {
        const BikeTelemetry& t0 = r.sim.telemetry();
        in.throttle = cruise_throttle(t0, v);
        in.steer = r.t > 2.0 ? stick : 0.0;
        in.leg_out = r.t > 2.0 ? leg : 0.0;
        in.rear_brake = 0;
        if (r.t > 5.0 && r.t < 5.0 + dur) {
            if (mode == 0) { in.rear_brake = 1.0; in.throttle = 0; } else in.throttle = 1.0;
        }
        const BikeTelemetry& t = r.step(in);
        if (r.t > 5.0) {
            res.max_lean = std::fmax(res.max_lean, std::fabs(t.lean_angle));
            if (t.speed > 2.0) res.max_drift = std::fmax(res.max_drift, std::fabs(t.drift_angle));
        }
        if (t.crashed) { res.crashed = true; res.why = t.crash_reason; res.t_crash = r.t - 5.0; break; }
    }
    res.v_end = r.sim.telemetry().forward_speed;
    return res;
}
void test_leg_out() {
    std::printf("\n[o] leg-out cornering (flat-track slide: corner at 40 km/h, stick 0.8, then break the rear loose)\n");
    struct Case { BikePreset p; Surface s; int mode; double dur; };
    const Case cases[] = {{BikePreset::LightEmoto6kW, Surface::Gravel, 0, 2.0},   {BikePreset::LightEmoto6kW, Surface::Gravel, 0, 0.5},
                          {BikePreset::LightEmoto6kW, Surface::Hardpack, 0, 2.0}, {BikePreset::Emoto20kW, Surface::Hardpack, 0, 2.0},
                          {BikePreset::Emoto20kW, Surface::Hardpack, 1, 1.0},     {BikePreset::Emoto20kW, Surface::Gravel, 0, 0.5}};
    int saved = 0, n = 0;
    for (const Case& c : cases) {
        SlideResult a = run_slide(c.p, c.s, 0.8, c.mode, c.dur, 0.0), b = run_slide(c.p, c.s, 0.8, c.mode, c.dur, 1.0);
        std::printf("    %-16s %-9s %s %.1f s | no leg: crash=%-8s max lean %4.1f drift %4.1f deg | leg out: crash=%-8s max lean %4.1f drift %4.1f deg\n",
                    make_preset(c.p).name, surface_params(c.s).name, c.mode == 0 ? "rear lock" : "throttle ", c.dur, crash_name(a.why), a.max_lean / kDeg,
                    a.max_drift / kDeg, crash_name(b.why), b.max_lean / kDeg, b.max_drift / kDeg);
        CHECK(!b.crashed, "leg-out slide crashed (%s)", crash_name(b.why));
        CHECK(b.max_drift < 45 * kDeg && b.max_lean < 45 * kDeg, "leg-out slide got away: lean %.1f drift %.1f", b.max_lean / kDeg, b.max_drift / kDeg);
        CHECK(b.max_drift > 8 * kDeg, "this is supposed to be a slide (drift %.1f deg)", b.max_drift / kDeg);
        CHECK(b.max_drift < a.max_drift || a.crashed, "leg out should not slide wider than no leg");
        saved += (a.crashed || a.max_drift > 60 * kDeg) && !b.crashed;
        ++n;
    }
    std::printf("    leg out turned %d of %d crashes / spins into a held slide\n", saved, n);
    CHECK(saved >= 4, "leg-out should make these slides recoverable (%d of %d)", saved, n);
    // the wrong leg does nothing for you
    {
        SlideResult w = run_slide(BikePreset::LightEmoto6kW, Surface::Gravel, 0.8, 0, 2.0, -1.0);
        std::printf("    outside leg out instead: crash=%s, drift %.1f deg\n", crash_name(w.why), w.max_drift / kDeg);
        CHECK(w.crashed || w.max_drift > 60 * kDeg, "the outside leg should not act as an outrigger");
    }
    // upright riding and ordinary grippy cornering are not affected
    {
        double v_end[2], lean_max[2] = {0, 0}, x_end[2];
        for (int k = 0; k < 2; ++k) {
            Rig r(make_preset(BikePreset::LightEmoto6kW));
            r.g.base = Surface::Gravel;
            const double v = 40 / 3.6;
            r.place(v);
            BikeInput in;
            in.leg_out = k;
            for (int i = 0; i < 240 * 8; ++i) {
                in.throttle = cruise_throttle(r.sim.telemetry(), v);
                const BikeTelemetry& t = r.step(in);
                lean_max[k] = std::fmax(lean_max[k], std::fabs(t.lean_angle));
            }
            v_end[k] = r.sim.telemetry().forward_speed; x_end[k] = r.cs.pos.x;
            CHECK(!r.sim.telemetry().crashed, "crashed riding straight with a leg out");
        }
        std::printf("    straight on gravel 8 s: leg out max lean %.2f deg, sideways drift %.2f m, speed %.2f vs %.2f m/s\n", lean_max[1] / kDeg,
                    x_end[1] - x_end[0], v_end[1], v_end[0]);
        CHECK(lean_max[1] < 3 * kDeg, "leg out upright leans the bike %.2f deg", lean_max[1] / kDeg);
        CHECK(std::fabs(v_end[1] - v_end[0]) < 0.1, "leg out upright changed the speed");
        CornerResult c[2];
        for (int k = 0; k < 2; ++k) {
            Rig r(make_preset(BikePreset::LightEmoto6kW));
            const double v = 40 / 3.6;
            r.place(v);
            BikeInput in;
            double lsum = 0, asum = 0;
            int m = 0;
            for (int i = 0; i < 240 * 10; ++i) {
                in.throttle = cruise_throttle(r.sim.telemetry(), v);
                in.steer = i > 240 ? 0.5 : 0.0;
                in.leg_out = i > 240 ? k : 0;
                const BikeTelemetry& t = r.step(in);
                if (i > 240 * 7) { lsum += t.lean_angle; asum += t.forward_speed * t.yaw_rate; ++m; }
            }
            c[k].lean = lsum / m; c[k].alat = asum / m; c[k].crashed = r.sim.telemetry().crashed;
        }
        std::printf("    dry asphalt, stick 0.5: lean %.2f / lateral %.3f g without, %.2f / %.3f g with the leg out\n", c[0].lean / kDeg, c[0].alat / G,
                    c[1].lean / kDeg, c[1].alat / G);
        CHECK(!c[0].crashed && !c[1].crashed, "crashed");
        CHECK(std::fabs(c[1].alat - c[0].alat) < 0.08 * c[0].alat && std::fabs(c[1].lean - c[0].lean) < 2.0 * kDeg,
              "leg out changed grippy cornering: %.3f vs %.3f g", c[1].alat / G, c[0].alat / G);
    }
}

// ================================================================== p =======
void test_regen_thermal() {
    std::printf("\n[p] regen gating, SoC taper, temperature norms, brake fade\n");
    // --- regen must not act in the air (closed throttle used to pitch the nose down)
    {
        double dq[2] = {0, 0}, tq_air[2] = {0, 0}, i_air[2] = {0, 0}, t_back = -1;
        for (int k = 0; k < 2; ++k) {
            Rig r(make_preset(BikePreset::LightEmoto6kW));
            r.g.ramp_s0 = 30; r.g.ramp_len = 3.0; r.g.ramp_slope = 0.25;
            const double v = 40 / 3.6;
            r.place(v);
            r.sim.set_state_of_charge(0.80);
            BikeInput in;
            in.regen_level = k == 0 ? 0 : 3;
            double q0 = 0, t_air0 = -1, t_rear_td = -1;
            bool measured = false, was_rear = true, flown = false;
            while (r.t < 9) {
                const BikeTelemetry& t0 = r.sim.telemetry();
                // roll off before the lip, stay closed (1.5 m earlier than before: regen
                // now ramps in over 0.15 s after the throttle closes, and this
                // scenario wants it fully in on the take-off as it always was)
                in.throttle = (r.dist() > 27.5) ? 0.0 : cruise_throttle(t0, v);
                const BikeTelemetry& t = r.step(in);
                if (t.airborne) {
                    flown = true;
                    if (t_air0 < 0) { t_air0 = r.t; q0 = r.cs.ang_vel.x; }
                    if (!measured && r.t - t_air0 >= 0.20) { dq[k] = r.cs.ang_vel.x - q0; measured = true; }
                    tq_air[k] = std::fmax(tq_air[k], std::fabs(t.wheel_torque));
                    i_air[k] = std::fmin(i_air[k], t.battery_current);
                }
                if (flown && t.wheel[1].grounded && !was_rear && t_rear_td < 0 && !t.airborne) t_rear_td = r.t;
                if (k == 1 && t_rear_td > 0 && t_back < 0 && t.battery_current < -20.0) t_back = r.t - t_rear_td;
                was_rear = t.wheel[1].grounded;
            }
            CHECK(flown && measured, "no flight");
        }
        std::printf("    closed throttle off a kicker: d(pitch rate) %+.3f rad/s regen 0, %+.3f regen 3; in-air wheel torque %.2f N m, battery %.2f A; regen back to 20 A %.2f s after rear touchdown\n",
                    dq[0], dq[1], tq_air[1], i_air[1], t_back);
        CHECK(tq_air[1] == 0 && i_air[1] == 0, "regen acted in the air: %.2f N m, %.2f A", tq_air[1], i_air[1]);
        CHECK(std::fabs(dq[1] - dq[0]) < 0.03, "regen changed the in-air pitch rate: %.3f vs %.3f", dq[1], dq[0]);
        CHECK(t_back > 0.06 && t_back < 0.6, "regen should fade back in over ~0.15 s after touchdown (%.2f s)", t_back);
    }
    // --- regen tapers out as the pack fills
    {
        const double socs[4] = {0.90, 0.95, 0.965, 0.985};
        double ib[4];
        for (int k = 0; k < 4; ++k) {
            Rig r(make_preset(BikePreset::LightEmoto6kW));
            const double v = 60 / 3.6;
            r.place(v);
            BikeInput in;
            in.regen_level = 3;
            for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v); r.step(in); }
            r.sim.set_state_of_charge(socs[k]);
            in.throttle = 0;
            double imin = 0;
            for (int i = 0; i < 240; ++i) imin = std::fmin(imin, r.step(in).battery_current);
            ib[k] = imin;
        }
        std::printf("    regen 3 at 60 km/h: %.1f A at 90 %% SoC, %.1f A at 95 %%, %.1f A at 96.5 %%, %.1f A at 98.5 %%\n", ib[0], ib[1], ib[2], ib[3]);
        CHECK(ib[0] < -20 && std::fabs(ib[1] - ib[0]) < 1.0, "full regen up to 95 %%: %.1f / %.1f A", ib[0], ib[1]);
        CHECK(ib[2] < -3 && ib[2] > 0.8 * ib[0], "partial regen at 96.5 %%: %.1f A", ib[2]);
        CHECK(ib[3] == 0, "no regen above 98 %% SoC: %.2f A", ib[3]);
        Rig r(make_preset(BikePreset::LightEmoto6kW));
        r.place(0);
        r.sim.set_state_of_charge(0.5);
        CHECK(std::fabs(r.sim.telemetry().soc - 0.5) < 1e-12 && r.sim.telemetry().battery_voltage < 68.0, "set_state_of_charge");
    }
    // --- temperature norms: 0 at ambient, 1 at the limit
    {
        SimConfig cfg;
        cfg.ambient_temp = 31;
        Rig r(make_preset(BikePreset::DiyHub1000W), cfg);
        r.g.grade = 0.15;
        r.place(3.0);
        BikeInput in;
        in.power_map = PowerMap::Full; in.throttle = 1;
        const BikeTelemetry& t = r.sim.telemetry();
        CHECK(t.motor_temp == 31 && t.motor_temp_norm == 0 && t.ctrl_temp_norm == 0, "norms at ambient: %.3f %.3f", t.motor_temp_norm, t.ctrl_temp_norm);
        for (int i = 0; i < 240 * 240; ++i) r.step(in);
        const PowertrainSpec& ps = r.spec.power;
        const double mn = (t.motor_temp - 31) / (ps.motor_temp_limit - 31), cn = (t.ctrl_temp - 31) / (ps.ctrl_temp_limit - 31);
        std::printf("    diy, 4 min at full throttle up 15 %% (ambient 31 C): motor %.1f C -> norm %.3f, controller %.1f C -> norm %.3f\n", t.motor_temp,
                    t.motor_temp_norm, t.ctrl_temp, t.ctrl_temp_norm);
        CHECK(std::fabs(t.motor_temp_norm - mn) < 1e-9 && mn > 0.1 && mn < 1.0, "motor_temp_norm %.4f vs %.4f", t.motor_temp_norm, mn);
        CHECK(std::fabs(t.ctrl_temp_norm - clampd(cn, 0, 1)) < 1e-9 && cn > 0.02, "ctrl_temp_norm %.4f vs %.4f", t.ctrl_temp_norm, cn);
    }
    // --- brake fade: a long steep descent held at 35 km/h on the brakes
    {
        struct Fade { double rotor = 0, fade = 0, v_end = 0, lever = 0; bool crashed = false; };
        auto descend = [](const BikeSpec& spec) {
            Rig r(spec);
            r.g.grade = -0.16;
            const double v = 35 / 3.6;
            r.place(v);
            BikeInput in;
            in.regen_level = 0;
            Fade f;
            double lever = 0.3;
            for (int i = 0; i < 240 * 240; ++i) {
                const BikeTelemetry& t0 = r.sim.telemetry();
                lever = clampd(lever + 0.8 * (t0.forward_speed - v) * DT, 0.0, 1.0);     // rider squeezes harder as it fades
                in.front_brake = lever; in.rear_brake = 0.5 * lever;
                const BikeTelemetry& t = r.step(in);
                f.rotor = std::fmax(f.rotor, t.wheel[0].rotor_temp);
                f.fade = std::fmax(f.fade, t.wheel[0].brake_fade);
                if (t.crashed) { f.crashed = true; break; }
            }
            f.v_end = r.sim.telemetry().forward_speed; f.lever = lever;
            return f;
        };
        BikeSpec diy = make_preset(BikePreset::DiyHub1000W), apex = make_preset(BikePreset::Apex60kW), diy_up = diy;
        diy_up.wheel[0].rotor_thermal_mass *= 2.5; diy_up.wheel[0].rotor_cooling = 1.0; diy_up.wheel[0].brake_fade_temp = 420;   // big-rotor upgrade
        Fade a = descend(diy), b = descend(apex), c = descend(diy_up);
        std::printf("    4 min down 16 %% at 35 km/h: diy front rotor %.0f C fade %.0f %% (lever %.2f) | apex %.0f C fade %.0f %% | diy + rotor upgrade %.0f C fade %.0f %%\n",
                    a.rotor, a.fade * 100, a.lever, b.rotor, b.fade * 100, c.rotor, c.fade * 100);
        CHECK(!a.crashed && !b.crashed && !c.crashed, "crashed on the descent");
        CHECK(a.fade > 0.10 && a.fade <= 0.40 + 1e-9, "weak brakes should fade (mildly): %.2f", a.fade);
        CHECK(b.fade < 0.02 && b.fade < a.fade - 0.08, "good brakes should fade less: %.2f vs %.2f", b.fade, a.fade);
        CHECK(c.fade < 0.5 * a.fade && c.rotor < a.rotor, "a rotor upgrade should cut the fade: %.2f vs %.2f", c.fade, a.fade);
        CHECK(std::fabs(a.v_end - 35 / 3.6) < 1.5, "faded brakes can still hold the speed with more lever (%.1f km/h)", kmh(a.v_end));
    }
}


// ================================================================== q =======
// Free flight helper: the bike is dropped from high above flat ground with a
// given forward speed, so it is airborne for `air` seconds.
struct Flight {
    Rig r;
    explicit Flight(const BikeSpec& s, double v = 2.0, double height = 60.0) : r(s, [] { SimConfig c; c.crash_detection = false; return c; }()) {
        r.place(v);
        r.cs.pos.y += height;
        r.sim.reset(r.cs);
        for (int i = 0; i < 12; ++i) r.step(BikeInput{});     // past the airborne debounce (reset() leaves the wheels at rest: no gyro)
    }
};
void test_air_control() {
    std::printf("\n[q] air control: body english conserves angular momentum, throttle / brake pitch the bike, tuck, arcade air_spin\n");
    const BikeSpec apex = make_preset(BikePreset::Apex60kW);
    // --- body english: a move reorients the bike and coming back to neutral undoes it; no net angular velocity
    struct Axis { const char* name; double fore, steer, lat; int comp; double min_deg, max_deg; };
    const Axis axes[] = {{"pitch (stick back)", -1, 0, 0, 0, 7, 22}, {"yaw (bars right)", 0, 1, 0, 1, 2, 14}, {"roll (stick right)", 0, 0, 1, 2, 25, 62}};
    for (const Axis& ax : axes) {
        Flight f(apex);
        Rig& r = f.r;
        BikeInput in;
        in.regen_level = 0;
        double w_peak = 0;
        for (int i = 0; i < 168; ++i) {                        // 0.7 s held
            in.body_fore = ax.fore; in.steer = ax.steer; in.body_lat = ax.lat;
            r.step(in);
            w_peak = std::fmax(w_peak, std::sqrt(r.cs.ang_vel.x * r.cs.ang_vel.x + r.cs.ang_vel.y * r.cs.ang_vel.y + r.cs.ang_vel.z * r.cs.ang_vel.z));
        }
        const BikeTelemetry& th = r.sim.telemetry();
        const double held[3] = {th.pitch_angle, -2.0 * std::asin(clampd(r.cs.rot.y, -1.0, 1.0)), th.lean_angle};
        const double eng[3] = {th.rider_english.x, th.rider_english.y, th.rider_english.z};
        const double w_held = std::sqrt(r.cs.ang_vel.x * r.cs.ang_vel.x + r.cs.ang_vel.y * r.cs.ang_vel.y + r.cs.ang_vel.z * r.cs.ang_vel.z);
        in.body_fore = in.steer = in.body_lat = 0;
        for (int i = 0; i < 240; ++i) r.step(in);               // 1 s neutral
        const BikeTelemetry& t = r.sim.telemetry();
        const double back[3] = {t.pitch_angle, -2.0 * std::asin(clampd(r.cs.rot.y, -1.0, 1.0)), t.lean_angle};
        const double w_end = std::sqrt(r.cs.ang_vel.x * r.cs.ang_vel.x + r.cs.ang_vel.y * r.cs.ang_vel.y + r.cs.ang_vel.z * r.cs.ang_vel.z);
        std::printf("    %-18s bike moved %+6.1f deg (rider %+5.1f deg relative), peak rate %.2f rad/s, rate while held %.3f; back to neutral: %+5.1f deg, rate %.3f rad/s\n",
                    ax.name, held[ax.comp] / kDeg, eng[ax.comp] / kDeg, w_peak, w_held, back[ax.comp] / kDeg, w_end);
        CHECK(t.airborne, "test flight too short");
        CHECK(std::fabs(held[ax.comp]) > ax.min_deg * kDeg && std::fabs(held[ax.comp]) < ax.max_deg * kDeg, "authority %.1f deg outside %g..%g", held[ax.comp] / kDeg, ax.min_deg, ax.max_deg);
        CHECK((ax.comp == 0 ? held[0] > 0 : (ax.comp == 1 ? held[1] > 0 : held[2] > 0)), "wrong direction: %.1f deg", held[ax.comp] / kDeg);
        CHECK(w_held < 0.25, "the bike keeps rotating while the stick is held (%.3f rad/s): english must not add angular momentum", w_held);
        CHECK(w_end < 0.12, "angular velocity left after returning to neutral: %.3f rad/s", w_end);
        CHECK(std::fabs(back[ax.comp]) < 0.2 * std::fabs(held[ax.comp]) + 1.0 * kDeg, "neutral did not undo the move: %.1f of %.1f deg", back[ax.comp] / kDeg, held[ax.comp] / kDeg);
        CHECK(std::fabs(eng[ax.comp]) > 20 * kDeg, "telemetry rider_english %.1f deg", eng[ax.comp] / kDeg);
    }
    // --- on the ground the english DOF stays at rest
    {
        Rig r(apex);
        r.place(10);
        BikeInput in;
        in.body_lat = 1; in.body_fore = -0.5;
        double emax = 0;
        for (int i = 0; i < 240; ++i) {
            in.throttle = cruise_throttle(r.sim.telemetry(), 10);
            const BikeTelemetry& t = r.step(in);
            emax = std::fmax(emax, std::fabs(t.rider_english.x) + std::fabs(t.rider_english.y) + std::fabs(t.rider_english.z));
        }
        CHECK(emax < 1e-9, "body english active on the ground (%.4f rad)", emax);
    }
    // --- throttle / brakes in the air: wheel angular momentum goes into the chassis, total conserved
    {
        struct Case { const char* name; double thr, fb, rb; int sign; };
        const Case cases[] = {{"throttle pinned", 1, 0, 0, +1}, {"rear brake", 0, 0, 1, -1}, {"both brakes", 0, 1, 1, -1}};
        double dq_rear = 0;
        for (const Case& c : cases) {
            Rig r(apex);
            r.g.ramp_s0 = 30; r.g.ramp_len = 6.0; r.g.ramp_slope = 0.45;
            const double v = 13.0;
            r.place(v);
            BikeInput in;
            in.power_map = PowerMap::Full; in.regen_level = 0;
            double q0 = 0, spin0[2] = {0, 0}, t_air = -1, dq = 0, dL = 0;
            const Vec3 I = r.sim.inertia_diagonal();
            while (r.t < 12) {
                const BikeTelemetry& t0 = r.sim.telemetry();
                in.throttle = cruise_throttle(t0, v); in.front_brake = in.rear_brake = 0;
                if (t0.airborne && r.dist() > 30) { in.throttle = c.thr; in.front_brake = c.fb; in.rear_brake = c.rb; }
                const BikeTelemetry& t = r.step(in);
                if (t.airborne && r.dist() > 30) {
                    if (t_air < 0) { t_air = r.t; q0 = r.cs.ang_vel.x; spin0[0] = t.wheel[0].spin; spin0[1] = t.wheel[1].spin; }
                    if (r.t - t_air >= 0.30) {
                        dq = r.cs.ang_vel.x - q0;
                        // wheels spin about -x for forward rolling: L_x = I_pitch * q - sum(Iw * spin)
                        dL = I.x * dq - r.spec.wheel[0].spin_inertia * (t.wheel[0].spin - spin0[0]) - r.spec.wheel[1].spin_inertia * (t.wheel[1].spin - spin0[1]);
                        break;
                    }
                }
                if (t.crashed) break;
            }
            std::printf("    %-16s in the air for 0.3 s: pitch rate %+.2f rad/s, total pitch angular momentum change %+.2f kg m^2/s (of %.1f exchanged)\n",
                        c.name, dq, dL, std::fabs(I.x * dq));
            CHECK(t_air > 0, "no flight");
            CHECK(c.sign * dq > 0.35, "%s should pitch the bike %s by a clear margin: %+.3f rad/s", c.name, c.sign > 0 ? "up" : "down", dq);
            CHECK(std::fabs(dL) < 0.25 * std::fabs(I.x * dq) + 1.0, "pitch angular momentum not conserved: %+.2f", dL);
            if (c.rb > 0 && c.fb == 0) dq_rear = dq;
            if (c.fb > 0) CHECK(dq < dq_rear - 0.2, "the front brake should add to the rear: %.2f vs %.2f", dq, dq_rear);
        }
    }
    // --- tuck: crouch in the air speeds an existing rotation up, opening up slows it again
    {
        Flight f(apex);
        Rig& r = f.r;
        r.cs.ang_vel = {2.0, 0, 0};
        BikeInput in;
        in.regen_level = 0;
        for (int i = 0; i < 12; ++i) r.step(in);
        const double w0 = r.cs.ang_vel.x;
        in.crouch = 1;
        for (int i = 0; i < 180; ++i) r.step(in);
        const double w1 = r.cs.ang_vel.x, tk = r.sim.telemetry().tuck;
        in.crouch = 0;
        for (int i = 0; i < 180; ++i) r.step(in);
        const double w2 = r.cs.ang_vel.x;
        std::printf("    tuck: pitch rate %.2f -> %.2f rad/s tucked (tuck %.2f) -> %.2f opened up\n", w0, w1, tk, w2);
        CHECK(w1 > 1.12 * w0 && w1 < 1.45 * w0, "tuck should speed the flip up by 12..45 %%: %.2f -> %.2f", w0, w1);
        CHECK(std::fabs(w2 - w0) < 0.08 * w0, "opening up should give the old rate back: %.2f vs %.2f", w2, w0);
        CHECK(tk > 0.9, "telemetry tuck %.2f", tk);
    }
    // --- realistic: sticks cannot build a flip from nothing; arcade air_spin can, and levels out again
    {
        double flip[2] = {0, 0}, level_err = 0;
        for (int mode = 0; mode < 2; ++mode) {
            BikeSpec s = apex;
            if (mode == 1) { s.assist.air_spin = 1.0; s.assist.air_stability = 1.0; s.assist.air_control = 1.8; }
            Flight f(s);
            Rig& r = f.r;
            BikeInput in;
            in.regen_level = 0;
            double ang = 0;
            for (int i = 0; i < 288; ++i) {                    // 1.2 s stick back
                in.body_fore = -1;
                r.step(in);
                ang += r.cs.ang_vel.x * DT;
            }
            flip[mode] = ang;
            if (mode == 1) {
                in.body_fore = 0;
                for (int i = 0; i < 264; ++i) r.step(in);
                level_err = std::fabs(r.sim.telemetry().pitch_angle - std::fmax(std::atan2(r.cs.lin_vel.y, 2.0), -30 * kDeg) - 5 * kDeg);
            }
        }
        std::printf("    stick back for 1.2 s of free flight: realistic %+.0f deg, arcade (air_spin) %+.0f deg; arcade 1.1 s after release: %.0f deg off the flight path\n",
                    flip[0] / kDeg, flip[1] / kDeg, level_err / kDeg);
        CHECK(std::fabs(flip[0]) < 30 * kDeg, "realistic body english alone must not flip the bike: %.0f deg", flip[0] / kDeg);
        CHECK(flip[1] > 300 * kDeg && flip[1] < 480 * kDeg, "arcade flip rate off: %.0f deg in 1.2 s", flip[1] / kDeg);
        CHECK(level_err < 40 * kDeg, "arcade levelling after the flip: %.0f deg off", level_err / kDeg);
    }
}

// ================================================================== r =======
void test_launch_control() {
    std::printf("\n[r] power-map front-lift (launch / wheelie) control\n");
    struct Row { PowerMap m; const char* name; };
    const Row rows[] = {{PowerMap::Eco, "eco"}, {PowerMap::Street, "street"}, {PowerMap::Race, "race"}, {PowerMap::Full, "full"}};
    for (BikePreset p : {BikePreset::Emoto20kW, BikePreset::Apex60kW}) {
        for (const Row& row : rows) {
            double pmax[2] = {0, 0}, v3[2] = {0, 0}, cut[2] = {0, 0};
            bool crashed[2] = {false, false};
            for (int back = 0; back < 2; ++back) {
                Rig r(make_preset(p));
                r.place(0);
                BikeInput in;
                in.power_map = row.m;
                in.body_fore = back ? -1.0 : 0.0;
                for (int i = 0; i < 60; ++i) r.step(in);
                in.throttle = 1.0;
                for (int i = 0; i < 4 * 240; ++i) {
                    const BikeTelemetry& t = r.step(in);
                    pmax[back] = std::fmax(pmax[back], t.pitch_angle);
                    cut[back] = std::fmax(cut[back], t.lift_control);
                    if (t.crashed) { crashed[back] = true; break; }
                    if (i == 3 * 240) v3[back] = t.forward_speed;
                }
            }
            std::printf("    %-12s %-6s pinned from rest: max pitch %5.1f deg, %s, %3.0f km/h after 3 s (cut up to %2.0f %%) | leaning back: max pitch %5.1f deg, %s\n",
                        make_preset(p).name, row.name, pmax[0] / kDeg, crashed[0] ? "LOOPED " : "rideable", kmh(v3[0]), cut[0] * 100,
                        pmax[1] / kDeg, crashed[1] ? "LOOPED" : "held");
            if (row.m == PowerMap::Eco || row.m == PowerMap::Street) {
                CHECK(!crashed[0] && pmax[0] < 22 * kDeg, "%s map must be rideable with a pinned throttle (pitch %.1f, crash %d)", row.name, pmax[0] / kDeg, crashed[0]);
                CHECK(!crashed[1], "%s map must not loop with the rider leaning back", row.name);
                CHECK(v3[0] > 40 / 3.6, "%s launch too slow: %.0f km/h after 3 s", row.name, kmh(v3[0]));
            }
            if (row.m == PowerMap::Race) CHECK(!crashed[0], "race map must not loop by throttle alone");
            if (p == BikePreset::Apex60kW) {
                if (row.m == PowerMap::Street) CHECK(pmax[1] > 25 * kDeg && pmax[1] < 60 * kDeg, "street + lean back should hold a wheelie: %.1f deg", pmax[1] / kDeg);
                if (row.m == PowerMap::Eco) CHECK(pmax[1] > 20 * kDeg, "eco + lean back should still lift the front: %.1f deg", pmax[1] / kDeg);
                if (row.m == PowerMap::Race) CHECK(crashed[1], "race map + lean back + pinned should loop (rider asked for it)");
                if (row.m == PowerMap::Full) {
                    CHECK(crashed[0] && crashed[1], "the full map must still loop when abused");
                    CHECK(cut[0] == 0 && cut[1] == 0, "the full map has no lift control");
                }
                if (row.m == PowerMap::Street) CHECK(cut[0] > 0.05, "telemetry lift_control should report the cut: %.2f", cut[0]);
            }
        }
    }
    // an analog throttle below the lift threshold accelerates cleanly on the full map
    {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.place(0);
        BikeInput in;
        in.power_map = PowerMap::Full;
        double pmax = 0;
        bool crashed = false;
        for (int i = 0; i < 3 * 240; ++i) {
            in.throttle = i > 60 ? 0.5 : 0.0;
            const BikeTelemetry& t = r.step(in);
            pmax = std::fmax(pmax, t.pitch_angle);
            crashed = crashed || t.crashed;
        }
        std::printf("    apex full map, 50 %% throttle from rest: max pitch %.1f deg, %.0f km/h after 2.75 s\n", pmax / kDeg, kmh(r.sim.telemetry().forward_speed));
        CHECK(!crashed && pmax < 12 * kDeg, "half throttle on the full map should not lift (%.1f deg)", pmax / kDeg);
        CHECK(r.sim.telemetry().forward_speed > 12, "half throttle should still accelerate hard");
    }
    // the lift window follows the slope: climbing a 25 % grade on the street map is not cut
    {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.g.grade = 0.25;
        r.place(8);
        BikeInput in;
        in.power_map = PowerMap::Street;
        double cut = 0;
        double pmax = 0;
        for (int i = 0; i < 480; ++i) {
            in.throttle = cruise_throttle(r.sim.telemetry(), 8);
            const BikeTelemetry& t = r.step(in);
            if (i > 240) cut = std::fmax(cut, t.lift_control);
            pmax = std::fmax(pmax, t.pitch_angle);
        }
        std::printf("    street map cruising up a 25 %% grade (14 deg): bike pitch %.1f deg, lift cut %.2f, speed %.0f km/h\n", pmax / kDeg, cut, kmh(r.sim.telemetry().forward_speed));
        CHECK(pmax > 12 * kDeg, "bike should be pitched with the slope");
        CHECK(cut < 0.05 && !r.sim.telemetry().crashed, "slope mistaken for a wheelie (cut %.2f)", cut);
    }
}

// ================================================================== s =======
// Road at y = 0 and a raised slab of height H on the + side of a line, with a
// vertical face in between (what a kerb mesh gives a ray).
struct KerbGround : IGroundQuery {
    double H = 0.15, nx = 1, nz = 0, px = 0, pz = 0;
    double side(double x, double z) const { return (x - px) * nx + (z - pz) * nz; }
    bool raycast(const Vec3& o, const Vec3& d, double max_dist, GroundHit& out) const override {
        double best = 1e18;
        auto consider = [&](double t, const Vec3& n) {
            if (t >= 0 && t <= max_dist && t < best) { best = t; out.distance = t; out.point = {o.x + d.x * t, o.y + d.y * t, o.z + d.z * t}; out.normal = n; out.surface = Surface::DryAsphalt; }
        };
        const double so = side(o.x, o.z);
        if ((so > 0 && o.y <= H) || o.y <= 0) return false;       // started inside the solid: back faces are not hit
        if (d.y < -1e-12) {
            double t = (H - o.y) / d.y;
            if (t >= 0 && side(o.x + d.x * t, o.z + d.z * t) > 0) consider(t, {0, 1, 0});
            t = -o.y / d.y;
            if (t >= 0 && side(o.x + d.x * t, o.z + d.z * t) <= 0) consider(t, {0, 1, 0});
        }
        const double dn = d.x * nx + d.z * nz;
        if (dn > 1e-12 && so < 0) {
            const double t = -so / dn, y = o.y + d.y * t;
            if (y >= 0 && y <= H) consider(t, {-nx, 0, -nz});
        }
        return best < 1e17;
    }
};
struct KerbRun { bool crashed = false, on_top = false; double lean_max = 0, heading = 0, strike_speed = 0, v_min = 1e9; int strikes = 0, side = 0; bool contact = false; };
KerbRun run_kerb(BikePreset p, double v, double angle_deg, double H, double steer_away = 0.0) {
    SimConfig cfg;
    cfg.body_contacts = false;              // as hosted in the game
    BikeSpec spec = make_preset(p);
    BikeSim sim(spec, cfg);
    KerbGround g;
    g.H = H; g.nx = std::cos(angle_deg * kDeg); g.nz = -std::sin(angle_deg * kDeg); g.pz = -40;   // kerb to the right, met at angle_deg
    ChassisState cs;
    cs.pos = {0, spec.geo.com_height, 0};
    cs.lin_vel = {0, 0, -v};
    sim.reset(cs);
    BikeInput in;
    KerbRun out;
    double t_strike = -1;
    for (int i = 0; i < 12 * 240; ++i) {
        const BikeTelemetry& t0 = sim.telemetry();
        in.throttle = cruise_throttle(t0, v);
        const double dk = -g.side(cs.pos.x, cs.pos.z);
        if (t0.kerb_strike_count > 0 && t_strike < 0) t_strike = i * DT;
        const double since = t_strike < 0 ? -1.0 : i * DT - t_strike;
        in.steer = (steer_away != 0 && since > 0.15 && since < 1.5) ? -steer_away : 0.0;     // human reaction delay
        sim.advance(DT, 1, in, g, cs);
        const BikeTelemetry& t = sim.telemetry();
        if (dk < 3) { out.lean_max = std::fmax(out.lean_max, std::fabs(t.lean_angle)); out.v_min = std::fmin(out.v_min, t.speed); }
        out.contact = out.contact || t.kerb_contact;
        if (t.crashed) { out.crashed = true; break; }
        if (-cs.pos.z > 100) break;
    }
    const BikeTelemetry& t = sim.telemetry();
    out.on_top = g.side(cs.pos.x, cs.pos.z) > 0;
    out.heading = std::atan2(cs.lin_vel.x, -cs.lin_vel.z);
    out.strikes = t.kerb_strike_count; out.strike_speed = t.kerb_strike_speed; out.side = t.kerb_strike_side;
    return out;
}
void test_kerb() {
    std::printf("\n[s] kerb strikes (0.15 m square kerb to the right of the path)\n");
    // steep approach: rolls up, no crash, little drama
    for (BikePreset p : {BikePreset::LightEmoto6kW, BikePreset::Apex60kW}) {
        for (double v : {6.0, 12.0, 20.0}) for (double a : {25.0, 45.0, 90.0}) {
            KerbRun k = run_kerb(p, v, a, 0.15);
            std::printf("    %-16s %2.0f m/s at %2.0f deg: %s, %s, lean max %4.1f deg, slowest %4.1f m/s\n", make_preset(p).name, v, a,
                        k.crashed ? "CRASH" : "ok", k.on_top ? "on the kerb" : "on the road", k.lean_max / kDeg, k.v_min);
            CHECK(!k.crashed && k.on_top, "a %.0f deg approach at %.0f m/s should ride up the kerb", a, v);
            CHECK(k.lean_max < 25 * kDeg, "too much upset riding up: lean %.1f deg", k.lean_max / kDeg);
            CHECK(k.v_min > 0.75 * v, "kerb took too much speed: %.1f of %.1f m/s", k.v_min, v);
        }
    }
    // shallow approach: the sidewall meets the face -> strike event, a push away from the kerb
    {
        KerbRun k = run_kerb(BikePreset::Apex60kW, 15.0, 4.0, 0.15);
        std::printf("    apex 15 m/s at 4 deg, holding straight: strikes %d (%.1f m/s, side %+d), lean max %.1f deg, %s, %s\n", k.strikes, k.strike_speed, k.side,
                    k.lean_max / kDeg, k.crashed ? "CRASH" : "no crash", k.on_top ? "ended on the kerb" : "stayed on the road");
        CHECK(k.strikes >= 1 && k.contact, "no kerb strike reported");
        CHECK(k.side == 1, "kerb is on the right: side %d", k.side);
        CHECK(k.strike_speed > 0.4 && k.strike_speed < 3.0, "strike closing speed %.2f (expect about v sin a = 1.05)", k.strike_speed);
        CHECK(k.lean_max > 1.0 * kDeg, "a strike should be felt (lean %.2f deg)", k.lean_max / kDeg);
        CHECK(!k.crashed && k.lean_max < 50 * kDeg, "the wobble must be recoverable (lean %.1f, crash %d)", k.lean_max / kDeg, k.crashed);
    }
    // ... whatever the rider then does with the bars (reaction after 0.15 s), the flagship rides it out;
    // the light bike is reported (it can be tipped over by a kerb it is forced along)
    for (BikePreset p : {BikePreset::Apex60kW, BikePreset::LightEmoto6kW}) {
        int crashes = 0, n = 0;
        double worst = 0;
        for (double v : {8.0, 15.0, 25.0}) for (double a : {2.0, 4.0, 7.0}) for (double st : {-0.3, 0.0, 0.3, 0.6}) {
            KerbRun k = run_kerb(p, v, a, 0.15, st == 0.0 ? 0.0 : st);
            ++n; crashes += k.crashed;
            if (!k.crashed) worst = std::fmax(worst, k.lean_max);
        }
        std::printf("    %-16s shallow strikes (2 / 4 / 7 deg at 8 / 15 / 25 m/s, bars -0.3 .. +0.6 away from the kerb): %d of %d crash, worst survived lean %.0f deg\n",
                    make_preset(p).name, crashes, n, worst / kDeg);
        if (p == BikePreset::Apex60kW) CHECK(crashes == 0, "flagship crashed on %d of %d shallow kerb strikes", crashes, n);
        else CHECK(crashes <= n / 4, "light bike crashed on %d of %d shallow kerb strikes", crashes, n);
    }
    // a wall is not a kerb: no roll-up
    {
        KerbRun k = run_kerb(BikePreset::Apex60kW, 6.0, 90.0, 0.60);
        std::printf("    apex 6 m/s head-on into a 0.6 m wall: %s, slowest %.1f m/s\n", k.on_top && !k.crashed ? "CLIMBED IT" : "stopped / crashed", k.v_min);
        CHECK(k.crashed || !k.on_top || k.v_min < 1.0, "walls must not be climbable");
    }
    // flat road: probes report nothing
    {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.place(15);
        BikeInput in;
        in.steer = 0.6;
        bool any = false;
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), 15); any = any || r.step(in).kerb_contact; }
        CHECK(!any && r.sim.telemetry().kerb_strike_count == 0, "kerb contact reported on flat ground");
    }
}

// ================================================================== t =======
void test_force_crash() {
    std::printf("\n[t] force_crash, downed-bike detection, scrape bar, stance offset\n");
    {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.place(15);
        BikeInput in;
        for (int i = 0; i < 240; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), 15); r.step(in); }
        const int c0 = r.sim.telemetry().crash_count;
        r.sim.force_crash(CrashReason::Impact);
        CHECK(r.sim.telemetry().crashed && r.sim.telemetry().crash_reason == CrashReason::Impact, "force_crash did not show in telemetry at once");
        in.throttle = 1.0;
        const double v0 = r.sim.telemetry().forward_speed;
        for (int i = 0; i < 240; ++i) r.step(in);
        const BikeTelemetry& t = r.sim.telemetry();
        std::printf("    forced at 54 km/h, throttle pinned for 1 s after: crashed=%d reason=%s count +%d, speed %.0f -> %.0f km/h, torque %.0f N m\n",
                    t.crashed, crash_name(t.crash_reason), t.crash_count - c0, kmh(v0), kmh(t.forward_speed), t.wheel_torque);
        CHECK(t.crashed && t.crash_reason == CrashReason::Impact && t.crash_count == c0 + 1, "crash state / counter");
        CHECK(t.wheel_torque <= 0.0 && t.forward_speed < v0, "a crashed bike must not drive on");
        r.sim.force_crash(CrashReason::LowSide);
        CHECK(r.sim.telemetry().crash_count == c0 + 1 && r.sim.telemetry().crash_reason == CrashReason::Impact, "second force_crash while crashed must be a no-op");
        r.sim.clear_crash();
        r.sim.force_crash(CrashReason::None);
        CHECK(r.sim.telemetry().crash_reason == CrashReason::Forced && r.sim.telemetry().crash_count == c0 + 2, "None should be stored as Forced");
        // works with crash detection off
        SimConfig cfg;
        cfg.crash_detection = false;
        Rig r2(make_preset(BikePreset::LightEmoto6kW), cfg);
        r2.place(5);
        r2.sim.force_crash();
        r2.step(in);
        CHECK(r2.sim.telemetry().crashed, "force_crash with crash_detection off");
    }
    // hosted mode (no body contacts): a bike lying on its side with no wheel on the ground is a crash
    {
        SimConfig cfg;
        cfg.body_contacts = false;
        BikeSpec spec = make_preset(BikePreset::Apex60kW);
        BikeSim sim(spec, cfg);
        TestGround g;
        ChassisState cs;
        const double a = 87 * kDeg;                     // rolled right about the forward axis (-z)
        cs.rot = {0, 0, -std::sin(a / 2), std::cos(a / 2)};
        cs.pos = {0, 0.30, 0};
        sim.reset(cs);
        BikeInput in;
        double t_crash = -1;
        for (int i = 0; i < 240; ++i) {
            ChassisState held = cs;                     // the host's collision shapes hold the chassis: pose pinned
            sim.advance(DT, 1, in, g, held);
            if (sim.telemetry().crashed) { t_crash = (i + 1) * DT; break; }
        }
        const BikeTelemetry& t = sim.telemetry();
        std::printf("    lying at 87 deg lean, wheels clear of the ground: crashed=%d (%s) after %.2f s\n", t.crashed, crash_name(t.crash_reason), t_crash);
        CHECK(t.crashed && t_crash < 0.6, "a downed bike was not reported as crashed");
        CHECK(t.crash_reason == CrashReason::LowSide || t.crash_reason == CrashReason::HighSide, "reason %s", crash_name(t.crash_reason));
        // the same attitude high in the air (a whip) is not a crash
        BikeSim sim2(spec, cfg);
        cs.pos = {0, 6.0, 0};
        cs.lin_vel = {0, 3.0, -12};
        sim2.reset(cs);
        bool crashed = false;
        for (int i = 0; i < 120; ++i) { ChassisState c2 = cs; sim2.advance(DT, 1, in, g, c2); crashed = crashed || sim2.telemetry().crashed; }
        CHECK(!crashed, "a bike laid flat in mid-air must not count as downed");
    }
    // scrape bar (hosted mode): flag in telemetry, and the bar carries load at the tail point
    {
        double vy[2] = {0, 0};
        bool contact[2] = {false, false}, flag[2] = {false, false};
        for (int bar = 0; bar < 2; ++bar) {
            SimConfig cfg;
            cfg.body_contacts = false;
            BikeSpec spec = make_preset(BikePreset::Apex60kW);
            spec.geo.scrape_bar = bar;
            BikeSim sim(spec, cfg);
            TestGround g;
            ChassisState cs;
            const double th = 84 * kDeg;                       // nose-up
            cs.rot = {std::sin(th / 2), 0, 0, std::cos(th / 2)};
            const double yb = spec.geo.tail_y - spec.geo.com_height, zb = spec.geo.tail_z;
            cs.pos = {0, 0.02 - (yb * std::cos(th) - zb * std::sin(th)), 0};      // tail point centre 2 cm above the ground: 2 cm into it
            cs.lin_vel = {0, 0, -4};
            sim.reset(cs);
            BikeInput in;
            ChassisState c2 = cs;
            sim.advance(DT, 1, in, g, c2);
            contact[bar] = sim.telemetry().tail_contact; flag[bar] = sim.telemetry().tail_scrape_bar;
            vy[bar] = c2.lin_vel.y;
        }
        std::printf("    tail point 2 cm into the ground at 84 deg (hosted): tail_contact %d/%d, tail_scrape_bar %d/%d, vertical speed after one step %+.3f (no bar) vs %+.3f m/s (bar)\n",
                    contact[0], contact[1], flag[0], flag[1], vy[0], vy[1]);
        CHECK(contact[0] && contact[1], "tail contact not detected");
        CHECK(!flag[0] && flag[1], "tail_scrape_bar flag");
        CHECK(vy[1] > vy[0] + 0.01, "the scrape bar should carry load");
    }
    // stance offset: added to the rider's CoM shift, clamped
    {
        Rig r(make_preset(BikePreset::Apex60kW));
        r.place(10);
        BikeInput in;
        in.stance_offset = {0.06, 0.04, 0.5};          // z far beyond the clamp
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), 10); r.step(in); }
        const Vec3 off = r.sim.telemetry().rider_offset;
        std::printf("    stance offset (0.06, 0.04, 0.50) -> rider_offset (%.3f, %.3f, %.3f), lean %.1f deg, crashed %d\n", off.x, off.y, off.z,
                    r.sim.telemetry().lean_angle / kDeg, r.sim.telemetry().crashed);
        CHECK(std::fabs(off.x - 0.06) < 0.01 && std::fabs(off.z - 0.15) < 0.01, "offset not applied / clamped: %.3f %.3f", off.x, off.z);
        CHECK(off.y > 0.0 && off.y < 0.08, "vertical stance offset %.3f", off.y);
        CHECK(!r.sim.telemetry().crashed && std::fabs(r.sim.telemetry().lean_angle) < 8 * kDeg, "a 6 cm side shift should be ridden out");
    }
}

// ---- rider moves: bunny hop, manual pull, wheelies every tier can do ----------
const BikePreset kTier[4] = {BikePreset::DiyHub1000W, BikePreset::LightEmoto6kW, BikePreset::Emoto20kW, BikePreset::Apex60kW};

// The Arcade preset of game/settings/handling_mode.gd.
void arcade_assists(BikeSpec& s) {
    s.assist.balance = 1.6; s.assist.low_speed_stability = 2.0; s.assist.max_lean_deg = 42; s.assist.wheelie_assist = 1;
    s.assist.air_control = 1.8; s.assist.grip_lean_margin = 0.72; s.assist.wheelie_control = 1; s.assist.air_stability = 1;
    s.assist.air_spin = 1; s.assist.hop_assist = 1; s.assist.manual_assist = 1;
}

struct HopResult { double clear = 0, air = 0, pitch_lo = 0, pitch_hi = 0; bool crashed = false; int hops = 0; };

// Crouch for `hold` s, let go, watch 3 s. `keyboard`: the crouch input ramps
// like the keyboard's virtual analog (6 1/s) instead of stepping. `fore` is
// held from the start (weight back = -1), with the throttle shut.
HopResult run_hop(int tier, bool arcade, double kmh, double hold, bool keyboard, double fore = 0.0) {
    BikeSpec s = make_preset(kTier[tier]);
    if (arcade) arcade_assists(s);
    Rig r(s);
    r.place(kmh / 3.6);
    BikeInput in;
    in.power_map = PowerMap::Full;
    for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), kmh / 3.6); r.step(in); }
    HopResult h;
    const int hops0 = r.sim.telemetry().hop_count;
    double c = 0;
    for (int i = 0; i < 240 * 3; ++i) {
        const bool held = i * DT < hold;
        if (keyboard) { if (i % 4 == 0) c += ((held ? 1.0 : 0.0) - c) * 0.1; } else c = held ? 1.0 : 0.0;
        in.crouch = c;
        in.body_fore = fore;
        in.throttle = fore != 0 ? 0.0 : cruise_throttle(r.sim.telemetry(), kmh / 3.6);
        const BikeTelemetry& t = r.step(in);
        if (t.airborne) h.air = std::max(h.air, t.air_time);
        h.clear = std::max(h.clear, std::min(t.wheel[0].center.y - s.wheel[0].radius, t.wheel[1].center.y - s.wheel[1].radius));
        h.pitch_lo = std::min(h.pitch_lo, t.pitch_angle);
        h.pitch_hi = std::max(h.pitch_hi, t.pitch_angle);
        h.crashed |= t.crashed;
    }
    h.hops = r.sim.telemetry().hop_count - hops0;
    return h;
}

void test_hop() {
    std::printf("\n[u] bunny hop: crouch = preload, release = pop (flat ground, 25 km/h)\n");
    // wheel clearance (m) of a well-timed hop (0.35 s preload, pad), per tier
    const double lo_r[4] = {0.30, 0.15, 0.07, 0.035}, hi_r[4] = {0.58, 0.36, 0.20, 0.12};
    const double lo_a[4] = {0.45, 0.30, 0.18, 0.13}, hi_a[4] = {0.85, 0.62, 0.42, 0.34};
    double prev = 1e9;
    for (int tier = 0; tier < 4; ++tier) {
        const HopResult pr = run_hop(tier, false, 25, 0.35, false), pa = run_hop(tier, true, 25, 0.35, false);
        const HopResult kr = run_hop(tier, false, 25, 0.60, true), ka = run_hop(tier, true, 25, 0.60, true);
        const HopResult tap = run_hop(tier, false, 25, 0.04, false), late = run_hop(tier, false, 25, 1.6, false);
        std::printf("    tier %d  Realistic: pad %.2f m / %.2f s air, keyboard %.2f m, late (1.6 s) %.2f m, tap %.2f m (pitch %+.0f..%+.0f deg)   Arcade: pad %.2f m / %.2f s, keyboard %.2f m\n",
                    tier + 1, pr.clear, pr.air, kr.clear, late.clear, tap.clear, pr.pitch_lo / kDeg, pr.pitch_hi / kDeg, pa.clear, pa.air, ka.clear);
        CHECK(pr.hops == 1 && pa.hops == 1, "tier %d: one release = one hop (%d, %d)", tier + 1, pr.hops, pa.hops);
        CHECK(pr.clear > lo_r[tier] && pr.clear < hi_r[tier], "tier %d Realistic hop %.2f m, want %.2f..%.2f", tier + 1, pr.clear, lo_r[tier], hi_r[tier]);
        CHECK(pa.clear > lo_a[tier] && pa.clear < hi_a[tier], "tier %d Arcade hop %.2f m, want %.2f..%.2f", tier + 1, pa.clear, lo_a[tier], hi_a[tier]);
        CHECK(pa.clear > pr.clear * 1.2, "tier %d: Arcade should hop higher (%.2f vs %.2f)", tier + 1, pa.clear, pr.clear);
        CHECK(pr.clear < prev, "tier %d: a heavier bike should hop lower (%.2f after %.2f)", tier + 1, pr.clear, prev);
        prev = pr.clear;
        CHECK(kr.clear > 0.6 * pr.clear && ka.clear > 0.6 * pa.clear, "tier %d: the keyboard hop is too weak (%.2f / %.2f)", tier + 1, kr.clear, ka.clear);
        CHECK(tap.clear < 0.5 * pr.clear, "tier %d: a tap should not be a full hop (%.2f)", tier + 1, tap.clear);
        CHECK(late.clear < pr.clear && late.clear > 0.5 * pr.clear, "tier %d: a late release should cost some height (%.2f vs %.2f)", tier + 1, late.clear, pr.clear);
        for (const HopResult* h : {&pr, &pa, &kr, &ka, &tap, &late}) {
            CHECK(!h->crashed, "tier %d: a hop off the flat crashed", tier + 1);
            CHECK(h->pitch_lo > -15 * kDeg && h->pitch_hi < 22 * kDeg, "tier %d: hop pitch %+.0f..%+.0f deg", tier + 1, h->pitch_lo / kDeg, h->pitch_hi / kDeg);
        }
        if (tier == 0) {
            CHECK(pr.air > 0.40 && pr.air < 0.75, "tier 1 hop air time %.2f s", pr.air);
            for (double kmh : {0.0, 10.0, 45.0}) {
                const HopResult h = run_hop(0, false, kmh, 0.35, false);
                CHECK(!h.crashed && std::fabs(h.clear - pr.clear) < 0.12, "tier 1 hop at %.0f km/h: %.2f m (%.2f at 25)%s", kmh, h.clear, pr.clear, h.crashed ? " crashed" : "");
            }
        }
        // weight held back through the hop: no flip, in either mode
        for (int arcade = 0; arcade < 2; ++arcade) {
            const HopResult b = run_hop(tier, arcade != 0, 25, 0.45, false, -1.0);
            CHECK(!b.crashed && b.pitch_hi < 35 * kDeg, "tier %d %s: hop with the weight back: pitch up to %.0f deg%s", tier + 1, arcade ? "Arcade" : "Realistic",
                  b.pitch_hi / kDeg, b.crashed ? ", crashed" : "");
        }
    }
    // no release, no hop; no crouch, no hop; feet off, no hop
    {
        Rig r(make_preset(BikePreset::DiyHub1000W));
        r.place(25 / 3.6);
        BikeInput in;
        double clear = 0;
        for (int i = 0; i < 240 * 4; ++i) {
            in.throttle = cruise_throttle(r.sim.telemetry(), 25 / 3.6);
            in.crouch = i > 240 ? 1.0 : 0.0;
            const BikeTelemetry& t = r.step(in);
            clear = std::max(clear, std::min(t.wheel[0].center.y, t.wheel[1].center.y) - r.spec.wheel[0].radius);
        }
        std::printf("    crouch held for 3 s and never released: %d hops, clearance %.3f m\n", r.sim.telemetry().hop_count, clear);
        CHECK(r.sim.telemetry().hop_count == 0 && clear < 0.02, "a held crouch must not hop");
    }
}

struct LiftResult { double pmax = 0, front_up = 0, crash_t = -1, p_end = 0; };

// Cruise at `kmh`, then throttle (ramping in over `ramp` s, keyboard-like) and
// the weight moving to `fore` (6 1/s), for `secs`.
LiftResult run_lift(int tier, bool arcade, PowerMap map, double kmh, double fore, double throttle, double secs) {
    BikeSpec s = make_preset(kTier[tier]);
    if (arcade) arcade_assists(s);
    Rig r(s);
    r.place(kmh / 3.6);
    BikeInput in;
    in.power_map = map;
    for (int i = 0; i < 720; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), kmh / 3.6); r.step(in); }
    LiftResult w;
    double thr = 0, bf = 0;
    const double ramp = arcade ? 0.08 : 0.18;
    for (int i = 0; i < int(secs * 240); ++i) {
        if (i % 4 == 0) { thr = std::min(throttle, thr + (1.0 / 60) / ramp); bf += (fore - bf) * 0.1; }
        in.throttle = thr;
        in.body_fore = bf;
        const BikeTelemetry& t = r.step(in);
        w.pmax = std::max(w.pmax, t.pitch_angle);
        if (!t.wheel[0].grounded && t.wheel[1].grounded && t.pitch_angle > 8 * kDeg) w.front_up += DT;
        if (t.crashed) { w.crash_t = (i + 1) * DT; break; }
        w.p_end = t.pitch_angle;
    }
    return w;
}

void test_lift() {
    std::printf("\n[v] front wheel up on every tier: weight back + throttle (Full map on tier 1, Street on the others)\n");
    for (int tier = 0; tier < 4; ++tier) {
        const PowerMap map = tier == 0 ? PowerMap::Full : PowerMap::Street;
        // (12 km/h, was 13: the tier 2 bike on its Street map power-wheelies
        // up to about 12.5 km/h, before and after the control-feel changes;
        // at 13 this run sat on that edge, where a 4 ms difference in how the
        // cruise throttle closes decided between 45 and 17 deg.)
        const double kmh = 12;
        const LiftResult r = run_lift(tier, false, map, kmh, -1, 1, 3.0), a = run_lift(tier, true, map, kmh, -1, 1, 3.0);
        const LiftResult n = run_lift(tier, false, map, kmh, 0, 1, 3.0);
        std::printf("    tier %d from %.0f km/h  Realistic: peak %.0f deg, front up %.2f s, end %.0f deg%s   neutral weight: peak %.0f deg   Arcade: peak %.0f deg, front up %.2f s, end %.0f deg%s\n",
                    tier + 1, kmh, r.pmax / kDeg, r.front_up, r.p_end / kDeg, r.crash_t >= 0 ? " (crashed)" : "", n.pmax / kDeg,
                    a.pmax / kDeg, a.front_up, a.p_end / kDeg, a.crash_t >= 0 ? " (crashed)" : "");
        CHECK(r.pmax > 25 * kDeg && r.front_up > 1.5 && r.crash_t < 0, "tier %d Realistic: weight back + throttle should wheelie (peak %.0f deg, %.2f s)%s", tier + 1,
              r.pmax / kDeg, r.front_up, r.crash_t >= 0 ? ", crashed" : "");
        CHECK(a.pmax > 25 * kDeg && a.pmax < 42 * kDeg && a.front_up > 2.0 && a.crash_t < 0 && a.p_end > 24 * kDeg,
              "tier %d Arcade: wheelie should be held near 30 deg (peak %.0f, end %.0f, %.2f s)%s", tier + 1, a.pmax / kDeg, a.p_end / kDeg, a.front_up, a.crash_t >= 0 ? ", crashed" : "");
        if (tier < 2) CHECK(n.pmax < 8 * kDeg, "tier %d: no power wheelie without the weight back (peak %.0f deg)", tier + 1, n.pmax / kDeg);
        // Arcade holds it from any speed
        for (double v : {4.0, 22.0, 35.0}) {
            const LiftResult av = run_lift(tier, true, map, v, -1, 1, 3.0);
            CHECK(av.pmax > 25 * kDeg && av.pmax < 42 * kDeg && av.crash_t < 0, "tier %d Arcade from %.0f km/h: peak %.0f deg%s", tier + 1, v, av.pmax / kDeg, av.crash_t >= 0 ? ", crashed" : "");
        }
    }
    // ... and holdable in Realistic with two keys: throttle on below the hold
    // angle and off above it (ramping like the keyboard), a dab of rear brake
    // when the front goes 6 deg past it
    for (int tier = 0; tier < 2; ++tier) {
        Rig r(make_preset(kTier[tier]));
        r.place(13 / 3.6);
        BikeInput in;
        in.power_map = PowerMap::Full;
        for (int i = 0; i < 720; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), 13 / 3.6); r.step(in); }
        double bf = 0, thr = 0, lo = 1e9, hi = -1e9, in_band = 0, p_prev = 0, rate = 0;
        bool crashed = false;
        const double hold = 30 * kDeg, brk = 6 * kDeg;
        for (int i = 0; i < 240 * 8; ++i) {
            const BikeTelemetry& t0 = r.sim.telemetry();
            if (i % 4 == 0) {
                bf += (-1.0 - bf) * 0.1;
                rate = (t0.pitch_angle - p_prev) * 60; p_prev = t0.pitch_angle;   // what the eye sees
                const bool key = t0.pitch_angle + 0.12 * rate < hold;
                thr = clampd(thr + (key ? 1.0 : -1.0) * (1.0 / 60) / 0.10, 0.0, 1.0);
            }
            in.body_fore = bf;
            in.throttle = thr;
            in.rear_brake = t0.pitch_angle + 0.12 * rate > hold + brk ? 1.0 : 0.0;
            const BikeTelemetry& t = r.step(in);
            crashed |= t.crashed;
            if (i > 240 * 2) { lo = std::min(lo, t.pitch_angle); hi = std::max(hi, t.pitch_angle); }
            if (t.pitch_angle > 25 * kDeg && t.pitch_angle < 60 * kDeg && !t.wheel[0].grounded) in_band += DT;
        }
        std::printf("    tier %d Realistic, Full map, weight back, on/off throttle around 30 deg + rear brake dabs for 8 s: %.1f s between 25 and 60 deg, pitch %.0f..%.0f deg after 2 s, %.0f km/h%s\n",
                    tier + 1, in_band, lo / kDeg, hi / kDeg, r.sim.telemetry().forward_speed * 3.6, crashed ? " (crashed)" : "");
        CHECK(!crashed && in_band > 5.0, "tier %d: a throttle-and-brake wheelie should hold (%.1f s in the band)%s", tier + 1, in_band, crashed ? ", crashed" : "");
    }
    // a manual (no throttle): the front comes up and comes back down
    {
        Rig r(make_preset(BikePreset::DiyHub1000W));
        r.place(25 / 3.6);
        BikeInput in;
        for (int i = 0; i < 480; ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), 25 / 3.6); r.step(in); }
        in.throttle = 0; in.body_fore = -1;
        double pm = 0, up = 0;
        for (int i = 0; i < 240 * 3; ++i) { const BikeTelemetry& t = r.step(in); pm = std::max(pm, t.pitch_angle); if (!t.wheel[0].grounded && t.wheel[1].grounded) up += DT; }
        std::printf("    tier 1 manual pull, no throttle, 25 km/h: peak %.1f deg, front up %.2f s, crashed %d\n", pm / kDeg, up, r.sim.telemetry().crashed);
        CHECK(pm > 4 * kDeg && pm < 25 * kDeg && up > 0.25 && !r.sim.telemetry().crashed, "manual pull: peak %.1f deg, %.2f s", pm / kDeg, up);
    }
    // the flagship on Full still loops if you pin it: about as fast as before
    {
        const LiftResult n = run_lift(3, false, PowerMap::Full, 20, 0, 1, 4.0), b = run_lift(3, false, PowerMap::Full, 20, -1, 1, 4.0);
        const LiftResult h = run_lift(3, false, PowerMap::Full, 20, 0, 0.45, 4.0);
        std::printf("    tier 4 Realistic, Full map from 20 km/h: pinned loops out after %.2f s (weight back: %.2f s); 45 %% throttle: peak %.0f deg%s\n", n.crash_t, b.crash_t,
                    h.pmax / kDeg, h.crash_t >= 0 ? " (crashed)" : "");
        CHECK(n.crash_t > 0.55 && n.crash_t < 1.2, "tier 4 pinned on Full should loop out in about 0.7 s (%.2f)", n.crash_t);
        CHECK(b.crash_t > 0.45 && b.crash_t <= n.crash_t + 0.02, "weight back should loop no later (%.2f vs %.2f)", b.crash_t, n.crash_t);
    }
}

// ---- a steering key held down (keyboard): full lock for seconds, then the other way ----
void test_key_steer() {
    std::printf("\n[w] steering key held for 3 s / 1.5 s each way (keyboard filter: 9 1/s in, 18 1/s across), Realistic\n");
    for (int tier : {0, 1, 3}) for (double kmh : {12.0, 25.0, 45.0}) for (int pattern = 0; pattern < 2; ++pattern) {
        Rig r(make_preset(kTier[tier]));
        r.place(kmh / 3.6);
        BikeInput in;
        in.power_map = PowerMap::Full;
        double st = 0, max_lean = 0, crash_t = -1;
        for (int i = 0; i < 240 * 9; ++i) {
            const double t = i * DT;
            const BikeTelemetry& t0 = r.sim.telemetry();
            double dir = 0;
            if (pattern == 0) dir = t > 2 && t < 5 ? 1 : 0;
            else dir = t > 2 && t < 3.5 ? 1 : (t >= 3.5 && t < 5 ? -1 : 0);
            // KBVirtualAnalog: authority 1 below 6 m/s falling to 0.38 at 32 m/s
            double k = clampd((std::fabs(t0.forward_speed) - 6.0) / 26.0, 0.0, 1.0);
            k = k * k * (3.0 - 2.0 * k);
            const double authority = 1.0 + (0.38 - 1.0) * k;
            const double rate = dir == 0 ? 14.0 : (st * dir < -0.02 ? 18.0 : 9.0);
            st += (dir * authority - st) * (1 - std::exp(-rate * DT));
            in.steer = st;
            in.throttle = cruise_throttle(t0, kmh / 3.6);
            const BikeTelemetry& tt = r.step(in);
            max_lean = std::max(max_lean, std::fabs(tt.lean_angle));
            if (tt.crashed) { crash_t = t; break; }
        }
        std::printf("    tier %d, %2.0f km/h, %s: lean up to %.0f deg%s\n", tier + 1, kmh, pattern == 0 ? "held 3 s" : "1.5 s right then 1.5 s left", max_lean / kDeg,
                    crash_t >= 0 ? " - CRASHED" : "");
        CHECK(crash_t < 0, "tier %d at %.0f km/h: a held steering key crashed the bike after %.2f s (lean %.0f deg)", tier + 1, kmh, crash_t - 2.0, max_lean / kDeg);
        CHECK(max_lean < 56 * kDeg, "tier %d at %.0f km/h: lean %.0f deg", tier + 1, kmh, max_lean / kDeg);
    }
    // The same key with the throttle key held as well (W + D out of a junction):
    // the rider settling back under drive is not a manual pull, and must not
    // lighten the front tyre.
    std::printf("    ... with the throttle pinned, a foot dabbed, no weight-back input:\n");
    for (int tier : {0, 1, 3}) for (double kmh : {8.0, 14.0, 20.0}) {
        Rig r(make_preset(kTier[tier]));
        r.place(kmh / 3.6);
        BikeInput in;
        in.power_map = PowerMap::Street;
        double st = 0, max_pull = 0, crash_t = -1;
        for (int i = 0; i < 240 * 6; ++i) {
            const double t = i * DT;
            const BikeTelemetry& t0 = r.sim.telemetry();
            const double dir = t > 1 && t < 4 ? 1 : 0;
            st += (dir - st) * (1 - std::exp(-(dir == 0 ? 14.0 : 9.0) * DT));
            in.steer = st;
            in.throttle = t > 1 && t < 4 ? 1.0 : cruise_throttle(t0, kmh / 3.6);
            in.leg_out = t > 2 && t < 3 ? -1.0 : 0.0;          // a foot dabbed on the inside and brought back
            in.front_brake = t > 4.5 && t < 5.0 ? 0.5 : 0.0;   // and a squeeze of the brake that is let go again
            const BikeTelemetry& tt = r.step(in);
            max_pull = std::max(max_pull, std::fabs(tt.manual_pull));
            if (tt.crashed) { crash_t = t; break; }
        }
        std::printf("    tier %d from %2.0f km/h: manual pull up to %.1f N m%s\n", tier + 1, kmh, max_pull, crash_t >= 0 ? " - CRASHED" : "");
        CHECK(max_pull == 0, "tier %d from %.0f km/h: %.1f N m of manual pull with no weight-back input", tier + 1, kmh, max_pull);
        if (tier == 0) CHECK(crash_t < 0, "tier 1 from %.0f km/h: throttle and steering keys held crashed the bike after %.2f s", kmh, crash_t - 1.0);
    }
}

// ---------------------------------------------------------------------------
// [x] control feel: what a smooth hand on the stick, throttle and levers gets
// back. Arcade and Realistic are the two presets of game/settings/
// handling_mode.gd.
BikeSpec feel_spec(int tier, bool arcade) {
    BikeSpec s = make_preset(kTier[tier]);
    if (arcade) {
        AssistSpec& a = s.assist;
        a.balance = 1.6; a.low_speed_stability = 2.0; a.max_lean_deg = 42; a.wheelie_assist = 1; a.air_control = 1.8;
        a.grip_lean_margin = 0.72; a.wheelie_control = 1; a.air_stability = 1; a.air_spin = 1; a.hop_assist = 1; a.manual_assist = 1;
    }
    return s;
}
// raised-cosine move from a to b starting at t0 over T (how a thumb moves a stick)
double feel_move(double t, double t0, double T, double a, double b) {
    if (t <= t0) return a;
    if (t >= t0 + T) return b;
    return a + (b - a) * 0.5 * (1.0 - std::cos(kPi * (t - t0) / T));
}
void feel_settle(Rig& r, double v, double secs = 2.5) {
    BikeInput in;
    for (int i = 0; i < (int)(secs / DT); ++i) { in.throttle = cruise_throttle(r.sim.telemetry(), v); r.step(in); }
    r.t = 0;
}

void test_control_feel() {
    std::printf("\n[x] control feel: smooth inputs in, smooth bike out (Realistic / Arcade presets)\n");
    const char* mode_name[2] = {"Realistic", "Arcade"};

    // --- 1. stick step (0.1 s thumb move), held 4 s: rise, overshoot, settling, no hunting
    std::printf("    stick step, lean response:  t63 / t90 (s), overshoot, wander of the settled lean, front-limit easing\n");
    for (int tier : {0, 1, 3}) for (int mode = 0; mode < 2; ++mode) for (double kmh : {25.0, 45.0, 70.0}) for (double amp : {0.5, 1.0}) {
        if (tier == 0 && kmh > 50) continue;
        Rig r(feel_spec(tier, mode == 1));
        const double v = kmh / 3.6;
        r.place(v);
        feel_settle(r, v);
        BikeInput in;
        std::vector<double> lean;
        double ease_min = 1, lim = 0;
        bool crashed = false;
        for (int i = 0; i < (int)(4.25 / DT); ++i) {
            in.steer = feel_move(i * DT, 0.25, 0.10, 0, amp);
            in.throttle = cruise_throttle(r.sim.telemetry(), v);
            const BikeTelemetry& t = r.step(in);
            lean.push_back(t.lean_angle);
            ease_min = std::fmin(ease_min, t.lean_ease);
            lim = t.lean_limit;
            crashed |= t.crashed;
        }
        const int n = (int)lean.size(), i0 = (int)(0.25 / DT);
        double fin = 0;
        for (int i = n - 120; i < n; ++i) fin += lean[i] / 120;
        double pk = 0, lo = 1e9, hi = -1e9, t63 = -1, t90 = -1;
        for (int i = i0; i < n; ++i) {
            pk = std::fmax(pk, lean[i]);
            if (t63 < 0 && lean[i] >= 0.63 * fin) t63 = (i - i0) * DT;
            if (t90 < 0 && lean[i] >= 0.90 * fin) t90 = (i - i0) * DT;
            if (i >= n - 360) { lo = std::fmin(lo, lean[i]); hi = std::fmax(hi, lean[i]); }
        }
        const double over = (pk - fin) / std::fmax(fin, 1e-6);
        std::printf("      tier %d %-9s %2.0f km/h stick %.1f: lean %4.1f deg, %.2f / %.2f s, over %4.1f %%, wander %.2f deg, ease %.2f\n",
                    tier + 1, mode_name[mode], kmh, amp, fin / kDeg, t63, t90, over * 100, (hi - lo) / kDeg, ease_min);
        CHECK(!crashed, "tier %d %s %.0f km/h stick %.1f: crashed", tier + 1, mode_name[mode], kmh, amp);
        // the bike answers: most of the lean a full stick asks for, in well under a second at town speed
        CHECK(fin > 0.85 * amp * lim, "tier %d %s %.0f km/h stick %.1f: settled at %.1f deg of the %.1f asked", tier + 1, mode_name[mode], kmh, amp, fin / kDeg, amp * lim / kDeg);
        CHECK(t63 > 0.25 && t63 < (kmh > 50 ? 0.95 : 0.75), "tier %d %s %.0f km/h stick %.1f: t63 %.2f s", tier + 1, mode_name[mode], kmh, amp, t63);
        CHECK(t90 > 0 && t90 < (kmh > 50 ? 1.45 : 1.10), "tier %d %s %.0f km/h stick %.1f: t90 %.2f s", tier + 1, mode_name[mode], kmh, amp, t90);
        // ... without leaning past what was asked and creeping back (was 25-60 %)
        CHECK(over < (mode == 1 ? 0.10 : 0.15), "tier %d %s %.0f km/h stick %.1f: overshoot %.1f %%", tier + 1, mode_name[mode], kmh, amp, over * 100);
        // ... and a held stick is a held lean: no limit cycle, no hunting of the front-tyre easing on dry asphalt
        // (a slow +-1.3 deg settling wave is left at 70 km/h full stick: the trim taking up the last 2 deg)
        CHECK(hi - lo < 3.0 * kDeg, "tier %d %s %.0f km/h stick %.1f: the settled lean wanders %.2f deg", tier + 1, mode_name[mode], kmh, amp, (hi - lo) / kDeg);
        CHECK(ease_min > 0.85, "tier %d %s %.0f km/h stick %.1f: front-limit easing dropped to %.2f on dry asphalt", tier + 1, mode_name[mode], kmh, amp, ease_min);
    }

    // --- 2. release to centre from full stick: back upright without swinging through
    for (int tier : {1, 3}) for (int mode = 0; mode < 2; ++mode) for (double kmh : {25.0, 70.0}) {
        Rig r(feel_spec(tier, mode == 1));
        const double v = kmh / 3.6;
        r.place(v);
        feel_settle(r, v);
        BikeInput in;
        double lean0 = 0, through = 0, t10 = -1, end_pp = 0;
        for (int i = 0; i < (int)(7.0 / DT); ++i) {
            const double t = i * DT;
            in.steer = t < 3.0 ? feel_move(t, 0.25, 0.10, 0, 1.0) : feel_move(t, 3.0, 0.10, 1.0, 0);
            in.throttle = cruise_throttle(r.sim.telemetry(), v);
            const BikeTelemetry& tt = r.step(in);
            if (t < 3.0) lean0 = tt.lean_angle;
            else {
                through = std::fmax(through, -tt.lean_angle);
                if (t10 < 0 && tt.lean_angle < 0.1 * lean0) t10 = t - 3.0;
                if (t > 6.0) end_pp = std::fmax(end_pp, std::fabs(tt.lean_angle));
            }
        }
        std::printf("    release from full stick, tier %d %-9s %2.0f km/h: from %.1f deg, within 10 %% after %.2f s, swings %.2f deg through, %.2f deg left after 3 s\n",
                    tier + 1, mode_name[mode], kmh, lean0 / kDeg, t10, through / kDeg, end_pp / kDeg);
        CHECK(t10 > 0 && t10 < 1.9, "tier %d %s %.0f km/h: %.2f s to come back upright", tier + 1, mode_name[mode], kmh, t10);
        CHECK(through < 0.10 * lean0, "tier %d %s %.0f km/h: swung %.1f deg through upright (was 8-21 %% of the lean)", tier + 1, mode_name[mode], kmh, through / kDeg);
        CHECK(end_pp < 1.5 * kDeg, "tier %d %s %.0f km/h: still %.2f deg off upright 3 s after the release", tier + 1, mode_name[mode], kmh, end_pp / kDeg);
    }

    // --- 3. walking pace to 18 km/h with half stick held: turns the way asked, tighter the slower
    for (int tier : {0, 1, 3}) for (int mode = 0; mode < 2; ++mode) {
        std::printf("    half stick, tier %d %-9s turn radius (m):", tier + 1, mode_name[mode]);
        double r_prev = 0;
        bool ok_sign = true, ok_mono = true, ok_crash = true;
        for (double v : {1.0, 1.6, 2.0, 2.4, 2.8, 3.2, 3.6, 4.2, 5.0}) {
            Rig r(feel_spec(tier, mode == 1));
            r.place(v);
            feel_settle(r, v, 3.0);
            BikeInput in;
            double yaw = 0, lean = 0, spd = 0;
            int n = 0;
            for (int i = 0; i < (int)(5.0 / DT); ++i) {
                in.steer = feel_move(i * DT, 0.25, 0.10, 0, 0.5);
                in.throttle = cruise_throttle(r.sim.telemetry(), v);
                const BikeTelemetry& t = r.step(in);
                if (i * DT > 4.0) { yaw += t.yaw_rate; lean += t.lean_angle; spd += t.forward_speed; ++n; }
                if (t.crashed) ok_crash = false;
            }
            yaw /= n; lean /= n; spd /= n;
            const double rad = spd / (std::fabs(yaw) > 1e-4 ? yaw : 1e-4);
            std::printf(" %.1f", rad);
            // (+steer = right; a right turn is +lean and a positive yaw_rate in the telemetry)
            if (!(yaw > 0.05 && lean > -0.5 * kDeg)) ok_sign = false;
            if (r_prev > 0 && rad < 0.85 * r_prev) ok_mono = false;
            r_prev = rad;
        }
        std::printf("  at 1.0 .. 5.0 m/s\n");
        CHECK(ok_crash, "tier %d %s: crashed holding half stick at low speed", tier + 1, mode_name[mode]);
        CHECK(ok_sign, "tier %d %s: half stick at low speed turned the wrong way or not at all (was the case at 9-11 km/h)", tier + 1, mode_name[mode]);
        CHECK(ok_mono, "tier %d %s: turn radius does not grow smoothly with speed", tier + 1, mode_name[mode]);
    }

    // --- 4. the lean target is a smooth function of a smooth stick, through every hand-over
    // (ground / wheelie / flight / surface change / slow to a stop): bounded rate and bounded
    // rate change per tick. A jump in it is a jerk at the bars.
    {
        struct Scen { const char* name; int kind; };
        const Scen scen[] = {{"sine sweep 0.2-3 Hz", 0}, {"surface strips (wet, gravel) at half stick", 1}, {"kicker with half stick held", 2},
                             {"slow to a stop and away with half stick", 3}, {"hop in a corner", 4}, {"throttle on / lift in a corner", 5}};
        for (const Scen& sc : scen) for (int mode = 0; mode < 2; ++mode) {
            double worst_rate = 0, worst_step = 0, worst_lean_acc = 0;
            bool crashed = false;
            for (int tier : {1, 3}) {
                Rig r(feel_spec(tier, mode == 1));
                const double v = (sc.kind == 3 ? 20.0 : 40.0) / 3.6;
                if (sc.kind == 1) r.g.strips = {{60, 75, Surface::WetAsphalt}, {90, 105, Surface::Gravel}};
                if (sc.kind == 2) { r.g.ramp_s0 = 60; r.g.ramp_len = 3.0; r.g.ramp_slope = 0.22; }
                r.place(v);
                feel_settle(r, v);
                BikeInput in;
                double tgt_prev = 0, rate_prev = 0, lr_prev = 0, lean_prev = 0, phase = 0;
                const double dur = sc.kind == 0 ? 12.0 : 8.0;
                for (int i = 0; i < (int)(dur / DT); ++i) {
                    const double t = i * DT;
                    const BikeTelemetry& t0 = r.sim.telemetry();
                    in.throttle = cruise_throttle(t0, v);
                    switch (sc.kind) {
                    case 0: { const double f = 0.2 * std::pow(15.0, t / dur); phase += 2 * kPi * f * DT; in.steer = 0.5 * std::sin(phase) * std::fmin(1.0, t / 0.5); break; }
                    case 1: case 2: in.steer = feel_move(t, 0.25, 0.3, 0, sc.kind == 2 ? 0.3 : 0.5); break;
                    case 3:
                        in.steer = feel_move(t, 0.25, 0.3, 0, 0.5);
                        if (t > 1.5 && t < 5.0) { in.throttle = 0; in.front_brake = feel_move(t, 1.5, 0.4, 0, 0.35); in.rear_brake = 0.5 * in.front_brake; }
                        else { in.front_brake = in.rear_brake = 0; if (t >= 5.0) in.throttle = feel_move(t, 5.0, 0.5, 0, 0.5); }
                        break;
                    case 4: in.steer = feel_move(t, 0.25, 0.3, 0, 0.5); in.crouch = t < 2.5 ? feel_move(t, 2.0, 0.15, 0, 1) : feel_move(t, 2.5, 0.05, 1, 0); break;
                    case 5:
                        in.steer = feel_move(t, 0.25, 0.3, 0, 0.5);
                        if (t > 2.0 && t < 3.5) in.throttle = feel_move(t, 2.0, 0.15, in.throttle, 1.0);
                        else if (t >= 3.5 && t < 5.0) in.throttle = feel_move(t, 3.5, 0.10, 1.0, 0.0);
                        break;
                    }
                    const BikeTelemetry& tt = r.step(in);
                    const double rate = (tt.lean_target - tgt_prev) / DT, lr = (tt.lean_angle - lean_prev) / DT;
                    if (i > 2) {
                        worst_rate = std::fmax(worst_rate, std::fabs(rate));
                        worst_step = std::fmax(worst_step, std::fabs(rate - rate_prev));
                        if (!tt.airborne) worst_lean_acc = std::fmax(worst_lean_acc, std::fabs(lr - lr_prev) / DT);
                    }
                    tgt_prev = tt.lean_target; rate_prev = rate; lr_prev = lr; lean_prev = tt.lean_angle;
                    crashed |= tt.crashed;
                }
            }
            std::printf("    %-44s %-9s lean target rate up to %.2f rad/s, rate step %.3f rad/s per tick, roll accel up to %.0f rad/s2\n",
                        sc.name, mode_name[mode], worst_rate, worst_step, worst_lean_acc);
            CHECK(!crashed, "%s, %s: crashed", sc.name, mode_name[mode]);
            // a target that jumped by 0.6 deg in a tick would show as 2.6 rad/s here (the follower's slew is 2.2);
            // its rate turns round through a 20 ms lag (a fifth of the change per tick at most)
            CHECK(worst_rate < 2.6, "%s, %s: lean target moved at %.2f rad/s", sc.name, mode_name[mode], worst_rate);
            CHECK(worst_step < 0.60, "%s, %s: lean target rate jumped %.3f rad/s in one tick", sc.name, mode_name[mode], worst_step);
            // and the bike itself rolls smoothly: wheels on the ground throughout / through a take-off and landing
            CHECK(worst_lean_acc < (sc.kind == 2 || sc.kind == 4 ? 150.0 : 30.0), "%s, %s: roll acceleration %.0f rad/s2", sc.name, mode_name[mode], worst_lean_acc);
        }
    }

    // --- 5. bumpless hand-back after a wheelie with the stick held: the target starts from the
    // lean the bike has when the front wheel comes down (was 20 deg away from it)
    for (int tier : {1, 3}) {
        Rig r(feel_spec(tier, true));
        const double v = 30 / 3.6;
        r.place(v);
        feel_settle(r, v);
        BikeInput in;
        in.power_map = PowerMap::Full;
        double gap_td = -1, pitch_pk = 0;
        bool was_front = true, lifted = false, crashed = false;
        for (int i = 0; i < (int)(8.0 / DT); ++i) {
            const double t = i * DT;
            in.steer = feel_move(t, 1.5, 0.3, 0, 0.6);
            in.body_fore = t < 4.0 ? feel_move(t, 0.3, 0.15, 0, -1) : feel_move(t, 4.0, 0.2, -1, 0);
            in.throttle = t < 4.0 ? feel_move(t, 0.35, 0.12, cruise_throttle(r.sim.telemetry(), v), 0.85) : feel_move(t, 4.0, 0.25, 0.85, 0.1);
            const BikeTelemetry& tt = r.step(in);
            pitch_pk = std::fmax(pitch_pk, tt.pitch_angle);
            if (!tt.wheel[0].grounded && tt.pitch_angle > 15 * kDeg) lifted = true;
            if (lifted && tt.wheel[0].grounded && !was_front && gap_td < 0 && t > 4.0) gap_td = std::fabs(tt.lean_target - tt.lean_angle);
            was_front = tt.wheel[0].grounded;
            crashed |= tt.crashed;
        }
        std::printf("    wheelie with 0.6 stick held, tier %d Arcade: front up to %.0f deg, lean target %.1f deg from the bike's lean at touchdown\n",
                    tier + 1, pitch_pk / kDeg, gap_td / kDeg);
        CHECK(!crashed && lifted && gap_td >= 0, "tier %d: no clean wheelie and touchdown (peak %.0f deg)", tier + 1, pitch_pk / kDeg);
        CHECK(gap_td < 6 * kDeg, "tier %d: lean target %.1f deg away from the bike at front touchdown", tier + 1, gap_td / kDeg);
    }

    // --- 6. drive torque is continuous for a smooth wrist and through a map change
    for (int tier : {1, 3}) {
        Rig r(feel_spec(tier, false));
        const double v = 40 / 3.6;
        r.place(v);
        feel_settle(r, v);
        BikeInput in;
        in.regen_level = 2;
        in.power_map = PowerMap::Eco;
        r.sim.set_state_of_charge(0.80);          // (a full pack takes no regen)
        double tq_prev = r.sim.telemetry().wheel_torque, step_lift = 0, step_regen = 0, step_map = 0, tq_pk = 1, regen_pk = 0, slip_pk = 0, thr0 = 0;
        for (int i = 0; i < (int)(9.0 / DT); ++i) {
            const double t = i * DT;
            if (t < 0.5) thr0 = in.throttle = cruise_throttle(r.sim.telemetry(), v);
            else if (t < 3.0) in.throttle = t < 1.5 ? feel_move(t, 0.5, 0.15, thr0, 0.8) : feel_move(t, 1.5, 0.15, 0.8, 0.0);   // roll on, lift into regen
            else {
                in.throttle = feel_move(t, 3.0, 0.3, 0.0, 0.4);
                in.power_map = t < 5.0 ? PowerMap::Eco : (t < 6.5 ? PowerMap::Race : (t < 8.0 ? PowerMap::Street : PowerMap::Full));
            }
            const BikeTelemetry& tt = r.step(in);
            const double d = std::fabs(tt.wheel_torque - tq_prev);
            // (the drive torque is still on its way out for a moment after
            // the grip is shut: that part belongs to the lift, not to regen)
            const bool driving = in.throttle > 0.02 || tq_prev > 0;
            tq_prev = tt.wheel_torque;
            tq_pk = std::fmax(tq_pk, std::fabs(tt.wheel_torque));
            if (t < 3.0) {
                if (driving) step_lift = std::fmax(step_lift, d);
                else { step_regen = std::fmax(step_regen, d); regen_pk = std::fmax(regen_pk, -tt.wheel_torque); slip_pk = std::fmax(slip_pk, -tt.wheel[1].slip_ratio); }
            } else if (t > 4.5 && !tt.crashed && tt.wheel[0].grounded) step_map = std::fmax(step_map, d);
        }
        std::printf("    tier %d wheel torque (peak %.0f N m): largest change in one tick %.1f N m rolling on and off (0.15 s wrist), %.1f N m as regen comes in (to %.0f N m), %.1f N m across Eco > Race > Street > Full\n",
                    tier + 1, tq_pk, step_lift, step_regen, regen_pk, step_map);
        CHECK(step_lift < 0.10 * tq_pk, "tier %d: torque stepped %.1f N m in a tick with a smooth wrist", tier + 1, step_lift);
        CHECK(regen_pk > 5.0 && step_regen < 0.05 * regen_pk, "tier %d: regen came in %.1f N m in one tick (of %.0f N m)", tier + 1, step_regen, regen_pk);
        // (regen 2 skidded the big bike's rear wheel at 80 % slip on every lift)
        CHECK(slip_pk < 0.30, "tier %d: regen slid the rear tyre to %.0f %% slip on a throttle lift", tier + 1, slip_pk * 100);
        CHECK(step_map < 0.04 * tq_pk, "tier %d: torque stepped %.1f N m in a tick on a power-map change", tier + 1, step_map);
    }

    // --- 6b. a key or a trigger let go and pressed again (the throttle as a
    // step): the controller slews the torque, also where the power limit
    // flattens the top of the grip travel, and the regen leaves under the
    // opening throttle instead of at a stroke
    for (int tier : {1, 3}) {
        Rig r(feel_spec(tier, false));
        const double v = 60 / 3.6;
        r.place(v);
        feel_settle(r, v);
        BikeInput in;
        in.regen_level = 2;
        r.sim.set_state_of_charge(0.80);
        double tq_prev = r.sim.telemetry().wheel_torque, step_pk = 0, tq_pk = 1, ax_prev = 0, jerk_pk = 0, v_prev = r.sim.telemetry().forward_speed;
        for (int i = 0; i < (int)(3.0 / DT); ++i) {
            const double t = i * DT;
            in.throttle = (t >= 0.2 && t < 1.0) || t >= 2.0 ? 1.0 : 0.0;       // on, off (regen comes in), on again
            const BikeTelemetry& tt = r.step(in);
            if (t > 0.1) step_pk = std::fmax(step_pk, std::fabs(tt.wheel_torque - tq_prev));
            tq_prev = tt.wheel_torque;
            tq_pk = std::fmax(tq_pk, std::fabs(tt.wheel_torque));
            if (i % 4 == 3) {                                                  // jerk over 1/60 s
                const double ax = (tt.forward_speed - v_prev) / (4 * DT);
                if (t > 0.1) jerk_pk = std::fmax(jerk_pk, std::fabs(ax - ax_prev) / (4 * DT));
                ax_prev = ax; v_prev = tt.forward_speed;
            }
        }
        std::printf("    tier %d, 60 km/h, throttle as a 0/1 step with regen 2: torque (peak %.0f N m) moves %.1f N m a tick at most, jerk %.0f m/s3\n", tier + 1, tq_pk, step_pk, jerk_pk);
        // (410 m/s3 on tier 4 and 100 on tier 2 before the controller slewed
        // its torque; the small bikes are left direct)
        CHECK(jerk_pk < 160, "tier %d: a stepped throttle jerked the bike at %.0f m/s3", tier + 1, jerk_pk);
    }

    // --- 7. rear brake to a stop: the tyre does not shove the bike back out of the stop
    for (int tier : {1, 3}) {
        Rig r(feel_spec(tier, false));
        r.place(4.0);
        feel_settle(r, 4.0, 1.0);
        BikeInput in;
        double s_max = 0, back = 0, v_min = 0;
        for (int i = 0; i < (int)(4.0 / DT); ++i) {
            in.rear_brake = 0.6 * std::fmin(1.0, i * DT / 0.4);
            const BikeTelemetry& tt = r.step(in);
            s_max = std::fmax(s_max, r.dist());
            back = std::fmax(back, s_max - r.dist());
            v_min = std::fmin(v_min, tt.forward_speed);
        }
        std::printf("    rear brake to a stop, tier %d: rocks back %.1f cm at up to %.2f m/s (fork rebound; was 12 cm at 0.5 m/s with a 270 m/s3 jolt)\n", tier + 1, back * 100, -v_min);
        CHECK(back < 0.08 && v_min > -0.30, "tier %d: pushed back %.1f cm at %.2f m/s after a rear-brake stop", tier + 1, back * 100, -v_min);
    }
}

struct TestEntry { char id; void (*fn)(); };
const TestEntry kTests[] = {{'a', test_rest}, {'b', test_accel}, {'c', test_corner}, {'d', test_slalom},
                            {'e', test_brake}, {'f', test_wheelie}, {'g', test_surfaces}, {'h', test_unsprung},
                            {'i', test_jump}, {'j', test_powertrain}, {'k', test_determinism},
                            {'l', test_misc}, {'m', test_brake_stability}, {'n', test_flight_and_tricks},
                            {'o', test_leg_out}, {'p', test_regen_thermal},
                            {'q', test_air_control}, {'r', test_launch_control}, {'s', test_kerb}, {'t', test_force_crash},
                            {'u', test_hop}, {'v', test_lift}, {'w', test_key_steer}, {'x', test_control_feel}};

}  // namespace

int main(int argc, char** argv) {
    std::string filter;
    for (int i = 1; i < argc; ++i) filter += argv[i];
    std::printf("ebike_core_tests\n");
    for (const TestEntry& t : kTests) {
        if (!filter.empty() && filter.find(t.id) == std::string::npos) continue;
        int before = g_fail;
        t.fn();
        std::printf("    -> [%c] %s\n", t.id, g_fail == before ? "ok" : "FAILED");
    }
    std::printf("\n%d checks, %d failed\n", g_checks, g_fail);
    return g_fail == 0 ? 0 : 1;
}
