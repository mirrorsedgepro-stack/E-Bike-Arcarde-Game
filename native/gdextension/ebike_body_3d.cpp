#include "ebike_body_3d.h"

#include "convert.h"
#include "spec_dict.h"

#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/core/math.hpp>
#include <godot_cpp/variant/utility_functions.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>

using namespace godot;
using ebike_gd::to_eb;
using ebike_gd::to_gd;

namespace {

double clamp_finite(double v, double lo, double hi) {
    return std::isfinite(v) ? std::clamp(v, lo, hi) : 0.0;
}

// ---- telemetry field list ---------------------------------------------------
// The single source of truth for the Dictionary contract at the bottom of
// api.hpp. A visitor sees every field in a fixed order; one visitor builds the
// key table at construction, another refreshes the values each tick.

template <class F>
void visit_wheel(const ebike::WheelTelemetry &w, F &f) {
    f("grounded", w.grounded);
    f("surface", static_cast<int>(w.surface));
    f("load", w.load);
    f("slip_ratio", w.slip_ratio);
    f("slip_angle", w.slip_angle);
    f("spin", w.spin);
    f("long_force", w.long_force);
    f("lat_force", w.lat_force);
    f("grip_usage", w.grip_usage);
    f("susp_travel", w.susp_travel);
    f("susp_travel_norm", w.susp_travel_norm);
    f("susp_velocity", w.susp_velocity);
    f("bottomed", w.bottomed);
    f("bottom_out_force", w.bottom_out_force);
    f("sinkage", w.sinkage);
    f("locked", w.locked);
    f("rotor_temp", w.rotor_temp);
    f("wheel_speed", w.wheel_speed);
    f("brake_fade", w.brake_fade);
    f("contact_point", w.contact_point);
    f("contact_normal", w.contact_normal);
    f("center", w.center);
}

template <class F>
void visit_telemetry(const ebike::BikeTelemetry &t, F &f) {
    f.prefix("front_");
    visit_wheel(t.wheel[0], f);
    f.prefix("rear_");
    visit_wheel(t.wheel[1], f);
    f.prefix("");
    f("speed", t.speed);
    f("forward_speed", t.forward_speed);
    f("lean_angle", t.lean_angle);
    f("pitch_angle", t.pitch_angle);
    f("steer_angle", t.steer_angle);
    f("yaw_rate", t.yaw_rate);
    f("drift_angle", t.drift_angle);
    f("accel_long", t.accel_long);
    f("accel_lat", t.accel_lat);
    f("lean_target", t.lean_target);
    f("lean_limit", t.lean_limit);
    f("lean_ease", t.lean_ease);
    f("airborne", t.airborne);
    f("air_time", t.air_time);
    f("landing_impact", t.landing_impact);
    f("ground_time", t.ground_time);
    f("landing_count", t.landing_count);
    f("bottom_out_count", t.bottom_out_count);
    f("crash_count", t.crash_count);
    f("motor_rpm", t.motor_rpm);
    f("motor_torque", t.motor_torque);
    f("wheel_torque", t.wheel_torque);
    f("power_kw", t.power_kw);
    f("battery_voltage", t.battery_voltage);
    f("battery_current", t.battery_current);
    f("phase_current", t.phase_current);
    f("soc", t.soc);
    f("motor_temp", t.motor_temp);
    f("motor_temp_norm", t.motor_temp_norm);
    f("ctrl_temp", t.ctrl_temp);
    f("ctrl_temp_norm", t.ctrl_temp_norm);
    f("thermal_derate", t.thermal_derate);
    f("power_map", static_cast<int>(t.power_map));
    f("regen_level", t.regen_level);
    f("rider_offset", t.rider_offset);
    f("tail_contact", t.tail_contact);
    f("tail_scrape_speed", t.tail_scrape_speed);
    f("tail_surface", static_cast<int>(t.tail_surface));
    f("crashed", t.crashed);
    f("crash_reason", static_cast<int>(t.crash_reason));
    f("tail_scrape_bar", t.tail_scrape_bar);
    f("rider_english", t.rider_english);
    f("tuck", t.tuck);
    f("lift_control", t.lift_control);
    f("kerb_strike_count", t.kerb_strike_count);
    f("kerb_strike_speed", t.kerb_strike_speed);
    f("kerb_strike_side", t.kerb_strike_side);
    f("kerb_contact", t.kerb_contact);
    f("hop_count", t.hop_count);
    f("hop_strength", t.hop_strength);
    f("manual_pull", t.manual_pull);
}

// Tripwire: a field added to the telemetry structs in api.hpp changes their
// size and fails here until it is added to the visitors above (then update
// the expected size). Keeps the Dictionary contract complete.
static_assert(sizeof(ebike::WheelTelemetry) == 216 && sizeof(ebike::BikeTelemetry) == 824,
        "telemetry structs changed in api.hpp: update visit_wheel()/visit_telemetry() in ebike_body_3d.cpp");

struct KeyCollector {
    std::vector<Variant> &keys;
    String pre;
    void prefix(const char *p) { pre = p; }
    template <class T>
    void operator()(const char *name, const T &) { keys.push_back(StringName(pre + name)); }
};

struct ValueWriter {
    Dictionary &dict;
    const std::vector<Variant> &keys;
    size_t i = 0;
    void prefix(const char *) {}
    void operator()(const char *, bool v) { dict[keys[i++]] = v; }
    void operator()(const char *, int v) { dict[keys[i++]] = v; }
    void operator()(const char *, double v) { dict[keys[i++]] = v; }
    void operator()(const char *, const ebike::Vec3 &v) { dict[keys[i++]] = to_gd(v); }
};

}  // namespace

