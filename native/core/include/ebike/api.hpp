// ebike/api.hpp — PUBLIC CONTRACT of the engine-independent two-wheel physics core.
//
// This header is the shared contract between:
//   * native/core        (implementation, pure C++20, NO Godot headers)
//   * native/tests       (headless verification)
//   * native/gdextension (Godot 4 binding: EBikeBody3D wraps BikeSim)
//   * native/feedback    (haptics + audio DSP driven by BikeTelemetry)
//   * game/              (GDScript reads telemetry as a Dictionary, see bottom)
//
// Rules: fields/functions may be ADDED, never renamed or removed without
// updating every consumer.
//
// Conventions (identical to Godot so the binding is a straight copy):
//   right = +X, up = +Y, forward = -Z. SI units, radians, double precision.
//   Lean angle  > 0 = leaning right.   Steer angle > 0 = bars turned right.
//   Pitch angle > 0 = nose up (wheelie).
//   Wheel spin  > 0 = rolling forward. Wheel index 0 = front, 1 = rear.
#pragma once
#include <cstdint>

namespace ebike {

struct Vec3 { double x = 0, y = 0, z = 0; };
struct Quat { double x = 0, y = 0, z = 0, w = 1; };

// ---------------------------------------------------------------- surfaces --
enum class Surface : uint8_t {
    DryAsphalt = 0,
    WetAsphalt,
    PaintMetal,   // painted road markings, metal grates (very slippery wet)
    PumpTarmac,   // smooth concrete / pump-track tarmac
    Hardpack,     // hardpack dirt / clay
    Gravel,       // loose gravel
    Mud,          // mud / ruts
    Sand,
    Grass,
    Wood,         // wooden ramps
    Count
};
enum class TireType : uint8_t { Slick = 0, DualSport, Knobby, Count };
enum class DriveType : uint8_t { RearHub = 0, MidDrive };
enum class PowerMap : uint8_t { Eco = 0, Street, Race, Full, Count };

// Per-surface tyre/ground parameters (the "surface physics matrix").
// Looked up with surface_params(); grip is further scaled by
// tire_surface_grip(TireType, Surface).
struct SurfaceParams {
    const char* name;
    double mu_long;          // peak longitudinal friction coefficient
    double mu_lat;           // peak lateral friction coefficient
    double slide_ratio;      // sliding mu / peak mu (falloff past the peak)
    double stiffness;        // slip-stiffness scale (1 = asphalt; loose < 1)
    double rolling_resist;   // rolling resistance coefficient Crr
    double sinkage;          // max tyre sinkage in metres at reference load
    double sink_drag;        // extra drag coefficient per metre of sinkage
    double roughness_amp;    // metres, small-scale height noise amplitude
    double roughness_freq;   // 1/m spatial frequency of that noise
    double roost;            // 0..1 how much material the tyre throws
    double haptic_gain;      // 0..1 base texture rumble strength
};
const SurfaceParams& surface_params(Surface s);
double tire_surface_grip(TireType t, Surface s);   // multiplier on mu

// ------------------------------------------------------------ ground query --
struct GroundHit {
    double  distance = 0;            // along the ray
    Vec3    point;
    Vec3    normal{0, 1, 0};
    Surface surface = Surface::DryAsphalt;
};
// Implemented by the host: analytic terrain in tests, Jolt ray casts in Godot.
struct IGroundQuery {
    virtual ~IGroundQuery() = default;
    // dir is normalised. Returns false when nothing is hit within max_dist.
    virtual bool raycast(const Vec3& origin, const Vec3& dir, double max_dist,
                         GroundHit& out) const = 0;
};

// -------------------------------------------------------------------- spec --
struct SuspensionSpec {
    double travel = 0.20;            // m, full stroke
    double spring_rate = 9000;       // N/m at the wheel
    double progression = 0.0;        // 0 = linear; >0 rising rate (linkage)
    double preload = 0.010;          // m of spring preload
    double damp_compression = 700;   // N s/m
    double damp_rebound = 1100;      // N s/m
    double bump_stop_rate = 250000;  // N/m over the last bump_stop_len
    double bump_stop_len = 0.015;    // m
};
struct WheelSpec {
    double radius = 0.34;            // m, loaded tyre outer radius
    double unsprung_mass = 9.0;      // kg: wheel+tyre+brake (+hub motor!)
    double spin_inertia = 0.45;      // kg m^2 about the axle
    double tire_stiffness = 180000;  // N/m radial
    double tire_damping = 400;       // N s/m
    TireType tire = TireType::Knobby;
    double tire_width = 0.07;        // m (affects sinkage / flotation)
    double brake_torque_max = 350;   // N m at full lever
    // (additions, v2) brake thermal model. Heat = brake torque x wheel speed.
    double rotor_thermal_mass = 0;   // J/K rotor+pads; <= 0 derives it: 90 + 0.9 * brake_torque_max
    double rotor_cooling = 1.0;      // scale on convective cooling, (1.5 + 0.5 * speed[m/s]) W/K at 1.0
    double brake_fade_temp = 380;    // degC where pad fade starts; torque drops by up to 40 % over the next 220 K
};
struct GeometrySpec {
    double wheelbase = 1.26;         // m
    double head_angle_deg = 64.0;    // from horizontal (rake = 90 - this)
    double fork_offset = 0.040;      // m; trail derives from head angle + offset
    double com_height = 0.62;        // m above ground, bike+rider, static sag
    double com_rear_bias = 0.54;     // fraction of static weight on the rear
    double steer_inertia = 0.25;     // kg m^2 fork+wheel+bars about steer axis
    double steer_damping = 2.0;      // N m s/rad (steering damper + friction)
    double steer_limit_deg = 42.0;
    double fork_flex = 0.0;          // 0 = rigid MX fork .. 1 = noodle
    double tail_x = 0.0, tail_y = 0.75, tail_z = 0.80;  // scrape point (body, +z = behind)
    double drag_area = 0.55;         // CdA m^2
    // (addition, v3) 0..1 scrape bar fitted at the tail point (garage part
    // flag `scrape_bar`): the point is a steel skid instead of bodywork. It
    // carries load and slides (mu 0.30 instead of 0.55) also when the host
    // owns chassis collisions, and a tail touch-down has to be twice as hard
    // to count as a loop-out. Telemetry `tail_scrape_bar` reports it.
    double scrape_bar = 0.0;
};
struct PowertrainSpec {
    DriveType drive = DriveType::MidDrive;
    double pack_voltage_nominal = 60;   // V
    double pack_capacity_ah = 38;
    double pack_resistance = 0.045;     // ohm (voltage sag)
    double battery_amps_max = 110;      // controller battery-current limit
    double phase_amps_max = 380;        // controller phase-current limit
    double motor_kv = 60;               // rpm per volt (back-EMF)
    double motor_resistance = 0.012;    // ohm phase resistance (heat)
    double gear_ratio = 7.6;            // motor revs per wheel rev (1 for direct hub)
    double efficiency = 0.90;           // drivetrain mechanical
    double regen_amps_max = 30;         // battery charge-current limit
    double motor_thermal_mass = 4500;   // J/K
    double motor_cooling = 14;          // W/K to ambient
    double motor_temp_limit = 120;      // degC where derating reaches zero
    double motor_temp_derate_start = 95;
    double ctrl_thermal_mass = 900;     // J/K
    double ctrl_cooling = 6;            // W/K
    double ctrl_resistance = 0.004;     // ohm equivalent (heat)
    double ctrl_temp_limit = 90;
};
struct RiderSpec {
    double mass = 78;                // kg
    double shift_fore = 0.22;        // m max forward CoM shift
    double shift_aft = 0.30;         // m max rearward
    double shift_lat = 0.16;         // m each side
    double shift_vert = 0.14;        // m crouch range (preload)
    double agility = 9.0;            // rad/s natural freq of the body servo
};
// Rider-skill / arcade assists layered ON TOP of the physics. 0 = raw sim.
struct AssistSpec {
    double balance = 1.0;            // lean-angle steering controller gain
    double low_speed_stability = 1.0;// feet-down roll righting below ~2 m/s
    double max_lean_deg = 52.0;      // stick full deflection
    double wheelie_assist = 0.0;     // 0 = manual balance point only
    double air_control = 1.0;        // scales rider reaction torques in the air
    // (addition) stick lean is capped at atan(grip_lean_margin * mu), mu being
    // the lateral grip left under the tyres after drive/brake forces took
    // their share, so full stick never asks for more than the grip can give. <= 0 disables the cap (raw: the rider can low-side at will).
    double grip_lean_margin = 0.84;
    // (addition, arcade handling) 0..1 front-wheel-lift control: fades the
    // throttle as the front tyre unloads under power, so a pinned throttle
    // accelerates instead of flipping the bike. Leaning back (body_fore < 0)
    // releases it: that is how an assisted rider asks for a wheelie, which
    // wheelie_assist then holds at the balance point. 0 = off (raw sim).
    double wheelie_control = 0.0;
    // (addition, arcade handling) 0..1 flight levelling: with both wheels in
    // the air the bike is steered towards its flight path (slightly nose-up,
    // wings level) so it lands on its wheels. Body-stick input fades it out,
    // so flips and whips stay available. 0 = off (raw sim).
    double air_stability = 0.0;
    // (addition, v3, arcade handling) 0..1 direct air rotation: with both
    // wheels in the air the sticks command rotation RATES on top of the
    // physics (body stick back / forward = back / front flip, bars = flat
    // spin, body stick sideways = lay the bike over). NOT momentum
    // conserving. 0 = off (raw sim: only what the lip gave, the wheels'
    // angular momentum and the rider's body english rotate the bike).
    double air_spin = 0.0;
    // (addition, v4, arcade handling) 0..1 stronger bunny hop: the rider's pop
    // (see BikeInput::crouch) drives harder, more so on a heavy bike, and a
    // long-held preload does not tire the legs. 0 = the rider's own strength.
    double hop_assist = 0.0;
    // (addition, v4, arcade handling) 0..1 wheelie lift / hold: while the
    // rider leans back with the throttle open and the rear wheel on the
    // ground, a pitch servo (NOT physics) brings the front up to the hold
    // angle the wheelie limiter works around and keeps it there. Closing the
    // throttle or sitting back up lets the front come down. 0 = off.
    double manual_assist = 0.0;
};
struct BikeSpec {
    const char*    name = "unnamed";
    double         bike_mass = 58;   // kg total bike INCLUDING both unsprung masses
    GeometrySpec   geo;
    SuspensionSpec susp[2];
    WheelSpec      wheel[2];
    PowertrainSpec power;
    RiderSpec      rider;
    AssistSpec     assist;
};

enum class BikePreset : uint8_t {
    DiyHub1000W = 0,   // Tier 1: heavy MTB frame, rear hub motor, weak brakes
    LightEmoto6kW,     // Tier 2: light mid-drive e-moto
    Emoto20kW,         // Tier 3: 72V high-power e-moto
    Apex60kW,          // Tier 4: 80 hp full-size MX e-moto class
    Count
};
BikeSpec make_preset(BikePreset p);

// ------------------------------------------------------------------- input --
struct BikeInput {
    double   steer = 0;          // -1..1  left stick X  (+ = right)
    double   throttle = 0;       //  0..1  R2 / RT
    double   front_brake = 0;    //  0..1  L2 / LT
    double   rear_brake = 0;     //  0..1  L1 / LB (analog if available)
    double   body_lat = 0;       // -1..1  right stick X (+ = right)
    double   body_fore = 0;      // -1..1  right stick Y (+ = forward, - = back)
    double   crouch = 0;         //  0..1  preload (compress legs); letting go pops (bunny hop, v4 notes below)
    PowerMap power_map = PowerMap::Street;
    int      regen_level = 1;    //  0..3
    // (additions, v2: tricks) how much of the rider is NOT holding the bike.
    double   feet_off = 0;       //  0..1  0 = both feet planted on the pegs, 1 = both fully off
    double   hands_off = 0;      //  0..1  same for the bars (1 = bars free: trail + gyro only)
    double   leg_out = 0;        // -1..1  inside leg extended for cornering (+ = right leg)
    // (addition, v3: stances) extra body-frame CoM shift of the rider in metres
    // (x = right, y = up, z = BACK), added to the body servo's target. The
    // rider rig sends the shift that goes with the pose it shows (side saddle,
    // seat stander ...). Clamped to +-0.15 m per axis.
    Vec3     stance_offset;
};

// ------------------------------------------------------------------- state --
struct ChassisState {
    Vec3 pos;                    // body origin = nominal bike+rider CoM
    Quat rot;
    Vec3 lin_vel;
    Vec3 ang_vel;                // world frame
};

struct WheelTelemetry {
    bool    grounded = false;
    Surface surface = Surface::DryAsphalt;
    double  load = 0;            // N normal force
    double  slip_ratio = 0;      // (wR - v)/|v|, + = wheelspin, - = braking
    double  slip_angle = 0;      // rad
    double  spin = 0;            // rad/s
    double  long_force = 0;      // N, + = drives bike forward
    double  lat_force = 0;       // N, + = to the right
    double  grip_usage = 0;      // 0..1+ fraction of available friction used
    double  susp_travel = 0;     // m compressed
    double  susp_travel_norm = 0;// 0..1
    double  susp_velocity = 0;   // m/s, + = compressing
    bool    bottomed = false;    // on the bump stop this tick
    double  bottom_out_force = 0;// N from the bump stop
    double  sinkage = 0;         // m
    bool    locked = false;      // brake lock-up
    double  rotor_temp = 20;     // degC
    double  wheel_speed = 0;     // m/s, spin x radius (+ = rolling forward)       (v2)
    double  brake_fade = 0;      // 0..0.4 fraction of brake torque lost to heat   (v2)
    Vec3    contact_point;       // world
    Vec3    contact_normal{0, 1, 0};
    Vec3    center;              // world wheel centre (for visuals)
};

enum class CrashReason : uint8_t {
    None = 0, LowSide, HighSide, LoopOut, Endo, Impact,
    TrickBail = 6,   // (v2) touched down mid-trick: feet and/or hands off the bike on a hard landing
    Forced = 7,      // (v3) BikeSim::force_crash() without a better reason (hit by a car, scripted)
};

struct BikeTelemetry {
    WheelTelemetry wheel[2];
    double speed = 0;            // m/s magnitude
    double forward_speed = 0;    // m/s along bike forward
    double lean_angle = 0;       // rad
    double pitch_angle = 0;      // rad
    double steer_angle = 0;      // rad
    double yaw_rate = 0;         // rad/s
    double drift_angle = 0;      // rad, body slip angle
    double accel_long = 0;       // m/s^2 (body frame)
    double accel_lat = 0;
    // Flight state is debounced (v2): `airborne` turns true once BOTH wheels
    // have been unloaded for 40 ms (a wheel skipping over a 2 cm lip is not a
    // flight) and false at the first wheel contact. air_time still counts from
    // the actual lift-off, so it reads >= 0.04 on the first airborne tick.
    bool   airborne = false;     // both wheels off the ground (debounced)
    double air_time = 0;         // s, current flight since lift-off (0 unless airborne)
    double landing_impact = 0;   // m/s closing speed of the last touchdown, max over both wheels (decays, tau 0.6 s)
    double ground_time = 0;      // s since the last touchdown / reset (0 while airborne)            (v2)
    // Monotonic event counters (v2): never reset, not even by reset() or
    // clear_crash(), so a 60 FPS consumer comparing against its last seen
    // value cannot miss a one-tick event.
    int    landing_count = 0;    // +1 per real landing (flight >= 0.1 s; rebound hops are not counted)
    int    bottom_out_count = 0; // +1 each time either wheel reaches its bump stop
    int    crash_count = 0;      // +1 each time `crashed` turns true
    // powertrain
    double motor_rpm = 0;
    double motor_torque = 0;     // N m at the motor shaft (- = regen)
    double wheel_torque = 0;     // N m at the rear wheel
    double power_kw = 0;         // electrical, - = regen
    double battery_voltage = 0;  // sagged
    double battery_current = 0;  // A, - = charging
    double phase_current = 0;    // A
    double soc = 1;              // 0..1
    double motor_temp = 25;      // degC
    double motor_temp_norm = 0;  // 0 at SimConfig::ambient_temp .. 1 at motor_temp_limit (clamped)
    double ctrl_temp = 25;
    double ctrl_temp_norm = 0;   // 0 at ambient .. 1 at ctrl_temp_limit (clamped)                   (v2)
    double thermal_derate = 1;   // 1 = full power, 0 = cut
    PowerMap power_map = PowerMap::Street;
    int    regen_level = 1;
    // rider / stunts
    Vec3   rider_offset;         // body-frame CoM shift currently applied
    bool   tail_contact = false; // scrape point touching the ground
    double tail_scrape_speed = 0;// m/s sliding speed while scraping
    Surface tail_surface = Surface::DryAsphalt;
    bool   crashed = false;
    CrashReason crash_reason = CrashReason::None;
    // (additions, v3)
    bool   tail_scrape_bar = false;  // tail_contact on a fitted scrape bar (GeometrySpec::scrape_bar)
    // Rider body english in the air: the rider's rotation relative to the bike
    // (rad; x = pitch, + = bike pulled nose-up under the rider; y = yaw, + =
    // bike twisted right; z = roll, + = bike laid over to the right while the
    // rider stays upright). Zero on the ground. Drives the rider visuals.
    Vec3   rider_english;
    double tuck = 0;             // 0..1 rider tucked in (crouch held in the air): lower pitch / yaw inertia
    // Power-map front-lift control (see PowerMap notes below): fraction of the
    // requested torque the controller is cutting right now, 0..1.
    double lift_control = 0;
    // Kerb strikes: a wheel's sidewall meeting a near-vertical step it is not
    // rolling up (shallow approach). Monotonic counter + closing speed (m/s,
    // across the kerb face) and side (-1 = kerb on the left, +1 = right) of the
    // last one.
    int    kerb_strike_count = 0;
    double kerb_strike_speed = 0;
    int    kerb_strike_side = 0;
    bool   kerb_contact = false; // a sidewall is against a kerb face this tick
    // (additions, v4) bunny hop: +1 each time the rider pops (crouch released
    // with a wheel on the ground), and how hard that pop was (0..1: depth of
    // the preload reached x timing).
    int    hop_count = 0;
    double hop_strength = 0;
    // Nose-up torque (N m) the rider's pull on the bars is adding right now
    // (weight thrown back with the rear wheel on the ground; see v4 notes).
    double manual_pull = 0;
    // (additions, v5: control feel) what the lean controller is steering for:
    // the lean it wants right now (rad, follows the stick), the lean a full
    // stick would ask for at this speed and grip (rad), and the share of that
    // the rider is using while the front tyre is at its limit (0..1).
    double lean_target = 0;
    double lean_limit = 0;
    double lean_ease = 1;
};

// --------------------------------------------------------------------- sim --
struct SimConfig {
    double gravity = 9.81;
    double air_density = 1.20;
    double ambient_temp = 25;
    // true  : core also resolves frame/tail/bar contact with the ground
    //         (headless tests, no host physics engine).
    // false : host (Jolt) owns chassis collision; core only does wheels,
    //         and merely *detects* tail contact for telemetry.
    bool   body_contacts = true;
    bool   crash_detection = true;
};

class BikeSim {
public:
    explicit BikeSim(const BikeSpec& spec, const SimConfig& cfg = {});
    ~BikeSim();
    BikeSim(const BikeSim&) = delete;
    BikeSim& operator=(const BikeSim&) = delete;

