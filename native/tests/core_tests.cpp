// Headless verification of the ebike physics core.
//   ebike_core_tests            run everything
//   ebike_core_tests c e        run only the named scenario letters
// Exit code != 0 when any CHECK fails.
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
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

    bool is_plane() const { return whoop_amp == 0 && ramp_len == 0; }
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

struct TestEntry { char id; void (*fn)(); };
const TestEntry kTests[] = {{'a', test_rest}, {'b', test_accel}, {'c', test_corner}, {'d', test_slalom},
                            {'e', test_brake}, {'f', test_wheelie}, {'g', test_surfaces}, {'h', test_unsprung},
                            {'i', test_jump}, {'j', test_powertrain}, {'k', test_determinism},
                            {'l', test_misc}};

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