// ------------------------------------------------------------- lifecycle ----

EBikeBody3D::EBikeBody3D() :
        sig_crashed_("crashed"), sig_landed_("landed"), sig_bottomed_out_("bottomed_out") {
    config_.body_contacts = false;   // Jolt resolves chassis contacts
    config_.crash_detection = true;

    spec_ = ebike::make_preset(static_cast<ebike::BikePreset>(preset_));
    spec_name_ = spec_.name ? spec_.name : "";
    spec_.name = spec_name_.c_str();
    rebuild_sim();

    KeyCollector collector{ telemetry_keys_, String() };
    visit_telemetry(sim_->telemetry(), collector);
    fill_telemetry();

    set_use_custom_integrator(true);
    set_can_sleep(false);
    set_use_continuous_collision_detection(true);
    set_linear_damp_mode(DAMP_MODE_REPLACE);
    set_angular_damp_mode(DAMP_MODE_REPLACE);
    set_linear_damp(0.0);
    set_angular_damp(0.0);
    set_center_of_mass_mode(CENTER_OF_MASS_MODE_CUSTOM);
    set_center_of_mass(Vector3());
    apply_mass_properties();
    update_wheel_locals(Transform3D());
}

EBikeBody3D::~EBikeBody3D() = default;

void EBikeBody3D::_notification(int p_what) {
    if (p_what == NOTIFICATION_READY) {
        ground_.set_exclude(get_rid());
        needs_reset_ = true;
    }
}

void EBikeBody3D::rebuild_sim() {
    if (sim_) {
        const ebike::BikeTelemetry &old = sim_->telemetry();
        count_base_[0] += old.landing_count;
        count_base_[1] += old.bottom_out_count;
        count_base_[2] += old.crash_count;
        count_base_[3] += old.kerb_strike_count;
    }
    sim_ = std::make_unique<ebike::BikeSim>(spec_, config_);
    needs_reset_ = true;
    events_primed_ = false;
}

// The RigidBody3D gets exactly the mass and principal inertia the core
// integrates the chassis with, so Jolt's response to chassis-vs-world contacts
// (crashes, wall hits) is consistent with the core's own dynamics.
void EBikeBody3D::apply_mass_properties() {
    const double mass = sim_->total_mass();
    const Vector3 inertia = to_gd(sim_->inertia_diagonal());
    if (mass > 0.0 && std::isfinite(mass)) {
        set_mass(mass);
    }
    if (inertia.is_finite() && inertia.x > 0 && inertia.y > 0 && inertia.z > 0) {
        set_inertia(inertia);
    }
}

// ---------------------------------------------------------- physics tick ----