    // Place the bike; zeroes wheel spin, settles suspension at static sag.
    void reset(const ChassisState& chassis);

    // Advance by dt using `substeps` equal fixed sub-steps (dt/substeps should
    // be 1/240 s or smaller). The core integrates the chassis internally over
    // the sub-steps (semi-implicit Euler) and writes the result to `chassis`.
    //   Standalone host : use chassis.pos/rot/vel as the new truth.
    //   Godot/Jolt host : called from _integrate_forces with custom_integrator;
    //                     copy only lin_vel/ang_vel back to the body and let
    //                     Jolt integrate the pose + resolve chassis collisions.
    // Fully deterministic: same inputs -> bit-identical outputs.
    void advance(double dt, int substeps, const BikeInput& input,
                 const IGroundQuery& ground, ChassisState& chassis);

    const BikeTelemetry& telemetry() const;
    const BikeSpec&      spec() const;
    void                 set_spec(const BikeSpec& spec);  // live upgrades (garage)
    double               steer_angle() const;
    double               wheel_rotation(int i) const;     // accumulated rad, for visuals
    void                 clear_crash();

    // --- additions (core v1) -------------------------------------------------
    // Mass / principal inertia (body axes x=pitch, y=yaw, z=roll) the core
    // integrates the chassis with. Hosts that let their own engine integrate
    // the pose (Jolt) should give the body the same values.
    double               total_mass() const;
    Vec3                 inertia_diagonal() const;

