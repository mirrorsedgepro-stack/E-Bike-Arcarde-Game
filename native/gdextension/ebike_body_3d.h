// EBikeBody3D — RigidBody3D driven by the engine-independent ebike::BikeSim.
//
// Division of labour with Jolt:
//   * BikeSim owns tyres, suspension, powertrain, rider and steering. Each
//     physics tick it is advanced in fixed sub-steps (<= 1/substeps_hz s) and
//     returns new chassis velocities.
//   * Jolt owns the chassis pose integration and chassis-vs-world collisions.
//     custom_integrator is on, so Jolt adds no gravity/damping of its own.
// The body origin is the nominal bike+rider centre of mass (see api.hpp).
#pragma once
#include "ground_query.h"

#include <ebike/api.hpp>

#include <godot_cpp/classes/physics_direct_body_state3d.hpp>
#include <godot_cpp/classes/rigid_body3d.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/transform3d.hpp>

#include <memory>
#include <string>
#include <vector>

class EBikeBody3D : public godot::RigidBody3D {
    GDCLASS(EBikeBody3D, godot::RigidBody3D)

public:
    enum Preset {
        PRESET_DIY_HUB_1000W = 0,
        PRESET_LIGHT_EMOTO_6KW,
        PRESET_EMOTO_20KW,
        PRESET_APEX_60KW,
        PRESET_COUNT,
    };
    enum SurfaceType {
        SURFACE_DRY_ASPHALT = 0,
        SURFACE_WET_ASPHALT,
        SURFACE_PAINT_METAL,
        SURFACE_PUMP_TARMAC,
        SURFACE_HARDPACK,
        SURFACE_GRAVEL,
        SURFACE_MUD,
        SURFACE_SAND,
        SURFACE_GRASS,
        SURFACE_WOOD,
        SURFACE_COUNT,
    };
    enum PowerMapMode {
        POWER_MAP_ECO = 0,
        POWER_MAP_STREET,
        POWER_MAP_RACE,
        POWER_MAP_FULL,
        POWER_MAP_COUNT,
    };
    enum CrashReason {
        CRASH_NONE = 0,
        CRASH_LOW_SIDE,
        CRASH_HIGH_SIDE,
        CRASH_LOOP_OUT,
        CRASH_ENDO,
        CRASH_IMPACT,
        CRASH_TRICK_BAIL,   // landed with feet / hands off the bike
        CRASH_FORCED,       // force_crash() without a better reason
    };
    enum Wheel {
        WHEEL_FRONT = 0,
        WHEEL_REAR = 1,
    };

    EBikeBody3D();
    ~EBikeBody3D() override;

    void _integrate_forces(godot::PhysicsDirectBodyState3D *p_state) override;

    // --- configuration ---
    void set_preset(Preset p_preset);
    Preset get_preset() const { return preset_; }
    void set_substeps_hz(int p_hz);
    int get_substeps_hz() const { return substeps_hz_; }
    void set_ground_mask(uint32_t p_mask);
    uint32_t get_ground_mask() const { return ground_.get_collision_mask(); }
    void set_default_surface(SurfaceType p_surface);
    SurfaceType get_default_surface() const;
    void set_crash_detection(bool p_enabled);
    bool get_crash_detection() const { return config_.crash_detection; }
    void clear_surface_cache() { ground_.clear_cache(); }

    godot::Dictionary get_spec() const;
    void set_spec(const godot::Dictionary &p_spec);

    // --- input ---
    void set_input(double p_steer, double p_throttle, double p_front_brake, double p_rear_brake,
            double p_body_lat, double p_body_fore, double p_crouch);
    void set_steer(double v);
    double get_steer() const { return input_.steer; }
    void set_throttle(double v);
    double get_throttle() const { return input_.throttle; }
    void set_front_brake(double v);
    double get_front_brake() const { return input_.front_brake; }
    void set_rear_brake(double v);
    double get_rear_brake() const { return input_.rear_brake; }
    void set_body_lat(double v);
    double get_body_lat() const { return input_.body_lat; }
    void set_body_fore(double v);
    double get_body_fore() const { return input_.body_fore; }
    void set_crouch(double v);
    double get_crouch() const { return input_.crouch; }
    // Trick state (written by the rider rig every physics tick). Separate from
    // set_input() so its signature stays as it was.
    void set_trick_input(double p_feet_off, double p_hands_off, double p_leg_out);
    void set_feet_off(double v);
    double get_feet_off() const { return input_.feet_off; }
    void set_hands_off(double v);
    double get_hands_off() const { return input_.hands_off; }
    void set_leg_out(double v);
    double get_leg_out() const { return input_.leg_out; }
    // Stance CoM shift (body frame metres, x right, y up, z BACK; +-0.15 m).
    void set_stance_offset(const godot::Vector3 &p_offset);
    godot::Vector3 get_stance_offset() const;
    // Crash the bike from outside (NPC impact, scripted bail): emits `crashed`.
    void force_crash(CrashReason p_reason = CRASH_FORCED);
    void set_power_map(PowerMapMode p_map);
    PowerMapMode get_power_map() const { return static_cast<PowerMapMode>(input_.power_map); }
    void set_regen_level(int p_level);
    int get_regen_level() const { return input_.regen_level; }