void EBikeBody3D::_integrate_forces(PhysicsDirectBodyState3D *p_state) {
    if (p_state == nullptr || !sim_) {
        return;
    }

    if (has_pending_teleport_) {
        has_pending_teleport_ = false;
        p_state->set_transform(pending_teleport_);
        p_state->set_linear_velocity(Vector3());
        p_state->set_angular_velocity(Vector3());
        needs_reset_ = true;
        call_deferred("reset_physics_interpolation");
    }

    const Transform3D xf = p_state->get_transform();
    ebike::ChassisState chassis;
    chassis.pos = to_eb(xf.origin);
    chassis.rot = to_eb(xf.basis.get_rotation_quaternion());
    chassis.lin_vel = to_eb(p_state->get_linear_velocity());
    chassis.ang_vel = to_eb(p_state->get_angular_velocity());

    if (needs_reset_) {
        needs_reset_ = false;
        sim_->reset(chassis);
        events_primed_ = false;
        ++reset_count_;
    }

    const double step = p_state->get_step();
    if (step <= 0.0) {
        return;
    }
    const int substeps = std::clamp(static_cast<int>(std::ceil(step * substeps_hz_ - 1e-6)), 1, 16);

    ground_.begin(p_state->get_space_state());
    const auto t0 = std::chrono::steady_clock::now();
    sim_->advance(step, substeps, input_, ground_, chassis);
    const auto t1 = std::chrono::steady_clock::now();
    rays_last_tick_ = ground_.rays_cast();
    substeps_last_tick_ = substeps;
    ground_.end();

    sim_usec_ = std::chrono::duration<double, std::micro>(t1 - t0).count();
    sim_usec_avg_ += (sim_usec_ - sim_usec_avg_) * 0.02;

    // Velocities only: Jolt integrates the pose and resolves chassis contacts.
    const Vector3 lin = to_gd(chassis.lin_vel);
    const Vector3 ang = to_gd(chassis.ang_vel);
    if (lin.is_finite() && ang.is_finite()) {
        p_state->set_linear_velocity(lin);
        p_state->set_angular_velocity(ang);
    } else {
        // A blown-up core must not poison the physics server.
        ERR_PRINT_ONCE("EBikeBody3D: core returned non-finite velocity; bike reset in place.");
        p_state->set_linear_velocity(Vector3());
        p_state->set_angular_velocity(Vector3());
        needs_reset_ = true;
    }

    // The core samples the wheel centres at the start of its last sub-step,
    // i.e. (substeps-1)/substeps of the way along its own pose integration.
    // Convert them to body space with that pose, otherwise the wheels would
    // trail the frame by speed/substeps_hz metres.
    const Quaternion q0 = xf.basis.get_rotation_quaternion();
    const Quaternion q1 = to_gd(chassis.rot).normalized();
    const real_t k = static_cast<real_t>(substeps - 1) / static_cast<real_t>(substeps);
    const Transform3D sample_pose(Basis(q0.slerp(q1, k)), xf.origin.lerp(to_gd(chassis.pos), k));
    update_wheel_locals(sample_pose.is_finite() ? sample_pose : xf);
    telemetry_dirty_ = true;
    emit_events(counted_telemetry());
}

// Core telemetry with the event counters made monotonic across sim rebuilds.
ebike::BikeTelemetry EBikeBody3D::counted_telemetry() const {
    ebike::BikeTelemetry t = sim_->telemetry();
    t.landing_count += count_base_[0];
    t.bottom_out_count += count_base_[1];
    t.crash_count += count_base_[2];
    t.kerb_strike_count += count_base_[3];
    return t;
}

// Wheel visuals: body-local transform = wheel centre (suspension travel
// included, straight from the core) * steer about the head axis (front only)
// * accumulated spin about the axle.
void EBikeBody3D::update_wheel_locals(const Transform3D &p_body) {
    const ebike::BikeTelemetry &t = sim_->telemetry();
    const Transform3D inv = p_body.affine_inverse();
    const double steer = sim_->steer_angle();
    const Vector3 axis = get_steer_axis();
    for (int i = 0; i < 2; i++) {
        const double spin = std::fmod(sim_->wheel_rotation(i), 6.283185307179586);
        Basis b(Vector3(1, 0, 0), static_cast<real_t>(-spin));   // + = rolling toward -Z
        if (i == 0) {
            b = Basis(axis, static_cast<real_t>(-steer)) * b;    // + = bars right
        }
        Vector3 local = inv.xform(to_gd(t.wheel[i].center));
        if (!local.is_finite() || local.length_squared() > 25.0) {
            local = get_wheel_rest_position(i);                  // before the first tick
        }
        wheel_local_[i] = Transform3D(b, local);
    }
}

void EBikeBody3D::emit_events(const ebike::BikeTelemetry &t) {
    const bool bottomed[2] = { t.wheel[0].bottomed, t.wheel[1].bottomed };
    if (events_primed_) {
        if (t.crash_count != seen_crash_count_) {
            emit_signal(sig_crashed_, static_cast<int>(t.crash_reason));
        }
        // One per real landing: the core ignores wheels skipping over lips
        // and kerbs and the rebound hop after a hard touchdown.
        if (t.landing_count != seen_landing_count_) {
            emit_signal(sig_landed_, t.landing_impact);
        }
        for (int i = 0; i < 2; i++) {
            if (bottomed[i] && !was_bottomed_[i]) {
                emit_signal(sig_bottomed_out_, i, t.wheel[i].bottom_out_force);
            }
        }
    }
    events_primed_ = true;
    seen_crash_count_ = t.crash_count;
    seen_landing_count_ = t.landing_count;
    was_bottomed_[0] = bottomed[0];
    was_bottomed_[1] = bottomed[1];
}

// -------------------------------------------------------- configuration ----