    // --- additions (core v2) -------------------------------------------------
    // Battery state of charge 0..1 (garage / charging / tests). Regen tapers
    // to zero between 95 % and 98 % SoC: a full pack cannot absorb charge.
    void                 set_state_of_charge(double soc);

    // --- additions (core v3) -------------------------------------------------
    // Crash the bike from outside (hard NPC impact, scripted bail): sets
    // `crashed` with `reason` (None is stored as Forced), counts it in
    // crash_count, cuts the drive and the assists exactly like a detected
    // crash. No-op while already crashed. Works with crash_detection off.
    void                 force_crash(CrashReason reason = CrashReason::Forced);

private:
    struct Impl;
    Impl* impl_;
};

// GDScript telemetry contract: EBikeBody3D.get_telemetry() returns a Dictionary
// whose keys are the BikeTelemetry field names above (snake_case). Per-wheel
// fields are prefixed "front_" / "rear_" (e.g. "rear_slip_ratio",
// "front_susp_velocity", "rear_surface" as int). Enums are ints. Vec3 -> Vector3.
// v2 keys: front_/rear_wheel_speed, front_/rear_brake_fade, ground_time,
// landing_count, bottom_out_count, crash_count (ints), ctrl_temp_norm.
// v3 keys: tail_scrape_bar, rider_english (Vector3), tuck, lift_control,
// kerb_strike_count (int), kerb_strike_speed, kerb_strike_side (int), kerb_contact.
//
// Power maps and front-lift control (v3). Each map is a phase-current (torque)
// fraction, a battery-power fraction, a throttle curve and a wheelie / launch
// control window: the controller fades the torque as the bike's pitch above
// the ground under the rear wheel (plus 0.2 s of pitch rate) goes through the
// window. Leaning back (body_fore < 0) is the rider asking for the wheelie
// and moves the window up.
//   Eco    60 % torque, 35 % power, lift window  4..12 deg (lean back: 16..38 deg)
//   Street 75 % torque, 60 % power, lift window  6..20 deg (lean back: 24..52 deg)
//   Race   90 % torque, 85 % power, lift window 26..54 deg (lean back: off)
//   Full  100 %,        100 %,      no lift control: a pinned throttle loops the bike
//
// Rider moves (v4). v4 keys: hop_count (int), hop_strength, manual_pull.
//  * Bunny hop. `crouch` held = preload: the rider sinks (the suspension
//    loads). Letting go (the input falling below three quarters of what it was held at)
//    with a wheel on the ground is the pop: the legs drive the rider up
//    against the pegs (the bike is pressed into its suspension and tyres, the
//    ground pushes back), then the rider pulls the bike up after them and
//    tucks it under the body until it lands. Everything goes through the
//    rider's vertical DOF, so momentum is what the ground gave: a light bike
//    goes higher than a heavy one, a soft long-travel bike loses part of the
//    push in its suspension. Strength = depth of the crouch reached (about
//    0.35 s to get all the way down) x timing (held longer than about 0.8 s
//    the stretch is gone: down to 80 % by 1.6 s). Feet off the pegs: no hop.
//  * Manual / wheelie pull. Throwing the weight back (body_fore going
//    negative) with the rear wheel on the ground pulls on the bars: a nose-up
//    angular impulse proportional to how far the rider moved, fading out
//    towards the balance point for the present weight shift (it cannot loop
//    the bike). With a throttle (or pedal) kick it lifts the front of the
//    light bikes; alone it is a manual on the lightest.

}  // namespace ebike