    // --- state / telemetry ---
    godot::Dictionary get_telemetry();
    godot::Transform3D get_wheel_transform(int p_wheel) const;
    godot::Vector3 get_wheel_rest_position(int p_wheel) const;
    double get_wheel_radius(int p_wheel) const;
    double get_steer_angle() const;
    godot::Vector3 get_steer_axis() const;
    double get_speed() const;
    double get_speed_kmh() const;
    bool is_crashed() const;
    void reset_bike(const godot::Transform3D &p_transform);
    void clear_crash();
    /// How often the simulation was re-seated on the body's pose (reset_bike(),
    /// a new spec, entering the tree): whatever the bike did before is over.
    int get_reset_count() const { return reset_count_; }
    void set_state_of_charge(double p_soc);
    double get_state_of_charge() const;
    double get_sim_time_usec() const { return sim_usec_; }
    double get_sim_time_avg_usec() const { return sim_usec_avg_; }
    int get_rays_last_tick() const { return rays_last_tick_; }
    int get_substeps_last_tick() const { return substeps_last_tick_; }

    // Native access for sibling nodes in this library (not bound to script).
    const ebike::BikeSim *native_sim() const { return sim_.get(); }
    const ebike::BikeInput &native_input() const { return input_; }

    static godot::String get_surface_name(int p_surface);
    static godot::Dictionary get_surface_params(int p_surface);

protected:
    static void _bind_methods();
    void _notification(int p_what);

private:
    void rebuild_sim();
    void apply_mass_properties();
    void update_wheel_locals(const godot::Transform3D &p_body);
    void fill_telemetry();
    void emit_events(const ebike::BikeTelemetry &t);
    ebike::BikeTelemetry counted_telemetry() const;

    ebike::BikeSpec spec_;
    std::string spec_name_;          // storage behind spec_.name
    ebike::SimConfig config_;
    std::unique_ptr<ebike::BikeSim> sim_;
    ebike::BikeInput input_;
    ebike_gd::GodotGroundQuery ground_;

    Preset preset_ = PRESET_LIGHT_EMOTO_6KW;
    int substeps_hz_ = 240;

    bool needs_reset_ = true;        // (re)seat the sim on the body's pose next tick
    bool has_pending_teleport_ = false;
    int reset_count_ = 0;
    godot::Transform3D pending_teleport_;

    // Telemetry dictionary is allocated once and refreshed in place.
    godot::Dictionary telemetry_;
    std::vector<godot::Variant> telemetry_keys_;
    bool telemetry_dirty_ = true;

    godot::Transform3D wheel_local_[2];

    // Signals follow the core's event counters (landings are debounced and
    // rebound-filtered there); bottom-out keeps a per-wheel edge for its
    // wheel/force arguments.
    int seen_landing_count_ = 0;
    int seen_crash_count_ = 0;
    bool was_bottomed_[2] = { false, false };
    bool events_primed_ = false;
    // The telemetry counters are monotonic for the life of the node: counts of
    // sims replaced by rebuild_sim() are carried here.
    int count_base_[4] = { 0, 0, 0, 0 };   // landing, bottom_out, crash, kerb_strike

    double sim_usec_ = 0.0;
    double sim_usec_avg_ = 0.0;
    int rays_last_tick_ = 0;
    int substeps_last_tick_ = 0;

    godot::StringName sig_crashed_, sig_landed_, sig_bottomed_out_;
};

VARIANT_ENUM_CAST(EBikeBody3D::Preset);
VARIANT_ENUM_CAST(EBikeBody3D::SurfaceType);
VARIANT_ENUM_CAST(EBikeBody3D::PowerMapMode);
VARIANT_ENUM_CAST(EBikeBody3D::CrashReason);
VARIANT_ENUM_CAST(EBikeBody3D::Wheel);