void EBikeBody3D::set_preset(Preset p_preset) {
    ERR_FAIL_INDEX(static_cast<int>(p_preset), static_cast<int>(PRESET_COUNT));
    preset_ = p_preset;
    spec_ = ebike::make_preset(static_cast<ebike::BikePreset>(p_preset));
    spec_name_ = spec_.name ? spec_.name : "";
    spec_.name = spec_name_.c_str();
    rebuild_sim();
    apply_mass_properties();
    update_wheel_locals(Transform3D());
    telemetry_dirty_ = true;
}

void EBikeBody3D::set_substeps_hz(int p_hz) {
    substeps_hz_ = std::clamp(p_hz, 60, 1920);
}

void EBikeBody3D::set_ground_mask(uint32_t p_mask) {
    ground_.set_collision_mask(p_mask);
}

void EBikeBody3D::set_default_surface(SurfaceType p_surface) {
    ERR_FAIL_INDEX(static_cast<int>(p_surface), static_cast<int>(SURFACE_COUNT));
    ground_.set_default_surface(static_cast<ebike::Surface>(p_surface));
    ground_.clear_cache();
}

EBikeBody3D::SurfaceType EBikeBody3D::get_default_surface() const {
    return static_cast<SurfaceType>(ground_.get_default_surface());
}

void EBikeBody3D::set_crash_detection(bool p_enabled) {
    if (config_.crash_detection == p_enabled) {
        return;
    }
    config_.crash_detection = p_enabled;
    rebuild_sim();   // SimConfig is fixed at construction
}

Dictionary EBikeBody3D::get_spec() const {
    return ebike_gd::spec_to_dict(spec_);
}

void EBikeBody3D::set_spec(const Dictionary &p_spec) {
    ebike_gd::spec_from_dict(p_spec, spec_);
    if (p_spec.has("name")) {
        spec_name_ = String(p_spec["name"]).utf8().get_data();
    }
    spec_.name = spec_name_.c_str();
    sim_->set_spec(spec_);
    apply_mass_properties();
}

// ----------------------------------------------------------------- input ----

void EBikeBody3D::set_input(double p_steer, double p_throttle, double p_front_brake, double p_rear_brake,
        double p_body_lat, double p_body_fore, double p_crouch) {
    input_.steer = clamp_finite(p_steer, -1.0, 1.0);
    input_.throttle = clamp_finite(p_throttle, 0.0, 1.0);
    input_.front_brake = clamp_finite(p_front_brake, 0.0, 1.0);
    input_.rear_brake = clamp_finite(p_rear_brake, 0.0, 1.0);
    input_.body_lat = clamp_finite(p_body_lat, -1.0, 1.0);
    input_.body_fore = clamp_finite(p_body_fore, -1.0, 1.0);
    input_.crouch = clamp_finite(p_crouch, 0.0, 1.0);
}

void EBikeBody3D::set_steer(double v) { input_.steer = clamp_finite(v, -1.0, 1.0); }
void EBikeBody3D::set_throttle(double v) { input_.throttle = clamp_finite(v, 0.0, 1.0); }
void EBikeBody3D::set_front_brake(double v) { input_.front_brake = clamp_finite(v, 0.0, 1.0); }
void EBikeBody3D::set_rear_brake(double v) { input_.rear_brake = clamp_finite(v, 0.0, 1.0); }
void EBikeBody3D::set_body_lat(double v) { input_.body_lat = clamp_finite(v, -1.0, 1.0); }
void EBikeBody3D::set_body_fore(double v) { input_.body_fore = clamp_finite(v, -1.0, 1.0); }
void EBikeBody3D::set_crouch(double v) { input_.crouch = clamp_finite(v, 0.0, 1.0); }

void EBikeBody3D::set_trick_input(double p_feet_off, double p_hands_off, double p_leg_out) {
    input_.feet_off = clamp_finite(p_feet_off, 0.0, 1.0);
    input_.hands_off = clamp_finite(p_hands_off, 0.0, 1.0);
    input_.leg_out = clamp_finite(p_leg_out, -1.0, 1.0);
}
void EBikeBody3D::set_feet_off(double v) { input_.feet_off = clamp_finite(v, 0.0, 1.0); }
void EBikeBody3D::set_hands_off(double v) { input_.hands_off = clamp_finite(v, 0.0, 1.0); }
void EBikeBody3D::set_leg_out(double v) { input_.leg_out = clamp_finite(v, -1.0, 1.0); }
void EBikeBody3D::set_stance_offset(const Vector3 &p_offset) {
    input_.stance_offset = { clamp_finite(p_offset.x, -0.15, 0.15), clamp_finite(p_offset.y, -0.15, 0.15),
        clamp_finite(p_offset.z, -0.15, 0.15) };
}
Vector3 EBikeBody3D::get_stance_offset() const {
    return Vector3(input_.stance_offset.x, input_.stance_offset.y, input_.stance_offset.z);
}
void EBikeBody3D::force_crash(CrashReason p_reason) {
    const int r = static_cast<int>(p_reason);
    sim_->force_crash(r > 0 && r <= static_cast<int>(CRASH_FORCED) ? static_cast<ebike::CrashReason>(r) : ebike::CrashReason::Forced);
    telemetry_dirty_ = true;
}

void EBikeBody3D::set_power_map(PowerMapMode p_map) {
    input_.power_map = static_cast<ebike::PowerMap>(
            std::clamp(static_cast<int>(p_map), 0, static_cast<int>(POWER_MAP_COUNT) - 1));
}

void EBikeBody3D::set_regen_level(int p_level) {
    input_.regen_level = std::clamp(p_level, 0, 3);
}

// ------------------------------------------------------- state/telemetry ----

void EBikeBody3D::fill_telemetry() {
    ValueWriter writer{ telemetry_, telemetry_keys_ };
    visit_telemetry(counted_telemetry(), writer);
    telemetry_dirty_ = false;
}

Dictionary EBikeBody3D::get_telemetry() {
    if (telemetry_dirty_) {
        fill_telemetry();
    }
    return telemetry_;
}

Transform3D EBikeBody3D::get_wheel_transform(int p_wheel) const {
    ERR_FAIL_INDEX_V(p_wheel, 2, Transform3D());
    return wheel_local_[p_wheel];
}

// Axle position in body space at static sag, derived from the spec.
Vector3 EBikeBody3D::get_wheel_rest_position(int p_wheel) const {
    ERR_FAIL_INDEX_V(p_wheel, 2, Vector3());
    const ebike::GeometrySpec &g = spec_.geo;
    const double z = (p_wheel == 0) ? -g.wheelbase * g.com_rear_bias : g.wheelbase * (1.0 - g.com_rear_bias);
    return Vector3(0, static_cast<real_t>(spec_.wheel[p_wheel].radius - g.com_height), static_cast<real_t>(z));
}

double EBikeBody3D::get_wheel_radius(int p_wheel) const {
    ERR_FAIL_INDEX_V(p_wheel, 2, 0.0);
    return spec_.wheel[p_wheel].radius;
}

double EBikeBody3D::get_steer_angle() const {
    return sim_->steer_angle();
}

// Head-tube axis in body space, pointing up and back.
Vector3 EBikeBody3D::get_steer_axis() const {
    const double ha = Math::deg_to_rad(spec_.geo.head_angle_deg);
    return Vector3(0, static_cast<real_t>(std::sin(ha)), static_cast<real_t>(std::cos(ha)));
}

double EBikeBody3D::get_speed() const {
    return sim_->telemetry().speed;
}

double EBikeBody3D::get_speed_kmh() const {
    return sim_->telemetry().speed * 3.6;
}

bool EBikeBody3D::is_crashed() const {
    return sim_->telemetry().crashed;
}

// Applied at the start of the next physics tick, from inside
// _integrate_forces, which is the only place a RigidBody3D can be teleported
// without fighting the physics server.
void EBikeBody3D::reset_bike(const Transform3D &p_transform) {
    pending_teleport_ = p_transform.orthonormalized();
    has_pending_teleport_ = true;
    sim_->clear_crash();
    if (!is_inside_tree()) {
        set_transform(pending_teleport_);
    }
}

void EBikeBody3D::clear_crash() {
    sim_->clear_crash();
    telemetry_dirty_ = true;
}

void EBikeBody3D::set_state_of_charge(double p_soc) {
    sim_->set_state_of_charge(clamp_finite(p_soc, 0.0, 1.0));
    telemetry_dirty_ = true;
}

double EBikeBody3D::get_state_of_charge() const {
    return sim_->telemetry().soc;
}

String EBikeBody3D::get_surface_name(int p_surface) {
    if (p_surface < 0 || p_surface >= static_cast<int>(SURFACE_COUNT)) {
        return String("unknown");
    }
    return String(ebike_gd::GodotGroundQuery::surface_short_name(static_cast<ebike::Surface>(p_surface)));
}

Dictionary EBikeBody3D::get_surface_params(int p_surface) {
    Dictionary d;
    ERR_FAIL_INDEX_V(p_surface, static_cast<int>(SURFACE_COUNT), d);
    const ebike::SurfaceParams &p = ebike::surface_params(static_cast<ebike::Surface>(p_surface));
    d["name"] = String(p.name ? p.name : "");
    d["mu_long"] = p.mu_long;
    d["mu_lat"] = p.mu_lat;
    d["slide_ratio"] = p.slide_ratio;
    d["stiffness"] = p.stiffness;
    d["rolling_resist"] = p.rolling_resist;
    d["sinkage"] = p.sinkage;
    d["sink_drag"] = p.sink_drag;
    d["roughness_amp"] = p.roughness_amp;
    d["roughness_freq"] = p.roughness_freq;
    d["roost"] = p.roost;
    d["haptic_gain"] = p.haptic_gain;
    return d;
}

// --------------------------------------------------------------- binding ----

void EBikeBody3D::_bind_methods() {
    ClassDB::bind_method(D_METHOD("set_preset", "preset"), &EBikeBody3D::set_preset);
    ClassDB::bind_method(D_METHOD("get_preset"), &EBikeBody3D::get_preset);
    ClassDB::bind_method(D_METHOD("set_substeps_hz", "hz"), &EBikeBody3D::set_substeps_hz);
    ClassDB::bind_method(D_METHOD("get_substeps_hz"), &EBikeBody3D::get_substeps_hz);
    ClassDB::bind_method(D_METHOD("set_ground_mask", "mask"), &EBikeBody3D::set_ground_mask);
    ClassDB::bind_method(D_METHOD("get_ground_mask"), &EBikeBody3D::get_ground_mask);
    ClassDB::bind_method(D_METHOD("set_default_surface", "surface"), &EBikeBody3D::set_default_surface);
    ClassDB::bind_method(D_METHOD("get_default_surface"), &EBikeBody3D::get_default_surface);
    ClassDB::bind_method(D_METHOD("set_crash_detection", "enabled"), &EBikeBody3D::set_crash_detection);
    ClassDB::bind_method(D_METHOD("get_crash_detection"), &EBikeBody3D::get_crash_detection);
    ClassDB::bind_method(D_METHOD("clear_surface_cache"), &EBikeBody3D::clear_surface_cache);
    ClassDB::bind_method(D_METHOD("get_spec"), &EBikeBody3D::get_spec);
    ClassDB::bind_method(D_METHOD("set_spec", "spec"), &EBikeBody3D::set_spec);

    ClassDB::bind_method(D_METHOD("set_input", "steer", "throttle", "front_brake", "rear_brake", "body_lat", "body_fore", "crouch"),
            &EBikeBody3D::set_input, DEFVAL(0.0), DEFVAL(0.0), DEFVAL(0.0));
    ClassDB::bind_method(D_METHOD("set_steer", "value"), &EBikeBody3D::set_steer);
    ClassDB::bind_method(D_METHOD("get_steer"), &EBikeBody3D::get_steer);
    ClassDB::bind_method(D_METHOD("set_throttle", "value"), &EBikeBody3D::set_throttle);
    ClassDB::bind_method(D_METHOD("get_throttle"), &EBikeBody3D::get_throttle);
    ClassDB::bind_method(D_METHOD("set_front_brake", "value"), &EBikeBody3D::set_front_brake);
    ClassDB::bind_method(D_METHOD("get_front_brake"), &EBikeBody3D::get_front_brake);
    ClassDB::bind_method(D_METHOD("set_rear_brake", "value"), &EBikeBody3D::set_rear_brake);
    ClassDB::bind_method(D_METHOD("get_rear_brake"), &EBikeBody3D::get_rear_brake);
    ClassDB::bind_method(D_METHOD("set_body_lat", "value"), &EBikeBody3D::set_body_lat);
    ClassDB::bind_method(D_METHOD("get_body_lat"), &EBikeBody3D::get_body_lat);
    ClassDB::bind_method(D_METHOD("set_body_fore", "value"), &EBikeBody3D::set_body_fore);
    ClassDB::bind_method(D_METHOD("get_body_fore"), &EBikeBody3D::get_body_fore);
    ClassDB::bind_method(D_METHOD("set_crouch", "value"), &EBikeBody3D::set_crouch);
    ClassDB::bind_method(D_METHOD("get_crouch"), &EBikeBody3D::get_crouch);
    ClassDB::bind_method(D_METHOD("set_trick_input", "feet_off", "hands_off", "leg_out"), &EBikeBody3D::set_trick_input, DEFVAL(0.0));
    ClassDB::bind_method(D_METHOD("set_feet_off", "value"), &EBikeBody3D::set_feet_off);
    ClassDB::bind_method(D_METHOD("get_feet_off"), &EBikeBody3D::get_feet_off);
    ClassDB::bind_method(D_METHOD("set_hands_off", "value"), &EBikeBody3D::set_hands_off);
    ClassDB::bind_method(D_METHOD("get_hands_off"), &EBikeBody3D::get_hands_off);
    ClassDB::bind_method(D_METHOD("set_leg_out", "value"), &EBikeBody3D::set_leg_out);
    ClassDB::bind_method(D_METHOD("get_leg_out"), &EBikeBody3D::get_leg_out);
    ClassDB::bind_method(D_METHOD("set_power_map", "power_map"), &EBikeBody3D::set_power_map);
    ClassDB::bind_method(D_METHOD("get_power_map"), &EBikeBody3D::get_power_map);
    ClassDB::bind_method(D_METHOD("set_regen_level", "level"), &EBikeBody3D::set_regen_level);
    ClassDB::bind_method(D_METHOD("get_regen_level"), &EBikeBody3D::get_regen_level);

    ClassDB::bind_method(D_METHOD("get_telemetry"), &EBikeBody3D::get_telemetry);
    ClassDB::bind_method(D_METHOD("get_wheel_transform", "wheel"), &EBikeBody3D::get_wheel_transform);
    ClassDB::bind_method(D_METHOD("get_wheel_rest_position", "wheel"), &EBikeBody3D::get_wheel_rest_position);
    ClassDB::bind_method(D_METHOD("get_wheel_radius", "wheel"), &EBikeBody3D::get_wheel_radius);
    ClassDB::bind_method(D_METHOD("get_steer_angle"), &EBikeBody3D::get_steer_angle);
    ClassDB::bind_method(D_METHOD("get_steer_axis"), &EBikeBody3D::get_steer_axis);
    ClassDB::bind_method(D_METHOD("get_speed"), &EBikeBody3D::get_speed);
    ClassDB::bind_method(D_METHOD("get_speed_kmh"), &EBikeBody3D::get_speed_kmh);
    ClassDB::bind_method(D_METHOD("is_crashed"), &EBikeBody3D::is_crashed);
    ClassDB::bind_method(D_METHOD("reset_bike", "transform"), &EBikeBody3D::reset_bike);
    ClassDB::bind_method(D_METHOD("clear_crash"), &EBikeBody3D::clear_crash);
    ClassDB::bind_method(D_METHOD("get_reset_count"), &EBikeBody3D::get_reset_count);
    ClassDB::bind_method(D_METHOD("force_crash", "reason"), &EBikeBody3D::force_crash, DEFVAL(CRASH_FORCED));
    ClassDB::bind_method(D_METHOD("set_stance_offset", "offset"), &EBikeBody3D::set_stance_offset);
    ClassDB::bind_method(D_METHOD("get_stance_offset"), &EBikeBody3D::get_stance_offset);
    ClassDB::bind_method(D_METHOD("set_state_of_charge", "soc"), &EBikeBody3D::set_state_of_charge);
    ClassDB::bind_method(D_METHOD("get_state_of_charge"), &EBikeBody3D::get_state_of_charge);
    ClassDB::bind_method(D_METHOD("get_sim_time_usec"), &EBikeBody3D::get_sim_time_usec);
    ClassDB::bind_method(D_METHOD("get_sim_time_avg_usec"), &EBikeBody3D::get_sim_time_avg_usec);
    ClassDB::bind_method(D_METHOD("get_rays_last_tick"), &EBikeBody3D::get_rays_last_tick);
    ClassDB::bind_method(D_METHOD("get_substeps_last_tick"), &EBikeBody3D::get_substeps_last_tick);

    ClassDB::bind_static_method("EBikeBody3D", D_METHOD("get_surface_name", "surface"), &EBikeBody3D::get_surface_name);
    ClassDB::bind_static_method("EBikeBody3D", D_METHOD("get_surface_params", "surface"), &EBikeBody3D::get_surface_params);

    ADD_GROUP("Bike", "");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "preset", PROPERTY_HINT_ENUM, "DIY Hub 1000W,Light E-Moto 6kW,E-Moto 20kW,Apex 60kW"),
            "set_preset", "get_preset");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "substeps_hz", PROPERTY_HINT_RANGE, "60,1920,1"), "set_substeps_hz", "get_substeps_hz");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "ground_mask", PROPERTY_HINT_LAYERS_3D_PHYSICS), "set_ground_mask", "get_ground_mask");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "default_surface", PROPERTY_HINT_ENUM,
                         "Dry Asphalt,Wet Asphalt,Paint/Metal,Pump Tarmac,Hardpack,Gravel,Mud,Sand,Grass,Wood"),
            "set_default_surface", "get_default_surface");
    ADD_PROPERTY(PropertyInfo(Variant::BOOL, "crash_detection"), "set_crash_detection", "get_crash_detection");

    // Inputs are runtime state: scriptable, not saved with the scene.
    ADD_GROUP("Input", "");
    const uint32_t rt = PROPERTY_USAGE_NONE;
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "steer", PROPERTY_HINT_RANGE, "-1,1,0.001", rt), "set_steer", "get_steer");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "throttle", PROPERTY_HINT_RANGE, "0,1,0.001", rt), "set_throttle", "get_throttle");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "front_brake", PROPERTY_HINT_RANGE, "0,1,0.001", rt), "set_front_brake", "get_front_brake");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "rear_brake", PROPERTY_HINT_RANGE, "0,1,0.001", rt), "set_rear_brake", "get_rear_brake");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "body_lat", PROPERTY_HINT_RANGE, "-1,1,0.001", rt), "set_body_lat", "get_body_lat");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "body_fore", PROPERTY_HINT_RANGE, "-1,1,0.001", rt), "set_body_fore", "get_body_fore");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "crouch", PROPERTY_HINT_RANGE, "0,1,0.001", rt), "set_crouch", "get_crouch");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "feet_off", PROPERTY_HINT_RANGE, "0,1,0.001", rt), "set_feet_off", "get_feet_off");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "hands_off", PROPERTY_HINT_RANGE, "0,1,0.001", rt), "set_hands_off", "get_hands_off");
    ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "leg_out", PROPERTY_HINT_RANGE, "-1,1,0.001", rt), "set_leg_out", "get_leg_out");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "power_map", PROPERTY_HINT_ENUM, "Eco,Street,Race,Full", rt), "set_power_map", "get_power_map");
    ADD_PROPERTY(PropertyInfo(Variant::INT, "regen_level", PROPERTY_HINT_RANGE, "0,3,1", rt), "set_regen_level", "get_regen_level");

    ADD_SIGNAL(MethodInfo("crashed", PropertyInfo(Variant::INT, "reason")));
    ADD_SIGNAL(MethodInfo("landed", PropertyInfo(Variant::FLOAT, "impact")));
    ADD_SIGNAL(MethodInfo("bottomed_out", PropertyInfo(Variant::INT, "wheel"), PropertyInfo(Variant::FLOAT, "force")));

    BIND_ENUM_CONSTANT(PRESET_DIY_HUB_1000W);
    BIND_ENUM_CONSTANT(PRESET_LIGHT_EMOTO_6KW);
    BIND_ENUM_CONSTANT(PRESET_EMOTO_20KW);
    BIND_ENUM_CONSTANT(PRESET_APEX_60KW);
    BIND_ENUM_CONSTANT(PRESET_COUNT);

    BIND_ENUM_CONSTANT(SURFACE_DRY_ASPHALT);
    BIND_ENUM_CONSTANT(SURFACE_WET_ASPHALT);
    BIND_ENUM_CONSTANT(SURFACE_PAINT_METAL);
    BIND_ENUM_CONSTANT(SURFACE_PUMP_TARMAC);
    BIND_ENUM_CONSTANT(SURFACE_HARDPACK);
    BIND_ENUM_CONSTANT(SURFACE_GRAVEL);
    BIND_ENUM_CONSTANT(SURFACE_MUD);
    BIND_ENUM_CONSTANT(SURFACE_SAND);
    BIND_ENUM_CONSTANT(SURFACE_GRASS);
    BIND_ENUM_CONSTANT(SURFACE_WOOD);
    BIND_ENUM_CONSTANT(SURFACE_COUNT);

    BIND_ENUM_CONSTANT(POWER_MAP_ECO);
    BIND_ENUM_CONSTANT(POWER_MAP_STREET);
    BIND_ENUM_CONSTANT(POWER_MAP_RACE);
    BIND_ENUM_CONSTANT(POWER_MAP_FULL);
    BIND_ENUM_CONSTANT(POWER_MAP_COUNT);

    BIND_ENUM_CONSTANT(CRASH_NONE);
    BIND_ENUM_CONSTANT(CRASH_LOW_SIDE);
    BIND_ENUM_CONSTANT(CRASH_HIGH_SIDE);
    BIND_ENUM_CONSTANT(CRASH_LOOP_OUT);
    BIND_ENUM_CONSTANT(CRASH_ENDO);
    BIND_ENUM_CONSTANT(CRASH_IMPACT);
    BIND_ENUM_CONSTANT(CRASH_TRICK_BAIL);
    BIND_ENUM_CONSTANT(CRASH_FORCED);

    BIND_ENUM_CONSTANT(WHEEL_FRONT);
    BIND_ENUM_CONSTANT(WHEEL_REAR);
}

// The enum mirrors must track api.hpp.
static_assert(static_cast<int>(EBikeBody3D::SURFACE_COUNT) == static_cast<int>(ebike::Surface::Count));
static_assert(static_cast<int>(EBikeBody3D::PRESET_COUNT) == static_cast<int>(ebike::BikePreset::Count));
static_assert(static_cast<int>(EBikeBody3D::POWER_MAP_COUNT) == static_cast<int>(ebike::PowerMap::Count));
static_assert(static_cast<int>(EBikeBody3D::CRASH_IMPACT) == static_cast<int>(ebike::CrashReason::Impact));
static_assert(static_cast<int>(EBikeBody3D::CRASH_TRICK_BAIL) == static_cast<int>(ebike::CrashReason::TrickBail));
static_assert(static_cast<int>(EBikeBody3D::CRASH_FORCED) == static_cast<int>(ebike::CrashReason::Forced));
