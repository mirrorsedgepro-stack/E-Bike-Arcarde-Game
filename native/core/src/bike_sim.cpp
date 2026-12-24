// BikeSim — engine-independent two-wheel vehicle dynamics.
//
// Model summary (conventions: see ebike/api.hpp):
//   * chassis: one rigid body carrying the TOTAL mass (bike + rider). Unsprung
//     masses are lumped into it for everything except motion along the
//     suspension axis, where each wheel is a real dynamic DOF (travel,
//     travel velocity) with its own unsprung mass between the tyre spring and
//     the suspension spring/damper. Gravity on the unsprung mass is therefore
//     carried through the suspension spring (static loads are exact).
//   * steering: 1 DOF about the raked steer axis (steer_inertia), driven by
//     the front contact force through trail, gyroscopic precession of the
//     front wheel, the damper and the rider's arms (PD torque).
//   * tyres: brush/relaxation-length transient slip in both directions
//     (behaves like a spring at standstill -> no creep), normalised
//     magic-formula combined slip, camber thrust, friction ellipse.
//   * wheel spin, tyre deflection and unsprung travel are integrated
//     linearly-implicitly; everything else is semi-implicit Euler.
//
//
// Assist layer (NOT physics; all scaled by AssistSpec, off when crashed):
//   * lean controller: stick -> target lean (capped by speed and by the grip
//     left under the tyres) -> PD bar torque on the steering DOF; countersteer
//     emerges from "steer into the fall".
//     Control feel (v5): the target follows the stick through a rate-limited
//     follower, the loop is a damped second-order one (kLeanStiff, kLeanZeta)
//     whose stiffness eases with speed, the integral only trims a settled
//     lean, the lean per stick follows the SURFACE grip (slowly) while the
//     fast drive/brake grip estimate only clamps, and after a wheelie or a
//     flight the target starts from the lean the bike has (bumpless).
//   * feet-down roll righting below ~1.5-5 m/s (low_speed_stability), sprung
//     about the lean the controller is steering for.
//   * in the air the bars' yaw english / Arcade flat spin fade in over the
//     first 0.12-0.40 s off the ground (a stick still held from the corner
//     does not spin a small hop), and the Arcade flat spin is progressive.
//   * regen ramps in over 0.15 s after the throttle closes; a power-map
//     change blends in over 0.12 s.
//   * wheelie hold: while the front wheel is unloaded and the rear is on the
//     ground, a roll spring/damper keeps the bike upright (stick gives ~6 deg
//     of lean authority) and the yaw rate is slaved to the coordinated rate
//     for that lean. Without it a braked wheelie is yaw-unstable (CoM behind
//     the contact patch). Scaled by `balance`.
//   * rider legs: the rider's vertical offset is a compliant DOF (absorbs
//     landings); `crouch` moves its rest position (preload / bunny hop).
//   * steer into the slide: the lean controller adds the rear slip angle to
//     its steer target once the rear tyre is locked, spinning or unloaded.
//
// Tricks (v2): BikeInput::feet_off / hands_off scale how much of the rider is
// holding the bike (body servo, leg damping, bar torque), a touchdown with
// limbs off kicks the chassis and can end in CrashReason::TrickBail;
// leg_out is a small CoM shift plus a one-sided outrigger while sliding.
// See docs/PHASE2_PHYSICS_NOTES.md for the constants.
//
// No global mutable state, no randomness, no clocks: bit-deterministic.
#include <algorithm>
#include <cmath>

#include "ebike/api.hpp"
#include "math.hpp"
#include "powertrain.hpp"

namespace ebike {

namespace {

constexpr double kPi = 3.14159265358979323846;
constexpr double kDeg = kPi / 180.0;

// ---- tunables ---------------------------------------------------------------
constexpr double kRayAngle = 35.0 * kDeg;      // fore/aft wheel rays
constexpr double kTopOutRate = 200000.0;       // N/m suspension top-out stop
constexpr double kBumpStopLoss = 0.35;          // damping ratio of the bump-stop elastomer
constexpr double kSlipPeakLong = 0.11;         // slip ratio of peak mu on asphalt
constexpr double kSlipPeakLat = 0.14;          // tan(slip angle) of peak mu on asphalt
constexpr double kCurveSlope = 2.9;            // normalised initial slope of the mu curve
constexpr double kRelaxLong = 0.09;            // m
constexpr double kRelaxLatFront = 0.14;        // m (scaled up by fork_flex)
constexpr double kRelaxLatRear = 0.16;         // m
constexpr double kCamberGain = 0.95;           // camber thrust / (Fz * tan(camber))
constexpr double kLoadSens = 0.08;             // mu drop per 100 % load above static
constexpr double kLowSpeedDamp = 5.0;          // N s/m per N of load, fades with speed
constexpr double kSlipStateMax = 12.0;         // clamp of normalised transient slip
constexpr double kSlipElastic = 0.35;          // x the slip at peak mu: the most a tyre at rest holds as carcass deflection (about 3 mm)
constexpr double kSlipRestRate = 40.0;         // 1/s the slip past that relaxes once the contact patch has (nearly) stopped sliding ...
constexpr double kSlipRestSpeed = 0.5;         // ... m/s of rolling + sliding speed where that has faded to half
constexpr double kSinkRefLoad = 1500.0;        // N
constexpr double kSinkRefWidth = 0.06;         // m
constexpr double kBodyK = 60000.0, kBodyC = 1800.0, kBodyMu = 0.55;
constexpr double kTailRadius = 0.04;
constexpr double kWheelieYawDamp = 30.0;        // 1/s, yaw-rate hold of the wheelie assist
constexpr double kRiderLegFreq = 1.6;          // leg stiffness: natural freq = this * rider.agility
constexpr double kRiderLegCoupling = 1.0;      // 1 = rider fully suspended on the legs, 0 = rigid
// rider steers into a rear slide (see the balance controller)
constexpr double kSlideDeadband = 0.7;         // x the rear tyre's peak slip angle: ordinary cornering slip
constexpr double kSlideSteerGain = 1.0;        // rad of ground steer per rad of excess rear slip angle
constexpr double kSlideYawGain = 1.0;          // share of the yaw-rate servo kept while the rear is loose
constexpr double kSlideForceGain = 1.0;        // x front peak slip angle at full side-force demand (rear loose)
// flight / landing bookkeeping
constexpr double kAirDebounce = 0.040;         // s both wheels unloaded before `airborne`
constexpr double kMinFlight = 0.10;            // s shortest flight that counts as a landing
constexpr double kBounceWindow = 0.45;         // s after a landing in which a short hop is a rebound...
constexpr double kBounceFlight = 0.30;         // ...if that hop is shorter than this
constexpr double kLandWindow = 0.30;           // s after touchdown in which the other wheel still belongs to it
constexpr double kThrottleSlewPitch = 0.14;    // rad of pitch past which, front wheel up, the throttle is direct
constexpr double kThrottleJerk = 100.0;        // m/s3: how fast the controller lets the thrust come and go
constexpr double kRegenFadeOut = 0.05;         // s for the regen to go when the throttle opens
constexpr double kRegenFadeIn = 0.15;          // s regen ramps in after the rear wheel touches down or the throttle closes
constexpr double kRegenSlip = 0.07;            // rear slip ratio regen is held to (peak mu is at 0.11)
constexpr double kRegenSlipBand = 0.03;        // slip below that where the ramp-in slows to a stop
constexpr double kRegenSlipGain = 40.0;        // 1/s per unit of slip past it
constexpr double kMapBlend = 0.12;             // s a power-map change takes to come in (torque / power share, throttle curve)
constexpr double kBottomRearm = 0.05;          // s off the bump stop before it can count again
// trick landings (feet / hands off the bike at touchdown)
constexpr double kTrickMinFlight = 0.25;       // s of air before a touchdown is a "trick landing"
constexpr double kTrickKickStart = 0.30;       // limb-off level where the landing kick starts...
constexpr double kTrickKickFull = 0.90;        // ...and where it is at full strength
constexpr double kTrickRollKick = 0.45;        // rad/s of roll rate per m/s of impact (feet fully off)
constexpr double kTrickPitchKick = 0.07;       // rad/s nose-down per m/s of impact
constexpr double kTrickHandsKick = 0.6;        // hands-off counts this much towards the kick
constexpr double kBailLevel = 0.5;             // feet_off / hands_off above this can bail
constexpr double kBailFeetHi = 7.0, kBailFeetLo = 4.5;     // m/s impact that bails at feet_off 0.5 / 1.0
constexpr double kBailHandsHi = 4.0, kBailHandsLo = 2.0;   // m/s impact that bails at hands_off 0.5 / 1.0
constexpr double kBailBothScale = 0.7;         // both off: 0.7 x the lower of the two
constexpr double kFeetOffBalance = 0.30;       // balance-assist authority lost with feet fully off
constexpr double kFeetOffLegDamp = 0.70;       // leg damping lost with feet fully off
constexpr double kFeetOffCrouch = 0.85, kFeetOffFore = 0.60, kFeetOffLat = 0.40;   // body-servo authority lost
constexpr double kHandsOffFore = 0.50;         // fore/aft authority lost with hands fully off
// leg-out cornering
constexpr double kLegShiftLat = 0.030, kLegShiftFore = 0.045;   // m CoM shift at full leg_out
constexpr double kLegLeanTrim = 1.0;           // bike lean taken off per rad of that shift's lean equivalent
constexpr double kLegLeanMin = 10.0 * kDeg, kLegLeanFull = 18.0 * kDeg;   // foot reaches the ground
constexpr double kLegLeanMax = 62.0 * kDeg;    // beyond this the bike is on its side anyway
constexpr double kLegSpeedLo = 2.0, kLegSpeedHi = 28.0;         // m/s band where a foot can skim
constexpr double kLegTorqueMax = 0.16;         // cap of the righting torque, x M g h
constexpr double kLegK = 2.5, kLegD = 0.9;     // spring (x M g h per rad) and damping ratio of the outrigger
constexpr double kLegYawDamp = 2.0;            // 1/s yaw-rate damping of the skimming foot
// power-map front-lift control (windows are in powertrain.cpp)
constexpr double kLiftRateLead = 0.20;         // s of pitch rate added to the pitch the controller acts on
// rider body english in the air (rotation of the rider relative to the bike)
constexpr double kAirShiftFore = 0.30;         // share of the fore / aft CoM shift kept while airborne
constexpr double kEngPitchMax = 35.0 * kDeg;   // rad of relative rotation at full stick, per axis
constexpr double kEngYawMax = 45.0 * kDeg;
constexpr double kEngRollMax = 90.0 * kDeg;    // the bike laid flat under an upright rider
constexpr double kEngRadPitch = 0.42, kEngRadYaw = 0.24, kEngRadRoll = 0.42;   // m radius of gyration of the rider about the axis
constexpr double kEngInertiaCap = 0.80;        // rider inertia <= this share of the total, per axis
constexpr double kEngFreq = 0.85;              // servo natural frequency = this * rider.agility
constexpr double kEngFeetOff = 0.60, kEngHandsOff = 0.50;   // authority lost with limbs off the bike
constexpr double kTuckPitch = 0.20, kTuckYaw = 0.14;        // share of the pitch / yaw inertia a full tuck removes
constexpr double kTuckRate = 5.0;              // 1/s tuck follows the crouch input
// arcade direct air rotation (AssistSpec::air_spin)
constexpr double kSpinPitchRate = 6.2;         // rad/s flip rate at full body stick
constexpr double kSpinYawRate = 5.6;           // rad/s flat-spin rate at full bars
constexpr double kSpinRollAngle = 80.0 * kDeg; // lay-over at full side stick
constexpr double kSpinRollK = 48.0, kSpinRollC = 11.0, kSpinRollAcc = 70.0;   // lay-over servo: 1/s^2, 1/s, rad/s^2 limit
constexpr double kSpinGain = 9.0;              // 1/s rate servo
constexpr double kSpinDeadzone = 0.25;         // stick below this commands nothing
// The bars in the air (yaw body english, arcade flat spin) come in with the
// time off the ground: a stick still held over from the corner the bike left
// (a crest, a drop off a kerb, a hop) does not twist it before it is back down.
constexpr double kAirBarsLo = 0.12, kAirBarsHi = 0.40;   // s off the ground
constexpr double kAirLevelIn = 0.10;           // s over which the flight levelling comes in
// bunny hop (rider's vertical DOF; see the rider body section)
constexpr double kHopMinCrouch = 0.35;         // crouch input that arms a pop
constexpr double kHopRelease = 0.75;           // x the held input: falling below this is letting go
constexpr double kHopMinDepth = 0.12;          // share of the crouch range the body must have reached
constexpr double kHopAccel = 34.0;             // m/s^2 the legs drive the rider up with at full strength
constexpr double kHopSwitchY = 0.04;           // m above neutral where the push ends on a rigid bike ...
constexpr double kHopReach = 0.14;             // ... plus up to this much as the bike sinks away into its suspension
constexpr double kHopPull = 40.0;              // m/s^2 the rider then pulls the bike up with
constexpr double kHopTuck = 0.55;              // share of the crouch range the bike is tucked up in flight
constexpr double kHopLever = 0.0;              // share of the rider's fore / aft shift the pop acts at
constexpr double kHopTrimP = 0.5, kHopTrimD = 0.25, kHopTrimMax = 0.18;   // m per rad, m per rad/s, m: hands / feet pressure trim
constexpr double kHopEnglish = 0.35;           // share of the pitch body english left in a hop off the flat
constexpr double kHopBigVy = 4.3, kHopBigTime = 0.9;   // m/s up at lift-off, s in the air: more than that is a real jump
constexpr double kHopLevelP = 1.2, kHopLevelD = 0.20;   // rad per rad, rad per rad/s of that levelling
constexpr double kHopPumpLo = 0.04, kHopPumpHi = 0.10;   // rad the ground falls away between the wheels (a crest) over which the pop turns into a pump
constexpr double kHopTop = 0.30;               // m the rider's upper end stop is moved to during a hop
constexpr double kHopFadeLo = 0.8, kHopFadeHi = 1.6, kHopFade = 0.20;   // s held: strength lost to a long static crouch
constexpr double kHopArcade = 0.45;            // extra leg drive at hop_assist 1 ...
constexpr double kHopArcadeMass = 110.0;       // ... and x (total mass / this) above it (heavy bikes hop too)
// front tyre at its side-force limit: the rider eases the lean (see the balance controller)
// (an integral controller on the front tyre's side-force usage: slow enough
// to sit well inside the lean loop's own response - a faster one winds up
// against the lean lag and hunts between full lean and half of it)
constexpr double kFrontEase = 0.92;            // share of mu x load in side force the rider holds the front tyre at
constexpr double kFrontEaseRate = 2.0;         // 1/s of lean limit given up per unit over it
constexpr double kFrontEaseBack = 0.8;         // 1/s per unit under it that it comes back
constexpr double kFrontEaseUse = 0.10;         // s low-pass of the usage (a flick's counter-steer spike is not a tyre at its limit)
constexpr double kFrontEaseMin = 0.45;
// lean controller (see the balance controller)
constexpr double kLeanStiff = 1.8;             // roll stiffness of the closed loop, x M g h (natural frequency = sqrt(this x g / h))
constexpr double kLeanStiffFast = 0.60;        // share of it left at speed (a bike is heavier to flick the faster it goes) ...
constexpr double kLeanStiffLoose = 0.5;       // share of it left while the rear tyre is loose
constexpr double kLeanFastLo = 10.0, kLeanFastHi = 34.0;   // ... m/s over which that comes in
constexpr double kLeanZeta = 0.70, kLeanZetaAssist = 0.80;   // damping ratio at balance 1.0 / 1.6 and above
constexpr double kLeanTrim = 1.0, kLeanTrimMax = 0.12;   // 1/s, rad s: slow trim of the steady lean (only once settled)
constexpr double kFeetLo = 1.5, kFeetHi = 5.0; // m/s over which the feet-down righting hands over to the lean loop
constexpr double kLeanZetaLoose = 0.2;         // and while the rear tyre is loose
constexpr double kLeanZetaFast = 0.25;         // more damping where the loop is softer (kLeanFastLo .. Hi)
constexpr double kThrowTime = 0.20;            // s the arcade rider takes to bring the roll rate to the target's
constexpr double kThrowMax = 0.20;             // x m g h of roll torque at most
constexpr double kLeanTrimBleed = 8.0;         // 1/rad the trim is forgotten as the target moves
constexpr double kLeanSlew = 2.2;              // rad/s the lean target moves at most
constexpr double kLeanSlewLoose = 0.35;        // share of that left while the rear tyre is loose
constexpr double kLeanFollow = 20.0;           // 1/s the target's rate closes on the stick ...
constexpr double kLeanFollowLag = 0.02;        // ... through this lag (s): the target starts and stops moving without a corner
constexpr double kLeanTrack = 0.06;            // s the target follows the bike's own lean while the front tyre is unloaded
constexpr double kGripScaleDown = 0.35, kGripScaleUp = 0.60;   // s the stick's lean range follows the surface grip
// the rider's arms hold the bars against the tyre's aligning torque and the
// wheel's gyroscopic torque (a low-passed feed-forward on the steer servo:
// without it the servo sags under load and the lean loop goes soft with speed)
constexpr double kArmHold = 0.05;              // s low-pass of that load
constexpr double kArmHoldMax = 160.0;          // N m the arms can hold
constexpr double kArmTrail = 0.15;             // s low-pass of the tyre's aligning load the arms lean against
constexpr double kArmTrailMax = 15.0;          // N m of it
// manual / wheelie pull (rider's fore-aft throw; see the rider body section)
constexpr double kPullGain = 4.4;              // N m s of nose-up impulse per kg m of rider thrown back
constexpr double kSitUpThrottle = 0.25;        // throttle (smoothed) at which that is fully in (none with the throttle shut)
constexpr double kSitUpRise = 0.08, kSitUpFall = 0.25;   // s: how fast that throttle memory follows the grip up / down
constexpr double kSitUp = 1.0;                 // share of the aft shift the rider gives back between the two balance points
constexpr double kPullAskLo = 0.05, kPullAskHi = 0.30;   // weight-back input over which the pull comes in
constexpr double kPullFadeLo = 0.30, kPullFadeHi = 0.80;   // x the balance pitch (plus rate lead) over which the pull fades out
constexpr double kPullRateLead = 0.35;         // s of pitch rate in that
constexpr double kReflexUp = 2.5, kReflexDown = 1.0;   // 1/s pitch-rate damping of the rider in a wheelie (nose rising / dropping)
constexpr double kReflexLo = 0.6, kReflexHi = 1.1;   // x the weight-back balance pitch: where that reflex comes in
// arcade wheelie lift / hold (AssistSpec::manual_assist)
constexpr double kHoldMinPitch = 33.0 * kDeg;  // the assisted wheelie is held at least this high (it has to pay)
constexpr double kHoldBelow = 2.5 * kDeg;      // the servo's target sits this far under the limiter's point
constexpr double kHoldK = 22.0, kHoldC = 7.5;  // 1/s^2, 1/s pitch servo
constexpr double kHoldAccUp = 9.0, kHoldAccDown = 14.0;   // rad/s^2 limits
// kerbs and other square steps (see the wheel loop)
constexpr double kKerbMaxStep = 0.60;          // x wheel radius: taller than this is a wall
constexpr double kKerbProbeH = 0.055;          // m above the tyre's lowest point the probes run at
constexpr double kKerbSideReach = 0.025;       // m beyond the half tyre width the sidewall probe reaches
constexpr double kKerbRollLo = 0.14, kKerbRollHi = 0.42;   // sin(approach angle): below = slides along, above = rolls up
constexpr double kKerbK = 140000.0, kKerbC = 2500.0;       // sidewall-on-kerb-face spring / damper
constexpr double kKerbCap = 0.6;               // cap of that force, x the wheel's static load
constexpr double kKerbArm = 0.45;              // push acts this far (x R) below the axle
constexpr double kKerbRollShare = 1.00;        // share of the push's roll / pitch moment that reaches the chassis
                                               // (the rider's body takes the rest: makes a strike catchable)
constexpr double kKerbMu = 0.30;               // rubber dragging along the kerb face
constexpr double kKerbSteerKick = 0.10;        // m lever of the push about the steer axis (front wheel)
constexpr double kKerbStrikeMin = 0.35;        // m/s closing speed that counts as a strike
// A step that appears under the tyre from one sub-step to the next (the wheel
// crossed a kerb line sideways): the tyre's round section climbs it over a few
// centimetres of travel, so the ground "rises" under it at a finite rate.
constexpr double kStepMin = 0.025;             // m jump of the ground under the wheel that counts as a step
constexpr double kStepRate = 4.0;              // m/s the hidden part of the step comes up
// scrape bar (GeometrySpec::scrape_bar)
constexpr double kScrapeBarMu = 0.30;
constexpr double kScrapeBarStrike = 2.0;       // x kTailStrikeSpeed
// lying on the ground without any wheel contact (host owns the chassis collision)
constexpr double kDownedTime = 0.25;           // s on its side / back near the ground before it is a crash
constexpr double kDownedVy = 1.5;              // m/s: slower than this vertically = resting, not flying past
// brakes
constexpr double kBrakeFadeMax = 0.40, kBrakeFadeSpan = 220.0;
// crash thresholds
constexpr double kCrashLean = 70.0 * kDeg;
constexpr double kCrashLoop = 95.0 * kDeg;
constexpr double kCrashEndo = -60.0 * kDeg;
constexpr double kTailStrikeSpeed = 1.5;       // m/s closing speed of a tail slam
constexpr double kImpactSpeed = 7.0;           // m/s body-contact closing speed

struct WheelState {
    double spin = 0, rot = 0;
    double x = 0, xv = 0;          // suspension travel (compressed +) and rate
    double xi = 0, eta = 0;        // tyre transient deflections (long, lat) in m
    double rotor_temp = 25;
    double load_f = 0;             // low-passed normal load
    double fric_axis = 0;          // friction force component along -d (lagged)
    double off_stop = 1.0;         // s since this wheel was last on its bump stop
    bool kerb = false;             // sidewall against a kerb face (last sub-step)
    bool g_has = false;            // ground seen under the wheel last sub-step
    double g_y = 0, g_rate = 0;    // its height and low-passed rise rate
    double step_off = 0;           // m of a fresh step still hidden from the contact
    double mu_lat = 1.0;           // lateral friction coefficient under this tyre (last contact)
    bool grounded = false;
};

struct BodyPoint { Vec3 p; double r; int kind; };  // kind: 0 generic, 1 tail, 2 top

struct Derived {
    double M = 1;
    Vec3 I{1, 1, 1}, Iinv{1, 1, 1};
    double sin_ha = 1, cos_ha = 0;
    Vec3 a_b;          // steer axis (unit, pointing up/back), body frame
    Vec3 ef_b;         // unit perpendicular to the steer axis, forward/up
    Vec3 piv_b;        // point on the steer axis level with the front axle at static sag
    Vec3 rc_b;         // rear wheel centre at static sag
    Vec3 d_b[2];       // suspension extension directions
    double xs[2]{};    // static sag travel
    double fz0[2]{};   // static wheel loads
    double trail = 0.1;
    double kt = 0.1;
    double balance_pitch = 1.0;
    Vec3 tail_b, rider_b;
    BodyPoint pts[6];
    int npts = 0;
};

struct Curve { double B, C; };
inline Curve make_curve(double slide_ratio) {
    double sr = clampd(slide_ratio, 0.3, 0.995);
    Curve c;
    c.C = clampd(2.0 - 2.0 * std::asin(sr) / kPi, 1.05, 1.8);
    c.B = kCurveSlope / c.C;
    return c;
}
// g(s)/s, where g is the normalised friction curve (peak 1).
inline double curve_over_s(const Curve& c, double s) {
    if (s < 1e-6) return c.B * c.C;
    return std::sin(c.C * std::atan(c.B * s)) / s;
}

double spring_force(const SuspensionSpec& s, double x, double& k, double& bump) {
    const double u = clampd(x / std::max(s.travel, 1e-3), 0.0, 1.3);
    const double xc = x + s.preload;
    const double rate = s.spring_rate * (1.0 + s.progression * u * u);
    double f = rate * xc;
    k = rate + s.spring_rate * xc * s.progression * 2.0 * u / std::max(s.travel, 1e-3);
    if (k < s.spring_rate) k = s.spring_rate;
    bump = 0;
    const double xb = x - (s.travel - s.bump_stop_len);
    if (xb > 0) {
        bump = s.bump_stop_rate * xb;
        k += s.bump_stop_rate;
        const double xo = x - s.travel;           // metal-to-metal past full stroke
        if (xo > 0) { bump += 4.0 * s.bump_stop_rate * xo; k += 4.0 * s.bump_stop_rate; }
        f += bump;
    }
    if (x < 0) { f += kTopOutRate * x; k += kTopOutRate; }
    return f;
}

double solve_sag(const SuspensionSpec& s, double force) {
    double lo = -0.02, hi = s.travel * 1.2;
    for (int i = 0; i < 60; ++i) {
        double mid = 0.5 * (lo + hi), k, b;
        if (spring_force(s, mid, k, b) < force) lo = mid; else hi = mid;
    }
    return 0.5 * (lo + hi);
}

double roughness(const SurfaceParams& sp, const Vec3& p) {
    if (sp.roughness_amp <= 0) return 0;
    const double f = 2.0 * kPi * sp.roughness_freq;
    return sp.roughness_amp * (0.6 * std::sin(f * p.x + 1.3) * std::sin(0.83 * f * p.z + 0.7) +
                               0.4 * std::sin(f * (0.71 * p.x + 0.9 * p.z) + 2.1));
}

}  // namespace

// ============================================================================
struct BikeSim::Impl {
    BikeSpec spec;
    SimConfig cfg;
    Derived d;

    WheelState w[2];
    double steer = 0, steer_rate = 0;
    Vec3 rider_off, rider_vel;       // body frame
    Vec3 eng, eng_vel;               // rider body english (relative rotation, body axes) and its rate
    double tuck = 0;                 // 0..1 smoothed
    double lift_cut = 0;             // telemetry: torque fraction cut by the map's lift control
    double downed_time = 0;          // s lying near the ground past the crash angles
    int kerb_strike_count = 0;       // monotonic
    // bunny hop
    double crouch_peak = 0;          // highest crouch input of the preload under way
    double crouch_hold = 0;          // s it has been held
    double crouch_depth = 0;         // deepest the body got during it, 0..1 of the crouch range
    int hop_phase = 0;               // 0 none, 1 push, 2 pull, 3 flight (tucked)
    double hop_time = 0;             // s since the pop
    double hop_gain = 0;             // 0..1 strength of the hop under way
    double hop_pull = 1.0;           // share of the pop left (over a crest it is a pump)
    double lean_ease = 1.0;          // share of the lean limit the rider uses (front tyre at its limit: less)
    double front_use = 0;            // low-passed side-force usage of the front tyre
    double lean_trate = 0;           // rad/s the lean target is moving at
    double mu_surf = 1.0;            // lateral grip of the surface under the tyres (slow: scales the stick's lean range)
    double arm_hold = 0;             // N m the arms hold against the steering load
    double arm_trail = 0;            // N m low-passed tyre aligning load
    double situp_thr = 0.0;          // throttle memory of the wheelie posture (see kSitUp)
    bool hop_flew = false;           // both wheels have left the ground in this hop
    bool hop_big = false;            // ... with more upward speed than a hop off the flat gives (a lip)
    int hop_count = 0;               // monotonic
    double pull_torque = 0;          // telemetry: the rider's manual pull, N m
    Vec3 acc_f;                      // low-passed chassis linear acceleration (world)
    PowertrainState pt;
    PowertrainOut pt_out;
    double landing_impact = 0;
    // flight state machine (see kAirDebounce ...)
    double unloaded_time = 0;        // s both wheels have been off the ground (raw)
    bool airborne = false;           // debounced
    double ground_time = 0, since_landing = 10.0, land_window = 0, land_flight = 0;
    int land_kicked = 0;             // bit per wheel: trick-landing kick already applied
    bool bail_pending = false;
    double thr_cut = 1.0;            // what the lift limiters left of the throttle last step (1 = all of it)
    double thr_f = 0;                // the rider's throttle as the controller follows it (falls over kThrottleFall)
    double regen_gate = 1.0;         // 0 while the rear wheel is unloaded or driven, ramps back after touchdown / throttle lift
    PowerMapParams map_f;            // the power map in effect (blended over kMapBlend after a switch)
    bool map_set = false;
    // monotonic event counters: survive reset_state()
    int landing_count = 0, bottom_out_count = 0, crash_count = 0;
    bool crashed = false;
    CrashReason reason = CrashReason::None;
    double lean_target = 0, lean_int = 0;
    double lean_limit = 0;           // telemetry: lean at full stick (speed / grip / mode cap)
    bool tail_prev = false;
    double since_wheelie = 10.0;     // s since the bike was last in a grounded wheelie
    double mu_est = 1.0;
    double rear_loose = 0;           // 0..1 rear tyre has no lateral grip to give (lagged)
    double rear_slip_peak = 0.14;    // rad, peak slip angle of the surface under the rear tyre
    double front_slip_peak = 0.14;
    BikeTelemetry tel;

    void derive();
    void reset_state();
    void substep(double dt, const BikeInput& in, const IGroundQuery& ground, ChassisState& cs);
};

void BikeSim::Impl::derive() {
    const BikeSpec& s = spec;
    const GeometrySpec& g = s.geo;
    d.M = std::max(s.bike_mass + s.rider.mass, 1.0);
    const double L = std::max(g.wheelbase, 0.3);
    const double h = std::max(g.com_height, 0.1);
    // principal inertias from geometry: bike as a frame of length ~L, rider as
    // a compact mass above the CoM.
    const double mb = std::max(s.bike_mass, 1.0), mr = s.rider.mass;
    const double pitch = mb * (0.34 * L) * (0.34 * L) + mr * 0.30 * 0.30;
    const double yaw = mb * (0.30 * L) * (0.30 * L) + mr * 0.17 * 0.17;
    const double roll = mb * (0.42 * h) * (0.42 * h) + mr * 0.30 * 0.30;
    d.I = {pitch, yaw, roll};
    d.Iinv = {1.0 / pitch, 1.0 / yaw, 1.0 / roll};

    const double ha = clampd(g.head_angle_deg, 45.0, 89.0) * kDeg;
    d.sin_ha = std::sin(ha);
    d.cos_ha = std::cos(ha);
    d.a_b = {0, d.sin_ha, d.cos_ha};
    d.ef_b = {0, d.cos_ha, -d.sin_ha};
    d.d_b[0] = -d.a_b;
    d.d_b[1] = {0, -1, 0};
    d.trail = (s.wheel[0].radius * d.cos_ha - g.fork_offset) / d.sin_ha;

    const double W = d.M * cfg.gravity;
    const double bias = clampd(g.com_rear_bias, 0.05, 0.95);
    d.fz0[0] = W * (1.0 - bias);
    d.fz0[1] = W * bias;
    // The front spring only carries the component of the load along the fork.
    d.xs[0] = solve_sag(s.susp[0], d.fz0[0] * d.sin_ha);
    d.xs[1] = solve_sag(s.susp[1], d.fz0[1]);
    const double defl_f = d.fz0[0] / std::max(s.wheel[0].tire_stiffness, 1.0);
    const double defl_r = d.fz0[1] / std::max(s.wheel[1].tire_stiffness, 1.0);
    const Vec3 fc{0, s.wheel[0].radius - defl_f - h, -L * bias};
    d.piv_b = fc - d.ef_b * g.fork_offset;
    d.rc_b = {0, s.wheel[1].radius - defl_r - h, L * (1.0 - bias)};
    d.kt = motor_kt(s.power);
    d.balance_pitch = std::atan2(L * (1.0 - bias), std::max(h - s.wheel[1].radius, 0.05));

    // tail_y is the height above the ground at static sag, tail_z the distance
    // behind the CoM.
    d.tail_b = {g.tail_x, g.tail_y - h, g.tail_z};
    d.rider_b = {0, 0.32, 0.05};
    int n = 0;
    d.pts[n++] = {d.tail_b, kTailRadius, 1};
    const double bar_z = -L * bias + 0.28, bar_y = std::min(1.05, h + 0.45) - h;
    d.pts[n++] = {{0.38, bar_y, bar_z}, 0.04, 0};
    d.pts[n++] = {{-0.38, bar_y, bar_z}, 0.04, 0};
    d.pts[n++] = {{0.24, 0.42 - h, 0.12}, 0.04, 0};      // footpegs (inside peg/pedal up)
    d.pts[n++] = {{-0.24, 0.42 - h, 0.12}, 0.04, 0};
    d.pts[n++] = {{0, 0.72, 0.10}, 0.12, 2};       // rider's head / top of the bike
    d.npts = n;
}

void BikeSim::Impl::reset_state() {
    for (int i = 0; i < 2; ++i) {
        w[i] = WheelState{};
        w[i].x = d.xs[i];
        w[i].rotor_temp = cfg.ambient_temp;
        w[i].load_f = d.fz0[i];
        w[i].grounded = true;          // reset() places the bike on its wheels
    }
    steer = steer_rate = 0;
    rider_off = rider_vel = acc_f = Vec3{};
    eng = eng_vel = Vec3{};
    tuck = 0; lift_cut = 0; downed_time = 0;
    crouch_peak = crouch_hold = crouch_depth = 0;
    hop_phase = 0; hop_time = 0; hop_gain = 0; hop_flew = false; hop_big = false; situp_thr = 0; lean_ease = 1.0; hop_pull = 1.0;
    front_use = 0; lean_trate = 0; mu_surf = 1.0; arm_hold = 0; arm_trail = 0;
    pull_torque = 0;
    pt = PowertrainState{};
    pt.motor_temp = pt.ctrl_temp = cfg.ambient_temp;
    pt.v_batt = pack_open_circuit_voltage(spec.power, pt.soc);
    pt_out = PowertrainOut{};
    landing_impact = 0;
    unloaded_time = 0;
    airborne = false;
    ground_time = 0; since_landing = 10.0; land_window = 0; land_flight = 0;
    land_kicked = 0;
    bail_pending = false;
    regen_gate = 1.0;
    thr_f = 0;
    thr_cut = 1.0;
    map_set = false;
    crashed = false;
    reason = CrashReason::None;
    lean_target = lean_int = 0;
    tail_prev = false;
    since_wheelie = 10.0;
    mu_est = 1.0;
    rear_loose = 0;
    rear_slip_peak = front_slip_peak = kSlipPeakLat;
    tel = BikeTelemetry{};
    tel.landing_count = landing_count;
    tel.bottom_out_count = bottom_out_count;
    tel.crash_count = crash_count;
    tel.kerb_strike_count = kerb_strike_count;
    tel.hop_count = hop_count;
    tel.battery_voltage = pt.v_batt;
    tel.motor_temp = tel.ctrl_temp = cfg.ambient_temp;
    for (int i = 0; i < 2; ++i) {
        tel.wheel[i].susp_travel = w[i].x;
        tel.wheel[i].rotor_temp = cfg.ambient_temp;
    }
}

// ----------------------------------------------------------------------------
void BikeSim::Impl::substep(double dt, const BikeInput& in_raw, const IGroundQuery& ground,
                            ChassisState& cs) {
    const BikeSpec& s = spec;
    const GeometrySpec& geo = s.geo;
    const double grav = cfg.gravity;
    const Vec3 Y{0, 1, 0};

    BikeInput in = in_raw;
    in.steer = clampd(in.steer, -1, 1);
    in.throttle = clampd(in.throttle, 0, 1);
    in.front_brake = clampd(in.front_brake, 0, 1);
    in.rear_brake = clampd(in.rear_brake, 0, 1);
    in.body_lat = clampd(in.body_lat, -1, 1);
    in.body_fore = clampd(in.body_fore, -1, 1);
    in.crouch = clampd(in.crouch, 0, 1);
    in.feet_off = clampd(in.feet_off, 0, 1);
    in.hands_off = clampd(in.hands_off, 0, 1);
    in.leg_out = clampd(in.leg_out, -1, 1);
    in.stance_offset = {clampd(in.stance_offset.x, -0.15, 0.15), clampd(in.stance_offset.y, -0.15, 0.15),
                        clampd(in.stance_offset.z, -0.15, 0.15)};
    if (!finite3(in.stance_offset)) in.stance_offset = Vec3{};
    if (crashed) in.throttle = 0;

    // ---- bunny hop: preload bookkeeping and the pop -------------------------
    // Holding the crouch is the preload; letting go of it with a wheel on the
    // ground starts the pop (carried out in the rider body section below).
    {
        const double depth_now = clampd(-rider_off.y / std::max(s.rider.shift_vert, 1e-3), 0.0, 1.0);
        if (in.crouch > 0.3) {
            crouch_hold += dt;
            crouch_peak = std::max(crouch_peak, in.crouch);
            crouch_depth = std::max(crouch_depth, depth_now);
        }
        if (crouch_peak >= kHopMinCrouch && in.crouch < kHopRelease * crouch_peak) {
            if (hop_phase == 0 && !crashed && (w[0].grounded || w[1].grounded) && crouch_depth >= kHopMinDepth &&
                in.feet_off < 0.5) {
                const double ha = clampd(s.assist.hop_assist, 0.0, 1.0);
                const double tired = kHopFade * smoothstep(kHopFadeLo, kHopFadeHi, crouch_hold) * (1.0 - ha);
                hop_gain = (0.3 + 0.7 * crouch_depth) * (1.0 - tired);
                hop_phase = 1;
                hop_time = 0;
                hop_flew = false;
                hop_big = false;
                hop_pull = 1.0;
                ++hop_count;
                tel.hop_strength = hop_gain;
            }
            crouch_peak = crouch_hold = crouch_depth = 0;
        } else if (in.crouch <= 0.3 && crouch_peak < kHopMinCrouch) {
            crouch_peak = crouch_hold = crouch_depth = 0;
        }
        if (hop_phase != 0) {
            hop_time += dt;
            if (crashed) hop_phase = 0;
        }
    }

    // ---- frames -------------------------------------------------------------
    const Quat q = cs.rot;
    const Vec3 right = qrot(q, {1, 0, 0});
    const Vec3 up = qrot(q, {0, 1, 0});
    const Vec3 fwd = qrot(q, {0, 0, -1});
    const Vec3 v = cs.lin_vel, om = cs.ang_vel;
    Vec3 head = cross(Y, right);                    // horizontal heading
    {
        double l = length(head);
        head = l > 1e-3 ? head * (1.0 / l) : normalized(Vec3{fwd.x, 0, fwd.z}, {0, 0, -1});
    }
    const Vec3 right_h = cross(head, Y);
    const double cos_lean = std::sqrt(right.x * right.x + right.z * right.z);
    const double lean = std::atan2(-right.y, cos_lean);
    const double pitch = std::atan2(fwd.y * cos_lean, up.y);
    const double lean_rate = dot(om, head);
    const double pitch_rate = dot(om, right);
    const double vfwd = dot(v, head);
    const double speed = length(v);

    Vec3 F = Y * (-d.M * grav);
    Vec3 T{};
    Vec3 hop_leg{};                      // the rider's leg force on the bike while popping (along `up`)

    // ---- powertrain ---------------------------------------------------------
    // The controller slews the drive torque: it comes and goes at
    // kThrottleJerk, not at a stroke. Measured in torque, not in grip
    // travel: at speed the power limit sets the torque over the top half of
    // the travel, so a key or a trigger let go took all of it away in the
    // last two or three ticks of its own ramp (200-400 m/s3 on the big bike
    // on every lift, whatever the ramp).
    // (not in a wheelie or in the air: there the throttle is the rider's
    // pitch control, and there is nothing to jolt)
    // Coming out of regen the two do not cross: the regen torque goes first
    // (kRegenFadeOut), then the drive comes in.
    bool regen_leaving = false;
    if (w[1].grounded && (w[0].grounded || pitch < kThrottleSlewPitch)) {
        regen_leaving = in.throttle > 0.02 && thr_f <= 0.02 && regen_gate > 0 && in.regen_level > 0 && pt_out.wheel_torque < 0;
    }
    if (regen_leaving) thr_f = 0;
    else if (w[1].grounded && (w[0].grounded || pitch < kThrottleSlewPitch)) {
        // (in units of torque: grip travel through the map's curve)
        const double curve = std::max(map_set ? map_f.curve : power_map_params(in.power_map).curve, 0.1);
        auto to_u = [&](double th) { return std::pow(std::max(th - 0.02, 0.0) / 0.98, curve); };
        // The travel above the limit is dead: skip it. (A lift limiter
        // scaling the throttle down by thr_cut moves the limit up the grip.)
        const double sat = to_u(clampd(pt_out.sat_throttle / std::max(thr_cut, 0.05), 0.1, 1.0));
        // (a rate of thrust, kThrottleJerk: the small bikes, with 1-3 m/s2
        // to give, stay direct; the big one takes about 70 ms over 9 m/s2)
        const double from = std::min(to_u(thr_f), sat), to = std::min(to_u(in.throttle), sat);
        double step = dt * kThrottleJerk * d.M * s.wheel[1].radius / std::max(pt_out.torque_full_scale, 1.0);
        // (the rider's weight thrown back asks for the front wheel: then the
        // snap is the point, and the throttle is direct)
        step /= std::max(1.0 - smoothstep(0.2, 0.6, -in.body_fore), 1e-3);
        thr_f = std::fabs(to - from) <= step ? in.throttle : 0.02 + 0.98 * std::pow(from + (to > from ? step : -step), 1.0 / curve);
    } else thr_f = in.throttle;
    double throttle = thr_f;
    double assist_rear_brake = 0;
    double hold_pitch = d.balance_pitch;      // where the assisted wheelie is held (limiter + hold servo)
    if (s.assist.wheelie_assist > 0 && w[1].grounded) {
        // optional wheelie limiter: fade torque towards the balance point...
        const double lead = pitch + 0.25 * pitch_rate;
        const double wa = clampd(s.assist.wheelie_assist, 0, 1);
        // With lift control on (arcade) the wheelie is asked for by leaning
        // back, which moves the real balance point down: hold it lower.
        double bp = d.balance_pitch
                - 0.34 * clampd(s.assist.wheelie_control, 0, 1) * clampd(-in.body_fore, 0.0, 1.0);
        // (v4) with the lift / hold servo the wheelie is held where it pays,
        // also on a short tall bike whose balance point is lower than that
        if (s.assist.manual_assist > 0) bp = std::max(bp, lerp(bp, kHoldMinPitch, clampd(s.assist.manual_assist, 0, 1)));
        hold_pitch = bp;
        throttle *= 1.0 - wa * smoothstep(bp - 0.40, bp + 0.05, lead);
        // ...and cover the rear brake past it (v2): closed-throttle regen used
        // to bring the front down, but a full pack gives no regen.
        assist_rear_brake = wa * smoothstep(bp - 0.03, bp + 0.20, lead);
    }
    if (s.assist.wheelie_control > 0 && w[1].grounded && !crashed) {
        // arcade lift control: torque fades as the front tyre unloads (low-passed
        // load, so slopes and crests do not trigger it), unless the rider leans
        // back to ask for the wheelie.
        const double wc = clampd(s.assist.wheelie_control, 0, 1);
        const double ask = clampd(-in.body_fore, 0.0, 1.0);
        const double front_load = clampd(w[0].load_f / std::max(d.fz0[0], 1.0), 0.0, 1.0);
        const double lift = 1.0 - smoothstep(0.10, 0.45, front_load);
        throttle *= 1.0 - wc * (1.0 - ask) * lift;
    }
    // Power-map front-lift control (part of the bike's controller, not a rider
    // assist): torque fades as the pitch above the ground under the rear wheel
    // (plus some pitch rate) goes through the map's window. Leaning back asks
    // for the wheelie and moves the window up. Full map: none.
    lift_cut = 0;
    {
        const PowerMapParams mp = power_map_params(in.power_map);
        if (mp.lift > 0 && w[1].grounded && !crashed && throttle > 0) {
            const Vec3& gn = tel.wheel[1].contact_normal;
            const double slope = std::atan2(-dot(gn, head), std::max(gn.y, 0.2));
            const double lead = pitch - slope + kLiftRateLead * pitch_rate;
            const double ask = clampd(-in.body_fore, 0.0, 1.0);
            const double lo = lerp(mp.lift_lo, mp.lift_lo_ask, ask), hi = lerp(mp.lift_hi, mp.lift_hi_ask, ask);
            lift_cut = mp.lift * smoothstep(lo, hi, lead);
            throttle *= 1.0 - lift_cut;
        }
    }
    thr_cut = thr_f > 1e-6 ? clampd(throttle / thr_f, 0.0, 1.0) : 1.0;
    // No regen into a wheel that is off the ground: with a closed throttle it
    // would act as a rear brake in the air and pitch the nose down.
    // Nor does it come in at a stroke when the throttle closes: the drive
    // torque is zero by then, and the regen torque ramps in from there (the
    // step from drive to full regen in one tick was a jolt on every lift).
    // It goes the same way when the throttle opens again (over
    // kRegenFadeOut, under the rising drive torque).
    if (!w[1].grounded) regen_gate = 0;
    else if (throttle > 0.02 || regen_leaving) regen_gate = std::max(0.0, regen_gate - dt / kRegenFadeOut);
    else {
        // ... and the controller backs it off when the rear tyre starts to
        // slip under it (regen 2 and 3 on the big bike skidded the rear wheel
        // at 80 % slip on every lift, upright and on dry asphalt): it holds
        // the tyre just short of its peak instead.
        // (not with the rear brake on: a skid the rider asks for is theirs)
        const double over = in.rear_brake > 0.1 ? -kRegenSlipBand : -tel.wheel[1].slip_ratio - kRegenSlip;
        if (over > 0) regen_gate = std::max(0.0, regen_gate - kRegenSlipGain * over * dt);
        else regen_gate = std::min(1.0, regen_gate + dt / kRegenFadeIn * std::min(1.0, -over / kRegenSlipBand));
    }
    {
        const PowerMapParams mp = power_map_params(in.power_map);
        if (!map_set) { map_f = mp; map_set = true; }
        const double k = std::min(1.0, dt / kMapBlend);
        map_f.power_frac += (mp.power_frac - map_f.power_frac) * k;
        map_f.phase_frac += (mp.phase_frac - map_f.phase_frac) * k;
        map_f.curve += (mp.curve - map_f.curve) * k;
    }
    pt_out = powertrain_eval_params(s.power, pt, throttle, map_f, in.regen_level,
                                    w[1].spin, s.wheel[1].radius, regen_gate);
    if (throttle > 0.02 && regen_gate > 0 && in.regen_level > 0) {
        // the tail of the regen under the opening throttle
        const PowertrainOut rg = powertrain_eval_params(s.power, pt, 0.0, map_f, in.regen_level,
                                                        w[1].spin, s.wheel[1].radius, regen_gate);
        pt_out.wheel_torque += rg.wheel_torque;
        pt_out.motor_torque += rg.motor_torque;
        pt_out.power_w += rg.power_w;
        pt_out.battery_current += rg.battery_current;
        pt_out.phase_current = std::fabs(pt_out.phase_current - rg.phase_current);
    }

    // ---- wheels -------------------------------------------------------------
    const Vec3 a_w = right * d.a_b.x + up * d.a_b.y - fwd * d.a_b.z;   // steer axis, world
    Vec3 front_force{}, front_rc{}, front_axis_pt{};
    double kerb_steer_q = 0;             // steer-axis torque of a kerb face pushing the front tyre
    bool kerb_any = false;
    Vec3 Lspin[2];
    bool any_contact = false;
    double impact_speed = 0;
    bool touched[2] = {false, false};
    double touch_closing[2] = {0, 0};
    // T = I * alpha for an angular acceleration about a world axis (the body's
    // roll/yaw inertias differ, a plain torque about `a` would leak between them)
    auto inertia_mul = [&](const Vec3& a) {
        const Vec3 ab{dot(a, right), dot(a, up), -dot(a, fwd)};
        const Vec3 ib = mul(d.I, ab);
        return right * ib.x + up * ib.y - fwd * ib.z;
    };
    const double steer_now = steer, steer_rate_now = steer_rate;
    double mu_min = 10.0, mu_raw = 10.0;

    for (int i = 0; i < 2; ++i) {
        const WheelSpec& ws = s.wheel[i];
        const SuspensionSpec& ss = s.susp[i];
        WheelState& wh = w[i];
        WheelTelemetry& wt = tel.wheel[i];
        const double R = ws.radius;

        // kinematics (body frame -> world, relative to the CoM)
        Vec3 c_b, s_b, axis_pt_b{};
        if (i == 0) {
            axis_pt_b = d.piv_b - d.d_b[0] * (wh.x - d.xs[0]);
            c_b = axis_pt_b + rot_axis(d.ef_b * geo.fork_offset, d.a_b, -steer_now);
            s_b = rot_axis({-1, 0, 0}, d.a_b, -steer_now);
        } else {
            c_b = d.rc_b - d.d_b[1] * (wh.x - d.xs[1]);
            s_b = {-1, 0, 0};
        }
        auto to_w = [&](const Vec3& b) { return right * b.x + up * b.y - fwd * b.z; };
        const Vec3 c_w = to_w(c_b);
        const Vec3 s_w = to_w(s_b);
        const Vec3 d_w = to_w(d.d_b[i]);
        const Vec3 axis_pt_w = to_w(axis_pt_b);
        const Vec3 centre = cs.pos + c_w;
        Lspin[i] = s_w * (ws.spin_inertia * wh.spin);

        // in-plane "down": world down projected into the wheel plane
        Vec3 down = Y * -1.0 - s_w * dot(Y * -1.0, s_w);
        if (length(down) < 0.2) {
            const Vec3 bd = up * -1.0;
            down = bd - s_w * dot(bd, s_w);
        }
        down = normalized(down, up * -1.0);
        const Vec3 fwd_p = cross(down, s_w);

        // ---- ground contact: 3 rays, deepest penetration wins
        bool hit_any = false;
        GroundHit best;
        double best_pen = 0, best_dist = R;
        const double ang[3] = {0.0, kRayAngle, -kRayAngle};

        // ---- kerbs / square steps -------------------------------------------
        // The three rays see a step only once the wheel is over it (a 15 cm
        // jump of penetration) or as a horizontal "ground" normal. Instead:
        //  * a bumper probe along the direction of travel, low in the wheel
        //    plane, finds a step face ahead. If the step is low enough to
        //    climb, the wheel is a disc rolling over the step's top EDGE:
        //    radial normal through the axle, penetration from the edge's
        //    distance to the axle, faded out for shallow approach angles
        //    where a tyre slides along a kerb instead of climbing it;
        //  * a sidewall probe to each side finds a face the tyre is rubbing
        //    along: a capped lateral push (deflection, a roll / steer kick the
        //    rider can catch) and a strike event.
        // Steps taller than kKerbMaxStep x R are walls: no roll-up, and the
        // host's chassis collision stops the bike.
        bool step_face[3] = {false, false, false};     // ray k's steep hit belongs to a climbable step
        bool edge_ok = false;
        GroundHit edge_hit;
        double edge_pen = 0, edge_dist = R;
        bool kerb_now = false;
        if (unloaded_time < 0.25) {
            const Vec3 pb = centre + down * R;                         // tyre's lowest point
            const double max_step = kKerbMaxStep * R;
            // top of the step behind a face: straight down from above, just inside the face
            auto step_top = [&](const GroundHit& face, const Vec3& nf, GroundHit& top) {
                const Vec3 o{face.point.x - nf.x * 0.05, pb.y + max_step + 0.04, face.point.z - nf.z * 0.05};
                if (!ground.raycast(o, Y * -1.0, max_step + 0.02, top)) return false;
                return top.distance > 1e-4 && top.normal.y > 0.7 && top.point.y - pb.y > 0.02;
            };
            const double vdir = dot(v + cross(om, c_w), fwd_p) >= 0 ? 1.0 : -1.0;
            const Vec3 probe_o = centre + down * (R - kKerbProbeH);
            Vec3 fwd_h = fwd_p * vdir; fwd_h.y = 0;
            GroundHit fh;
            if (length(fwd_h) > 0.3 && ground.raycast(probe_o, normalized(fwd_h), R + 0.03, fh) && fh.normal.y < 0.5 && fh.distance > 1e-4) {
                Vec3 nf{fh.normal.x, 0, fh.normal.z};
                nf = normalized(nf, fwd_h * -1.0);
                GroundHit top;
                if (step_top(fh, nf, top)) {
                    step_face[vdir > 0 ? 1 : 2] = true;
                    const Vec3 tdir = cross(Y, nf);                     // along the edge
                    const double den = dot(tdir, s_w);                  // sin(approach angle)
                    if (std::fabs(den) > 0.05) {
                        const Vec3 e0{fh.point.x, top.point.y, fh.point.z};
                        const Vec3 e = e0 + tdir * (dot(centre - e0, s_w) / den);      // edge x wheel plane
                        const Vec3 dv = centre - e;
                        const double dist = length(dv);
                        if (dist < R && dist > 0.3 * R && dv.y > 0) {
                            edge_ok = true;
                            edge_pen = (R - dist) * smoothstep(kKerbRollLo, kKerbRollHi, std::fabs(den));
                            edge_dist = dist;
                            edge_hit.distance = dist; edge_hit.point = e; edge_hit.normal = dv * (1.0 / dist); edge_hit.surface = top.surface;
                        }
                    }
                }
            }
            Vec3 lat{s_w.x, 0, s_w.z};
            if (length(lat) > 0.3) {
                lat = normalized(lat);
                const double reach = 0.5 * ws.tire_width + kKerbSideReach;
                for (int sd = 0; sd < 2; ++sd) {
                    const Vec3 dir = sd == 0 ? lat : lat * -1.0;
                    GroundHit sh;
                    if (!ground.raycast(probe_o, dir, reach, sh) || sh.normal.y > 0.5 || sh.distance <= 1e-4) continue;
                    Vec3 nf{sh.normal.x, 0, sh.normal.z};
                    nf = normalized(nf, dir * -1.0);
                    const Vec3 r_k = c_w + down * (R * kKerbArm);
                    const Vec3 v_k = v + cross(om, r_k);
                    const double closing = -dot(v_k, nf);
                    const double pen_s = reach - sh.distance;
                    const double fmag = clampd(kKerbK * pen_s + kKerbC * closing, 0.0, kKerbCap * d.fz0[i]);
                    Vec3 vt = v_k - nf * dot(v_k, nf); vt.y = 0;
                    const double vt_len = length(vt);
                    const Vec3 Fk = nf * fmag - vt * (kKerbMu * fmag / (vt_len + 0.5));
                    F += Fk;
                    {
                        const Vec3 tk = cross(r_k, Fk);
                        T += Y * tk.y + (tk - Y * tk.y) * kKerbRollShare;
                    }
                    if (i == 0) kerb_steer_q += dot(cross(a_w * -1.0, nf), fwd_p) > 0 ? kKerbSteerKick * fmag : -kKerbSteerKick * fmag;
                    kerb_now = true;
                    if (!wh.kerb && closing > kKerbStrikeMin) {
                        ++kerb_strike_count;
                        tel.kerb_strike_speed = closing;
                        tel.kerb_strike_side = dot(nf, right) < 0 ? 1 : -1;
                    }
                }
            }
        }
        wh.kerb = kerb_now;
        kerb_any = kerb_any || kerb_now;

        bool k0_hit = false;
        for (int k = 0; k < 3; ++k) {
            const Vec3 dir = k == 0 ? down : normalized(down * std::cos(ang[k]) + fwd_p * std::sin(ang[k]));
            GroundHit hit;
            if (!ground.raycast(centre, dir, R + 0.06, hit)) continue;
            if (k > 0 && step_face[k] && hit.normal.y < 0.5) continue;   // the edge contact below stands in for it
            const SurfaceParams& sp = surface_params(hit.surface);
            const double cosn = std::max(0.0, -dot(dir, hit.normal));
            double pen = (R - hit.distance) * cosn + roughness(sp, hit.point);
            if (k == 0) {
                k0_hit = true;
                const double gy = hit.point.y;
                if (wh.g_has) {
                    const double jump = gy - wh.g_y - wh.g_rate * dt;
                    if (jump > kStepMin) wh.step_off += jump;
                    wh.g_rate += ((gy - wh.g_y) / dt - wh.g_rate) * std::min(1.0, dt / 0.03);
                    wh.g_rate = clampd(wh.g_rate, -30.0, 30.0);
                }
                wh.g_y = gy; wh.g_has = true;
                wh.step_off = clampd(wh.step_off, 0.0, std::max(pen, 0.0));
                pen -= wh.step_off;
                wh.step_off = std::max(0.0, wh.step_off - kStepRate * dt);
            }
            if (pen > best_pen) {
                best_pen = pen; best = hit; best_dist = hit.distance; hit_any = true;
            }
        }

        if (!k0_hit) { wh.g_has = false; wh.g_rate = 0; wh.step_off = 0; }
        if (edge_ok && edge_pen > best_pen) {
            best_pen = edge_pen; best = edge_hit; best_dist = edge_dist; hit_any = true;
        }

        const bool was_grounded = wh.grounded;
        double Fn = 0;
        Vec3 n = Y;
        Vec3 r_c = c_w + down * R;
        Vec3 v_c{};
        double gamma = 0, Fn0 = 0;
        const double kt_ = ws.tire_stiffness, ct_ = ws.tire_damping;
        if (hit_any) {
            n = best.normal;
            r_c = best.point - cs.pos;
            v_c = v + cross(om, r_c);
            if (i == 0) v_c += cross(a_w * -1.0, r_c - axis_pt_w) * steer_rate_now;
            gamma = std::max(0.0, -dot(d_w, n));
            const double pen_rate = -dot(v_c, n) - wh.xv * gamma;
            Fn0 = kt_ * best_pen + ct_ * pen_rate;
            if (Fn0 < 0) Fn0 = 0;
        }

        // ---- unsprung DOF, linearly implicit in (x, xv)
        double ks, bump;
        const double fs_spring = spring_force(ss, wh.x, ks, bump);
        double cs_ = wh.xv >= 0 ? ss.damp_compression : ss.damp_rebound;
        // bump-stop elastomer is lossy (hysteresis): no trampoline on bottom-out
        if (bump > 0) cs_ += kBumpStopLoss * 2.0 * std::sqrt(ss.bump_stop_rate * 0.5 * d.M);
        const double mu_ = std::max(ws.unsprung_mass, 0.5);
        double k_eff = ks, c_eff = cs_;
        if (Fn0 > 0) { k_eff += kt_ * gamma * gamma; c_eff += ct_ * gamma * gamma; }
        const double rhs = gamma * Fn0 + (Fn0 > 0 ? wh.fric_axis + ct_ * gamma * gamma * wh.xv : 0.0) - fs_spring;
        const double xv_new = (wh.xv + dt / mu_ * rhs) / (1.0 + dt / mu_ * (k_eff * dt + c_eff));
        const double dxv = xv_new - wh.xv;
        double Fs = fs_spring + ks * dt * xv_new + cs_ * xv_new;   // force on the chassis mount
        if (Fn0 > 0) Fn = std::max(0.0, Fn0 - kt_ * gamma * dt * xv_new - ct_ * gamma * dxv);
        wh.xv = xv_new;
        wh.x += dt * xv_new;
        const bool grounded = Fn > 0;
        wh.grounded = grounded;
        if (grounded) any_contact = true;
        if (grounded && !was_grounded) {
            const double closing = -dot(v_c, n);
            if (closing > impact_speed) impact_speed = closing;
            touched[i] = true;
            touch_closing[i] = closing;
        }

        // suspension force on the chassis (acts along the slider axis through the wheel centre)
        F += d_w * -Fs;
        T += cross(c_w, d_w * -Fs);

        // ---- brakes / drive
        const double brake_lever = i == 0 ? in.front_brake : std::max(in.rear_brake, assist_rear_brake);
        const double brake_fade = kBrakeFadeMax * smoothstep(ws.brake_fade_temp, ws.brake_fade_temp + kBrakeFadeSpan, wh.rotor_temp);
        const double Tb = brake_lever * ws.brake_torque_max * (1.0 - brake_fade);
        const double Tdrive = i == 1 ? pt_out.wheel_torque : 0.0;
        const double dTdw = i == 1 ? pt_out.dtorque_dspin : 0.0;
        const double Iw = std::max(ws.spin_inertia, 1e-3);
        const double c_bearing = 0.004;
        const double spin_old = wh.spin;

        double Fx = 0, Fy = 0, slip_ratio = 0, slip_angle = 0, usage = 0, sink = 0;
        Vec3 Ftire{};
        Vec3 fwd_t = fwd_p, right_t = s_w * -1.0;
        const Vec3 sxn = cross(s_w, n);
        const double sxn_len = length(sxn);
        bool locked = false;

        if (grounded && sxn_len > 0.15) {
            const SurfaceParams& sp = surface_params(best.surface);
            fwd_t = sxn * (1.0 / sxn_len);
            right_t = cross(fwd_t, n);
            const double vx = dot(v_c, fwd_t);
            const double vy = dot(v_c, right_t);
            const double vy_nosteer = dot(v + cross(om, r_c), right_t);
            const double grip = tire_surface_grip(ws.tire, best.surface);
            const double ls = clampd(1.0 - kLoadSens * (Fn / std::max(d.fz0[i], 1.0) - 1.0), 0.75, 1.08);
            const double mux = std::max(sp.mu_long * grip * ls, 0.02);
            const double muy = std::max(sp.mu_lat * grip * ls, 0.02);
            wh.mu_lat = sp.mu_lat * grip;
            const double stiff = clampd(sp.stiffness, 0.15, 1.5);
            const double kp = kSlipPeakLong / stiff, ap = kSlipPeakLat / stiff;
            const Curve cv = make_curve(sp.slide_ratio);
            (i == 1 ? rear_slip_peak : front_slip_peak) = std::atan(ap);
            const double sigx = kRelaxLong;
            const double sigy = i == 0 ? kRelaxLatFront * (1.0 + 1.5 * clampd(geo.fork_flex, 0, 1)) : kRelaxLatRear;
            const double Rl = clampd(best_dist, 0.5 * R, R);
            const double avx = std::fabs(vx);
            const double fade = 1.0 / (1.0 + (avx / 1.5) * (avx / 1.5));

            // lateral transient slip (implicit decay)
            wh.eta = (wh.eta - dt * vy) / (1.0 + dt * avx / sigy);
            wh.eta = clampd(wh.eta, -kSlipStateMax * sigy * ap, kSlipStateMax * sigy * ap);
            // A tyre that slid to a standstill keeps no more deflection than
            // its carcass holds elastically. The slip state past the peak is
            // slip, not stretch, and it only relaxes with distance rolled:
            // without this a locked-wheel stop left ~9 cm of it wound up and
            // the bike was pushed back out of the stop at the friction limit.
            {
                const double vs = avx + std::fabs(vy);
                const double rel = std::min(1.0, dt * kSlipRestRate / (1.0 + (vs / kSlipRestSpeed) * (vs / kSlipRestSpeed)));
                const double el = kSlipElastic * sigy * ap;
                wh.eta -= (wh.eta - clampd(wh.eta, -el, el)) * rel;
            }
            const double sy = wh.eta / (sigy * ap);
            const double sx_old = wh.xi / (sigx * kp);
            const double gs = curve_over_s(cv, std::sqrt(sx_old * sx_old + sy * sy));
            const double kx = mux * Fn * gs / (sigx * kp);          // secant stiffness N/m
            // low-speed damping, capped so the explicit chassis roll/pitch response to it stays stable
            const double c_cap = 0.2 * std::min(d.I.x, d.I.z) / (std::max(dot(r_c, r_c), 0.05) * dt);
            const double cx = std::min(kLowSpeedDamp * Fn, c_cap) * fade;
            const double cy = std::min(kLowSpeedDamp * Fn, c_cap) * fade;

            // camber thrust (needs a rolling tyre)
            const double sn = clampd(dot(s_w, n), -0.9, 0.9);
            const double camber_tan = sn / std::sqrt(1.0 - sn * sn);
            const double roll_f = std::min(1.0, avx / 2.0);
            Fy = muy * Fn * gs * sy + kCamberGain * Fn * clampd(camber_tan, -1.2, 1.2) * roll_f * std::min(1.0, muy) -
                 cy * vy_nosteer;

            // longitudinal: implicit solve of spin + tyre deflection
            const double a = 1.0 / (1.0 + dt * avx / sigx);
            const double Kc = Rl * (kx * a * dt * Rl + cx * Rl);
            const double D = Iw / dt - dTdw + c_bearing + Kc;
            const double rhs_w = (Iw / dt - dTdw) * spin_old + Tdrive - Rl * (kx * a * (wh.xi - dt * vx) - cx * vx);
            double spin_new = rhs_w / D;
            const double db = Tb / D;
            if (std::fabs(spin_new) <= db) { spin_new = 0; locked = Tb > 0; }
            else spin_new -= sgn(spin_new) * db;
            double xi_new = a * (wh.xi + dt * (Rl * spin_new - vx));
            Fx = kx * xi_new + cx * (Rl * spin_new - vx);

            // friction ellipse
            usage = std::sqrt((Fx / (mux * Fn)) * (Fx / (mux * Fn)) + (Fy / (muy * Fn)) * (Fy / (muy * Fn)));
            if (usage > 1.0) {
                Fx /= usage; Fy /= usage;
                // force is saturated -> independent of spin: redo the spin step explicitly
                const double D2 = Iw / dt - dTdw + c_bearing;
                spin_new = ((Iw / dt - dTdw) * spin_old + Tdrive - Rl * Fx) / D2;
                const double db2 = Tb / D2;
                locked = false;
                if (std::fabs(spin_new) <= db2) { spin_new = 0; locked = Tb > 0; }
                else spin_new -= sgn(spin_new) * db2;
                xi_new = a * (wh.xi + dt * (Rl * spin_new - vx));
            }
            wh.xi = clampd(xi_new, -kSlipStateMax * sigx * kp, kSlipStateMax * sigx * kp);
            {
                const double vs = avx + std::fabs(Rl * spin_new - vx);
                const double rel = std::min(1.0, dt * kSlipRestRate / (1.0 + (vs / kSlipRestSpeed) * (vs / kSlipRestSpeed)));
                const double el = kSlipElastic * sigx * kp;
                wh.xi -= (wh.xi - clampd(wh.xi, -el, el)) * rel;
            }
            wh.spin = spin_new;

            // rolling resistance + sinkage drag (on the chassis, not the spin)
            wh.load_f += (Fn - wh.load_f) * std::min(1.0, dt / 0.05);
            if (sp.sinkage > 0)
                sink = sp.sinkage * clampd(wh.load_f / kSinkRefLoad * kSinkRefWidth / std::max(ws.tire_width, 0.02), 0.0, 1.0);
            const double drag = (sp.rolling_resist + sp.sink_drag * sink) * Fn * std::tanh(vx / 0.4);

            Ftire = n * Fn + fwd_t * (Fx - drag) + right_t * Fy;
            wh.fric_axis = -dot(fwd_t * (Fx - drag) + right_t * Fy, d_w);

            const double vden = std::max(avx, 0.5);
            slip_ratio = clampd((spin_new * Rl - vx) / vden, -5.0, 5.0);
            slip_angle = std::atan2(vy, vden);
            // a braked wheel creeping at the friction limit is as good as locked
            locked = (locked || (Tb > 0 && slip_ratio < -0.9)) && avx > 0.3;

            // lateral grip left over for the lean-cap assist once drive/brake/drag took their share
            {
                const double ux = std::min(std::fabs(Fx - drag) / (mux * Fn), 0.85);
                mu_min = std::min(mu_min, sp.mu_lat * grip * std::sqrt(1.0 - ux * ux));
                mu_raw = std::min(mu_raw, sp.mu_lat * grip);
            }
            // chassis: perpendicular part at the contact point, axial part via the spring
            const double along = dot(Ftire, d_w);
            const Vec3 Fperp = Ftire - d_w * along;
            F += Fperp;
            T += cross(r_c, Fperp) + cross(r_c - c_w, d_w * along);
            // the wheel is free about its axle: that moment goes into the spin instead
            T -= s_w * dot(cross(r_c - c_w, Ftire), s_w);
            // drive/brake reaction on the chassis (equal & opposite to what the wheel got)
            const double T_applied = Iw * (spin_new - spin_old) / dt + Rl * Fx;
            T -= s_w * T_applied;

            if (i == 0) { front_force = Ftire; front_rc = r_c; front_axis_pt = axis_pt_w; }
        } else {
            // airborne wheel (or lying flat): spin dynamics only
            if (grounded) {
                // degenerate contact (wheel plane ~ parallel to the ground): normal force only
                const double along = dot(n * Fn, d_w);
                const Vec3 Fperp = n * Fn - d_w * along;
                F += Fperp;
                T += cross(r_c, Fperp) + cross(r_c - c_w, d_w * along);
            } else {
                wh.load_f += (0.0 - wh.load_f) * std::min(1.0, dt / 0.05);
            }
            wh.fric_axis = 0;
            wh.xi *= 0.9; wh.eta *= 0.9;
            const double D = Iw / dt - dTdw + c_bearing;
            double spin_new = ((Iw / dt - dTdw) * spin_old + Tdrive) / D;
            const double db = Tb / D;
            if (std::fabs(spin_new) <= db) spin_new = 0;
            else spin_new -= sgn(spin_new) * db;
            wh.spin = spin_new;
            T -= s_w * (Iw * (spin_new - spin_old) / dt);
        }
        wh.rot += wh.spin * dt;

        // rotor temperature
        {
            const double heat = Tb * std::fabs(wh.spin);      // zero when locked
            const double Crotor = ws.rotor_thermal_mass > 0 ? ws.rotor_thermal_mass : 90.0 + 0.9 * ws.brake_torque_max;
            const double cool = std::max(ws.rotor_cooling, 0.0) * (1.5 + 0.5 * speed) * (wh.rotor_temp - cfg.ambient_temp);
            wh.rotor_temp += dt * (heat - cool) / std::max(Crotor, 10.0);
        }
        // bump-stop event counter (re-armed after a short time off the stop)
        if (bump > 0) {
            if (wh.off_stop >= kBottomRearm) ++bottom_out_count;
            wh.off_stop = 0;
        } else {
            wh.off_stop += dt;
        }

        // telemetry
        wt.grounded = grounded;
        if (grounded) { wt.surface = best.surface; wt.contact_point = best.point; wt.contact_normal = n; }
        wt.load = Fn;
        wt.slip_ratio = slip_ratio;
        wt.slip_angle = slip_angle;
        wt.spin = wh.spin;
        wt.long_force = Fx;
        wt.lat_force = Fy;
        wt.grip_usage = usage;
        wt.susp_travel = wh.x;
        wt.susp_travel_norm = clampd(wh.x / std::max(ss.travel, 1e-3), 0.0, 1.0);
        wt.susp_velocity = wh.xv;
        wt.bottomed = bump > 0;
        wt.bottom_out_force = bump;
        wt.sinkage = sink;
        wt.locked = locked;
        wt.rotor_temp = wh.rotor_temp;
        wt.wheel_speed = wh.spin * R;
        wt.brake_fade = brake_fade;
        wt.center = centre;
    }

    // ---- flight state machine, landings ------------------------------------
    // `airborne` is debounced: both wheels unloaded for kAirDebounce. The first
    // wheel contact after that is the touchdown; the other wheel touching
    // within kLandWindow belongs to the same landing, and a short rebound hop
    // right after a landing is not a new one.
    Vec3 kick_w{};                       // angular-velocity impulse of a trick landing (world)
    {
        const bool unloaded = !w[0].grounded && !w[1].grounded;
        since_landing += dt;
        if (unloaded) {
            unloaded_time += dt;
            if (unloaded_time >= kAirDebounce) airborne = true;
        } else {
            if (airborne) {
                airborne = false;
                ground_time = 0;
                const bool rebound = since_landing < kBounceWindow && unloaded_time < kBounceFlight;
                if (rebound) {
                    land_window = kLandWindow;               // still the same landing
                } else if (unloaded_time >= kMinFlight && !crashed) {     // a crashed bike tumbling is not landing
                    ++landing_count;
                    landing_impact = 0;
                    since_landing = 0;
                    land_window = kLandWindow;
                    land_flight = unloaded_time;
                    land_kicked = 0;
                }
            }
            unloaded_time = 0;
        }
        if (airborne) ground_time = 0; else ground_time += dt;
        if (land_window > 0) {
            const double feet_k = smoothstep(kTrickKickStart, kTrickKickFull, in.feet_off);
            const double hands_k = smoothstep(kTrickKickStart, kTrickKickFull, in.hands_off);
            for (int i = 0; i < 2; ++i) {
                if (!touched[i]) continue;
                const double c = touch_closing[i];
                if (c > landing_impact) landing_impact = c;
                if (land_flight < kTrickMinFlight || crashed || (land_kicked & (1 << i))) continue;
                land_kicked |= 1 << i;
                // Nobody is bracing the bike: the rider's weight arrives late and
                // off-centre. Roll kick in the direction the bike is already
                // going (deterministic), nose-down pitch kick.
                const double k = std::max(feet_k, kTrickHandsKick * hands_k);
                if (k > 0) {
                    double dir = sgn(lean + 0.25 * lean_rate);
                    if (dir == 0) dir = in.leg_out != 0 ? sgn(in.leg_out) : (in.body_lat != 0 ? sgn(in.body_lat) : 1.0);
                    kick_w += head * (dir * kTrickRollKick * k * c) + right * (-kTrickPitchKick * k * c);
                }
                double limit = 1e9;
                if (in.feet_off > kBailLevel) limit = lerp(kBailFeetHi, kBailFeetLo, (in.feet_off - kBailLevel) / (1.0 - kBailLevel));
                if (in.hands_off > kBailLevel) {
                    const double lh = lerp(kBailHandsHi, kBailHandsLo, (in.hands_off - kBailLevel) / (1.0 - kBailLevel));
                    limit = in.feet_off > kBailLevel ? kBailBothScale * std::min(limit, lh) : lh;
                }
                if (c > limit) bail_pending = true;
            }
            land_window -= dt;
        }
    }
    if (mu_min < 10.0) mu_est += (mu_min - mu_est) * std::min(1.0, dt / (mu_min < mu_est ? 0.08 : 0.4));
    if (mu_raw < 10.0) mu_surf += (mu_raw - mu_surf) * std::min(1.0, dt / (mu_raw < mu_surf ? kGripScaleDown : kGripScaleUp));

    // ---- rider balance controller (assist layer) ---------------------------
    const double steer_lim = clampd(geo.steer_limit_deg, 5.0, 85.0) * kDeg;
    const double front_w = clampd(w[0].load_f / std::max(0.25 * d.fz0[0], 1.0), 0.0, 1.0);
    // hands off the bars: no arm torque and no arm damping (trail + gyro only);
    // feet off the pegs: the rider cannot brace, the balance assist is weaker.
    const double hands = 1.0 - in.hands_off;
    const double bal = crashed ? 0.0 : clampd(s.assist.balance, 0.0, 2.0) * (1.0 - kFeetOffBalance * in.feet_off);
    double steer_target = 0, kp_arm = 0, kd_arm = 0, raw_torque = 0;
    {
        const double av = std::fabs(vfwd);
        const double max_lean = clampd(s.assist.max_lean_deg, 5.0, 75.0) * kDeg;
        const double lean_grip = s.assist.grip_lean_margin > 0 ? std::atan(s.assist.grip_lean_margin * mu_est) : max_lean;
        const double lean_speed = std::atan(av * av / (grav * 3.0));
        // The extended leg hangs weight to one side. The rider balances it by
        // leaning the bike that much the other way: straight-line riding stays
        // straight and leg-out cornering does not eat into the grip margin.
        const double leg_ang = std::atan2(s.rider.mass * kLegShiftLat * in.leg_out, d.M * std::max(geo.com_height, 0.2));
        // The front tyre is the one that must not let go: when it is asked for
        // more side force than it has (a tight turn held at walking-to-town
        // pace does that well inside the lean the grip estimate allows), the
        // rider stands the bike up a little until it bites again. Not while
        // the front brake is doing the asking, and not in a slide.
        {
            const WheelTelemetry& f = tel.wheel[0];
            const bool sliding = std::fabs(in.leg_out) > 0.1 || rear_loose > 0.3;   // a drift is the rider's own doing
            // (raw mode, grip_lean_margin <= 0: the rider leans until the tyres let go)
            const double use = f.grounded && in.front_brake < 0.2 && !crashed && !sliding && s.assist.grip_lean_margin > 0
                                   ? std::fabs(f.lat_force) / std::max(mu_est * f.load, 1.0) : 0.0;
            front_use += (std::min(use, 1.5) - front_use) * std::min(1.0, dt / kFrontEaseUse);
            if (front_use > kFrontEase) lean_ease = std::max(kFrontEaseMin, lean_ease - kFrontEaseRate * (front_use - kFrontEase) * dt);
            else lean_ease = std::min(1.0, lean_ease + kFrontEaseBack * (kFrontEase - front_use) * dt);
        }
        // The stick's range maps to the lean this surface carries (followed
        // slowly: rolling onto gravel re-scales a half-stick corner over half
        // a second); what the tyres have left right now (drive / brake force,
        // a sudden patch of paint) only caps it. A part-stick corner therefore
        // keeps its lean when the throttle moves.
        const double lean_cap = s.assist.grip_lean_margin > 0 ? lean_grip : 1e9;
        const double lean_scale = std::min(max_lean, std::min(lean_speed,
                s.assist.grip_lean_margin > 0 ? std::atan(s.assist.grip_lean_margin * mu_surf) : max_lean));
        lean_limit = std::min(lean_scale, lean_cap);
        // The rider's weight is part of the lean: 15 cm of hang-off is worth
        // some 8 deg, and the grip margin is about lateral acceleration, not
        // about the angle of the frame. So the cap applies to bike + rider:
        // leaning in at part stick tightens the line as before (body
        // english), leaning in at full stick stands the bike up under the
        // rider instead of asking the tyres for a tenth of a g they do not
        // have (full stick + half a body lean low-sided on dry asphalt).
        const double body_k = front_w * s.rider.mass / (d.M * std::max(geo.com_height, 0.2));
        const double body_ang = std::atan(body_k * rider_off.x);
        const double body_rate = body_k * rider_vel.x;      // (the rider on the move is lean on the move)
        const double want = clampd(in.steer * lean_ease * lean_scale + body_ang - kLegLeanTrim * leg_ang, -lean_cap, lean_cap) - body_ang;
        // The target follows the stick at a limited rate, and that rate itself
        // through a short lag (no corner where it starts or stops moving).
        // With the front tyre unloaded (wheelie, flight) the lean loop has no
        // say: the target follows the bike's own lean instead, so the loop
        // picks the bike up where it is when the tyre comes back down.
        {
            const double slew = kLeanSlew * lerp(1.0, kLeanSlewLoose, rear_loose);
            const double rate_des = clampd(kLeanFollow * (want - lean_target), -slew, slew) * front_w;
            lean_trate += (rate_des - lean_trate) * std::min(1.0, dt / kLeanFollowLag);
            lean_target += lean_trate * dt;
            if (front_w < 1.0 && !crashed) {
                const double cap_now = std::min(max_lean, lean_cap);
                lean_target += (clampd(lean, -cap_now, cap_now) - lean_target) * (1.0 - front_w) * std::min(1.0, dt / kLeanTrack);
            }
        }
        const double blend = smoothstep(1.5, 4.0, av);
        // slow trim so the steady-state lean matches the request
        // (only once the bike has settled on a steady target: integrating
        // through the roll-in winds the trim up by the whole transient, the
        // bike then over-leans by a quarter and takes two seconds to creep back)
        if (blend > 0.99 && front_w > 0.9 && !crashed)
            lean_int = clampd(lean_int + (lean - lean_target) * dt * (1.0 - smoothstep(0.04, 0.20, std::fabs(lean_rate))) *
                                                 (1.0 - smoothstep(0.02, 0.15, std::fabs(lean_trate))), -kLeanTrimMax, kLeanTrimMax);
        else
            lean_int *= 1.0 - std::min(1.0, dt / 0.5);
        // The trim belongs to the lean it was learned at: it goes as the
        // target moves away (kLeanTrimBleed per radian), instead of being
        // carried into the next corner or the straight and unwound there
        // over seconds (the bike stayed 2 deg off upright after a release).
        lean_int *= 1.0 - std::min(1.0, kLeanTrimBleed * std::fabs(lean_trate) * dt);
        // Closed loop: an inverted pendulum of height h steered to
        //   lean'' = -wn^2 (lean - target) - 2 zeta wn lean',  wn^2 = stiff g / h,
        // softer at speed, better damped with a higher `balance` (arcade).
        const double h_roll = std::max(geo.com_height, 0.3);
        // (and while the rear tyre is loose - locked, spinning, unloaded -
        // the rider does not throw the bike about: the tail would follow)
        const double stiff = kLeanStiff * lerp(1.0, kLeanStiffFast, smoothstep(kLeanFastLo, kLeanFastHi, av)) * lerp(1.0, kLeanStiffLoose, rear_loose);
        const double zeta_l = lerp(kLeanZeta, kLeanZetaAssist, clampd((bal - 1.0) / 0.6, 0.0, 1.0)) + kLeanZetaFast * smoothstep(kLeanFastLo, kLeanFastHi, av) + kLeanZetaLoose * rear_loose;
        const double k_rate = 2.0 * zeta_l * std::sqrt(stiff * h_roll / grav), k_int = kLeanTrim;
        // (between walking pace and 12 km/h the rider's feet share the
        // balancing - see the feet-down righting below - and the loop's
        // counter-steer fades with them: the stick turns the bike at once
        // instead of first steering away to tip it in)
        const double fb = 1.0 - (1.0 - smoothstep(kFeetLo, kFeetHi, av)) * std::min(1.0, clampd(s.assist.low_speed_stability, 0.0, 2.0));
        // (gravity is compensated at the lean the bike has, not the one it
        // should have: tan() is convex, and with a far-away target the old
        // form tan(target) + k (lean - target) balanced at a lean well short of it)
        const double tan_t = std::tan(clampd(lean_target + body_ang, -1.1, 1.1)), tan_l = std::tan(clampd(lean + body_ang, -1.1, 1.1));
        double a_c = grav * (tan_t + fb * (tan_l - tan_t + stiff * (lean - lean_target) + k_rate * (lean_rate + body_rate)) + k_int * lean_int);
        const double a_lim = 1.25 * grav * std::max(mu_est, 0.2);
        a_c = clampd(a_c, -a_lim, a_lim);
        const double ve = std::max(av, 2.5);
        double tan_gs = geo.wheelbase * a_c / (ve * ve);                // ground-plane steer
        // Steer into the slide. The line above is the no-slip kinematic steer
        // for the wanted lateral acceleration; it is blind to the rear end
        // stepping out. When the rear tyre has no lateral grip to give (locked,
        // spinning or unloaded under hard front braking) the bike yaws about
        // the front contact and a drift-blind rider winds it into a spin and a
        // high-side. A real rider (and the trail) points the front wheel where
        // the bike is actually going: add the rear slip angle, with a deadband
        // of ordinary cornering slip that closes as the rear loses grip.
        {
            const Vec3 p_r = up * (d.rc_b.y - s.wheel[1].radius) - fwd * d.rc_b.z;
            const Vec3 v_r = v + cross(om, p_r);
            const double alpha_r = std::atan2(dot(v_r, right_h), ve);
            const double rear_w = clampd(w[1].load_f / std::max(0.25 * d.fz0[1], 1.0), 0.0, 1.0);
            const double loose_now = std::max(1.0 - rear_w, smoothstep(0.35, 0.8, std::fabs(tel.wheel[1].slip_ratio)));
            rear_loose += (loose_now - rear_loose) * std::min(1.0, dt / (loose_now > rear_loose ? 0.03 : 0.25));
            const double dead = kSlideDeadband * rear_slip_peak * (1.0 - rear_loose);
            const double ex = alpha_r - clampd(alpha_r, -dead, dead);
            // While the rear is loose, yaw rate is no longer lateral acceleration
            // (the bike can rotate without being pushed sideways), so the
            // kinematic law above stops being a force command. Blend towards
            // "front wheel along its own velocity + the slip angle that gives
            // the wanted side force", keeping part of the yaw-rate feedback.
            const double yaw_err = -om.y - a_c / ve;                     // + = yawing right more than wanted
            const double slip_des = kSlideForceGain * clampd(a_c / (grav * std::max(mu_est, 0.2)), -1.0, 1.0) * front_slip_peak;
            const double comp = kSlideSteerGain * ex +
                                rear_loose * ((1.0 - kSlideYawGain) * yaw_err * geo.wheelbase / ve + slip_des);
            tan_gs += std::tan(clampd(comp, -0.7, 0.7));
        }
        const double steer_ctrl = std::atan(tan_gs * std::cos(lean) / d.sin_ha);
        const double steer_direct = in.steer * 0.7 * steer_lim;
        steer_target = lerp(steer_direct, steer_ctrl, blend) * front_w;
        steer_target = clampd(steer_target, -0.95 * steer_lim, 0.95 * steer_lim);
        const double Is = std::max(geo.steer_inertia, 0.01);
        kp_arm = bal * hands * std::max(380.0, Is * 1600.0);
        kd_arm = 2.0 * std::sqrt(std::max(kp_arm, 0.0) * Is);
        raw_torque = (1.0 - std::min(bal, 1.0)) * hands * in.steer * 35.0;   // balance=0: stick = bar torque

        // roll assists (documented departures from pure physics):
        //  * feet-down righting below ~2-3 m/s,
        //  * modest roll hold while the front wheel is unloaded (wheelie).
        if (!crashed && any_contact) {
            // CoM height above the contact patch (grows a lot in a wheelie)
            double h = geo.com_height;
            if (w[1].grounded) h = clampd(cs.pos.y - tel.wheel[1].contact_point.y, 0.5 * h, 2.5 * h);
            else if (w[0].grounded) h = clampd(cs.pos.y - tel.wheel[0].contact_point.y, 0.5 * h, 2.5 * h);
            const double Ig = d.I.z + d.M * h * h;
            const double mgh = d.M * grav * h;
            const double w_fd = (1.0 - smoothstep(kFeetLo, kFeetHi, av)) * clampd(s.assist.low_speed_stability, 0.0, 2.0);
            const double w_wh = (1.0 - front_w) * (w[1].grounded ? 1.0 : 0.0) * std::min(bal, 1.0) * smoothstep(1.0, 3.0, av);
            const double K = w_fd * 3.0 * mgh + w_wh * 3.0 * mgh;
            // feet-down: hold the lean the stick asks for (at walking pace that
            // is next to upright); wheelie: a little stick authority.
            // (Not the coordinated lean of the turn the bike happens to be in:
            // that reference follows the bike, so between 9 and 11 km/h, where
            // this spring and the lean loop are both strong, nothing anchored
            // the lean - the loop counter-steered against the feet for as long
            // as the stick was held and the bike turned the wrong way.)
            const double lean_ref = K > 0 ? (w_fd * 3.0 * mgh * lean_target + w_wh * 3.0 * mgh * in.steer * 0.10) / K : 0.0;
            const double Dm = 2.0 * std::sqrt(std::max(K, 0.0) * Ig) * 0.8;
            // Apply as an angular acceleration purely about the heading axis
            // (T = I*alpha): with the bike pitched up, a plain torque about
            // `head` would leak into yaw through the unequal roll/yaw inertias.
            const Vec3 Ih = inertia_mul(head);
            double tau = -(K * (lean - lean_ref) + Dm * lean_rate);
            // Arcade (balance above 1): the rider also throws the bike into
            // the lean the stick is moving to, instead of waiting for the
            // counter-steer to tip it (0.3 s before anything happened after
            // a flick), and picks it up the same way on the way out. Only
            // while the target is on the move, and never more than a firm
            // shove: the tyres still do the cornering.
            {
                const double w_thr = clampd((bal - 1.0) / 0.6, 0.0, 1.0) * front_w * smoothstep(kFeetLo, kFeetHi, av) * (1.0 - rear_loose) *
                                     smoothstep(0.05, 0.40, std::fabs(lean_trate)) * (crashed ? 0.0 : 1.0);
                if (w_thr > 0) tau += w_thr * clampd(Ig * (lean_trate - lean_rate) / kThrowTime, -kThrowMax * mgh, kThrowMax * mgh);
            }
            T += Ih * (tau / std::max(dot(Ih, head), 1e-6));
            // wheelie: nothing but the rear tyre resists yaw, so the rider also
            // damps the yaw rate towards the coordinated rate for the current lean
            if (w_wh > 0) {
                const double om_y_des = -grav * std::tan(clampd(lean, -0.6, 0.6)) / std::max(av, 2.0);
                T += inertia_mul(Y) * (-kWheelieYawDamp * w_wh * (om.y - om_y_des));
            }

            // Leg-out outrigger (flat-track foot): while the bike is leant
            // towards the extended leg and the rear is sliding, the skimming
            // foot is a one-sided support. It pushes back only when the bike
            // drops further than the lean its lateral acceleration can carry
            // (i.e. it is low-siding), up to a capped torque, and it damps
            // yaw a little. Nothing happens upright or on a gripping tyre.
            if (in.leg_out != 0 && w[1].grounded) {
                const double side = sgn(in.leg_out);
                const double lean_s = lean * side;                   // + = towards the leg
                const double w_lean = smoothstep(kLegLeanMin, kLegLeanFull, lean_s) * (1.0 - smoothstep(kLegLeanMax - 8.0 * kDeg, kLegLeanMax, lean_s));
                const double w_speed = smoothstep(kLegSpeedLo, kLegSpeedLo + 2.0, av) * (1.0 - smoothstep(kLegSpeedHi - 6.0, kLegSpeedHi, av));
                const double w_mu = 1.0 - 0.7 * smoothstep(0.85, 1.05, w[1].mu_lat);
                const Vec3 p_r = up * (d.rc_b.y - s.wheel[1].radius) - fwd * d.rc_b.z;
                const double alpha_r = std::atan2(std::fabs(dot(v + cross(om, p_r), right_h)), std::max(av, 2.5));
                const double w_slide = std::max(rear_loose, smoothstep(0.7, 1.3, alpha_r / std::max(rear_slip_peak, 0.02)));
                const double wl = std::fabs(in.leg_out) * w_lean * w_speed * w_mu * w_slide;
                if (wl > 0) {
                    const double lean_eq = std::atan(clampd(dot(acc_f, right_h) * side / grav, 0.0, 1.5));
                    const double Kl = kLegK * mgh;
                    const double Dl = kLegD * 2.0 * std::sqrt(Kl * Ig);
                    const double push = clampd(Kl * (lean_s - lean_eq) + Dl * lean_rate * side, 0.0, kLegTorqueMax * mgh);
                    T += Ih * (-side * wl * push / std::max(dot(Ih, head), 1e-6));
                    const double om_y_des = -grav * std::tan(clampd(lean, -0.9, 0.9)) / std::max(av, 2.0);
                    T += inertia_mul(Y) * (-kLegYawDamp * wl * (om.y - om_y_des));
                }
            }
        }
    }

    // ---- steering DOF -------------------------------------------------------
    double steer_acc = 0;
    {
        const double Is = std::max(geo.steer_inertia, 0.01);
        const Vec3 nega = a_w * -1.0;
        const double Qc = dot(cross(front_rc - front_axis_pt, front_force), nega);
        const double Qg = dot(cross(om, Lspin[0]) * -1.0, nega);
        {
            const double hold_w = std::min(bal, 1.0) * hands * front_w;
            // ... and, slower and only up to a firm push, against the tyre's
            // steady self-aligning load. (All of it at once threw the bars
            // about on a kerb strike; none of it left the bars a third short
            // of where the rider wanted them whenever the bike cornered more
            // upright than its speed asks - hanging off, picking the bike up.)
            if (kerb_steer_q == 0) arm_trail += (clampd(Qc, -kArmTrailMax, kArmTrailMax) - arm_trail) * std::min(1.0, dt / kArmTrail);
            // (not in a slide: there the tyre's pull on the bars is what points the wheel down the road)
            arm_hold += (clampd(-(Qg + arm_trail * (1.0 - rear_loose)) * hold_w, -kArmHoldMax, kArmHoldMax) - arm_hold) * std::min(1.0, dt / kArmHold);
        }
        const double Q = Qc + Qg + raw_torque + kerb_steer_q + arm_hold;
        const double cdamp = std::max(geo.steer_damping, 0.0) + kd_arm;
        double rate_new = (steer_rate + dt / Is * (Q + kp_arm * (steer_target - steer))) /
                          (1.0 + dt * cdamp / Is + dt * dt * kp_arm / Is);
        double steer_new = steer + dt * rate_new;
        if (steer_new > steer_lim) { steer_new = steer_lim; if (rate_new > 0) rate_new = 0; }
        if (steer_new < -steer_lim) { steer_new = -steer_lim; if (rate_new < 0) rate_new = 0; }
        steer_acc = (rate_new - steer_rate) / dt;
        steer_rate = rate_new;
        steer = steer_new;
        // gyroscopic torques: front (minus its steer-axis part), rear fully
        const Vec3 om_f = om + nega * steer_rate;
        const Vec3 tg = cross(om_f, Lspin[0]) * -1.0;
        T += tg + a_w * (Is * steer_acc);
        T += cross(om, Lspin[1]) * -1.0;
    }

    // ---- aero ---------------------------------------------------------------
    F += v * (-0.5 * cfg.air_density * geo.drag_area * speed);

    // ---- tail + body contacts ----------------------------------------------
    bool tail_contact = false, top_contact = false;
    double tail_scrape = 0, tail_closing = 0, body_closing = 0;
    Surface tail_surface = tel.tail_surface;
    {
        const double bar = clampd(geo.scrape_bar, 0.0, 1.0);
        const int n = cfg.body_contacts ? d.npts : 1;
        const double lift = 0.5;
        for (int k = 0; k < n; ++k) {
            const BodyPoint& bp = d.pts[k];
            const Vec3 r = right * bp.p.x + up * bp.p.y - fwd * bp.p.z;
            GroundHit hit;
            if (!ground.raycast(cs.pos + r + Y * lift, Y * -1.0, lift + bp.r, hit)) continue;
            const double pen = (lift + bp.r - hit.distance) * std::max(0.0, hit.normal.y);
            if (pen <= 0) continue;
            const Vec3 vp = v + cross(om, r);
            const double vn = dot(vp, hit.normal);
            const Vec3 vt = vp - hit.normal * vn;
            const double vt_len = length(vt);
            if (bp.kind == 1) {
                tail_contact = true;
                tail_scrape = vt_len;
                tail_surface = hit.surface;
                tail_closing = -vn;
            } else {
                if (bp.kind == 2) top_contact = true;
                if (-vn > body_closing) body_closing = -vn;
            }
            // a fitted scrape bar is a real skid: it carries load here even when
            // the host resolves the rest of the chassis
            const double own = cfg.body_contacts ? 1.0 : (bp.kind == 1 ? bar : 0.0);
            if (own > 0) {
                if (cfg.body_contacts) any_contact = true;
                double N = (kBodyK * pen - kBodyC * vn) * own;
                if (N < 0) N = 0;
                const double mu_b = bp.kind == 1 ? lerp(kBodyMu, kScrapeBarMu, bar) : kBodyMu;
                const double mu_s = mu_b * std::min(1.0, surface_params(hit.surface).mu_long + 0.2);
                const Vec3 Fc = hit.normal * N - vt * (mu_s * N / (vt_len + 0.25));
                F += Fc;
                T += cross(r, Fc);
            }
        }
    }
    const bool tail_strike = tail_contact && !tail_prev &&
                             tail_closing > kTailStrikeSpeed * lerp(1.0, kScrapeBarStrike, clampd(geo.scrape_bar, 0.0, 1.0));
    tel.tail_scrape_bar = tail_contact && geo.scrape_bar > 0.5;
    tail_prev = tail_contact;
    tel.tail_contact = tail_contact;
    tel.tail_scrape_speed = tail_contact ? tail_scrape : 0.0;
    tel.tail_surface = tail_surface;

    // A hop that did not leave a lip: short, low flight (see the air controls).
    if (hop_phase != 0 && !hop_flew && !w[0].grounded && !w[1].grounded && unloaded_time > kAirDebounce)
        hop_big = v.y > kHopBigVy;
    const bool hop_small = hop_phase == 3 && !hop_big && unloaded_time < kHopBigTime;

    // ---- rider body ---------------------------------------------------------
    // Lateral / fore-aft shift: prescribed 2nd-order servo towards the stick.
    // Vertical: the same servo, but the legs are compliant - the rider mass is
    // base-excited by the chassis' proper acceleration along its up axis, so
    // landings and whoops are partly absorbed by the rider (soft end stops).
    {
        const RiderSpec& r = s.rider;
        // feet off the pegs: little left to push against (no preload, weak
        // fore/aft shift); hands off: cannot pull on the bars either.
        const double a_lat = 1.0 - kFeetOffLat * in.feet_off;
        const double a_fore = (1.0 - kFeetOffFore * in.feet_off) * (1.0 - kHandsOffFore * in.hands_off);
        const double a_vert = 1.0 - kFeetOffCrouch * in.feet_off;
        Vec3 target;
        target.x = in.body_lat * r.shift_lat * a_lat;
        target.z = (in.body_fore >= 0 ? -in.body_fore * r.shift_fore : -in.body_fore * r.shift_aft) * a_fore;
        // In the air the fore / aft stick is body english (pull the bike up /
        // push it down, below), not a weight shift: sliding back on a bike
        // that hangs in the air would only rotate it the wrong way.
        // (not in the short flight of a bunny hop: the rider stays where they
        // were when they popped; sliding forward would tip the bike back)
        if (unloaded_time > kAirDebounce && !crashed && hop_phase == 0) target.z *= kAirShiftFore;
        // In a wheelie the rider balances with the body: hanging right off the
        // back is how the front comes up, and as the bike rises from the
        // balance point of that posture towards the one of the neutral
        // posture the rider sits back up, so a held "weight back" does not
        // by itself carry the bike over (enough power still does).
        situp_thr += (in.throttle - situp_thr) * std::min(1.0, dt / (in.throttle > situp_thr ? kSitUpRise : kSitUpFall));
        if (w[1].grounded && !w[0].grounded && target.z > 0 && !crashed) {
            const Vec3& gn = tel.wheel[1].contact_normal;
            const double slope = std::atan2(-dot(gn, head), std::max(gn.y, 0.2));
            const double x0 = geo.wheelbase * (1.0 - clampd(geo.com_rear_bias, 0.05, 0.95));
            const double y0 = std::max(geo.com_height - s.wheel[1].radius, 0.05);
            const double bp_back = std::atan2(std::max(x0 - r.mass / d.M * r.shift_aft, 0.0), y0);
            // (under power only, and for a moment after: with the throttle shut
            // for good - a manual - the weight stays where the rider put it
            // and the rear brake does the work)
            target.z *= 1.0 - kSitUp * smoothstep(0.0, kSitUpThrottle, situp_thr) * smoothstep(bp_back, d.balance_pitch, pitch - slope + 0.10 * pitch_rate);
        }
        target.y = -in.crouch * r.shift_vert * a_vert;
        // leg out: the leg's mass moves the CoM a little to the inside-front
        target.x += in.leg_out * kLegShiftLat;
        target.z -= std::fabs(in.leg_out) * kLegShiftFore;
        // stance poses (rider rig): the CoM shift that goes with the pose
        target += in.stance_offset;
        const double wn = std::max(r.agility, 0.5), zeta = 0.9;
        const double den = 1.0 + dt * 2.0 * zeta * wn + dt * dt * wn * wn;
        Vec3 vel_new = (rider_vel + (target - rider_off) * (wn * wn * dt)) * (1.0 / den);
        // legs
        const double wy = kRiderLegFreq * wn;
        // legs off the pegs do not damp the landing: the rider bounces on the seat
        const double zeta_leg = zeta * (1.0 - kFeetOffLegDamp * in.feet_off);
        // Bunny hop, flight phase: the rider has pulled the bike up under the
        // body and keeps it tucked until it lands (legs then give again).
        if (hop_phase == 3) target.y = std::min(target.y, -kHopTuck * hop_gain * r.shift_vert * a_vert);
        double sy = wy * wy * (target.y - rider_off.y) - 2.0 * zeta_leg * wy * rider_vel.y;
        const double lo = -r.shift_vert - 0.01;
        const double hi = hop_phase != 0 ? kHopTop : 0.3 * r.shift_vert + 0.01;
        const double ws_ = 30.0;
        if (rider_off.y < lo) sy += ws_ * ws_ * (lo - rider_off.y) - 2.0 * ws_ * std::min(rider_vel.y, 0.0);
        if (rider_off.y > hi) sy += ws_ * ws_ * (hi - rider_off.y) - 2.0 * ws_ * std::max(rider_vel.y, 0.0);
        // Bunny hop, push and pull. `sy` is the acceleration the legs give the
        // rider (beyond carrying the weight); the same force presses the bike
        // down. Push: the legs drive the rider up until they are straight -
        // the bike is pressed into its suspension and tyres and the ground
        // pushes back (that impulse is the whole hop). Pull: the rider, now
        // moving up, hauls the bike after them until the two move together.
        if (hop_phase == 1) {
            const double ha = clampd(s.assist.hop_assist, 0.0, 1.0);
            const double boost = (1.0 + kHopArcade * ha) * lerp(1.0, std::max(1.0, d.M / kHopArcadeMass), ha);
            // Going over a crest (the ground under the front wheel already
            // falls away from the ground under the rear) the same move is a
            // pump: the rider stands up into the back side and stays on the
            // ground - no leg drive, no pull.
            if (w[0].grounded && w[1].grounded) {
                const Vec3 &gf = tel.wheel[0].contact_normal, &gr = tel.wheel[1].contact_normal;
                const double crest = std::atan2(dot(gf, head), std::max(gf.y, 0.2)) - std::atan2(dot(gr, head), std::max(gr.y, 0.2));
                hop_pull = std::min(hop_pull, 1.0 - smoothstep(kHopPumpLo, kHopPumpHi, crest));
            }
            sy = kHopAccel * hop_gain * boost * a_vert * hop_pull;
            // the legs follow a bike that sinks into its travel under the push
            double sink = 0;
            for (int i = 0; i < 2; ++i)
                sink += d.fz0[i] / std::max(d.fz0[0] + d.fz0[1], 1.0) * std::max(w[i].x - d.xs[i], 0.0) * -d.d_b[i].y;
            if (rider_off.y >= kHopSwitchY + std::min(sink, kHopReach) || hop_time > 0.35) hop_phase = hop_pull < 0.05 ? 0 : 2;
        } else if (hop_phase == 2) {
            sy = -kHopPull * hop_pull;
            if (rider_vel.y <= 0 || hop_time > 0.50) hop_phase = 3;
        }
        if (hop_phase != 0) {
            const bool off_ground = !w[0].grounded && !w[1].grounded;
            if (off_ground && unloaded_time > kAirDebounce) hop_flew = true;
            if (hop_phase == 3 && ((hop_flew && !off_ground) || (!hop_flew && hop_time > 0.60))) hop_phase = 0;
        }
        const double kc = kRiderLegCoupling;
        const double m_eff = std::max(d.M - kc * r.mass, 0.2 * d.M);
        const double g_term = kc * grav * (up.y - 1.0);
        const double a_u = (dot(F, up) - r.mass * sy + r.mass * g_term) / m_eff;
        const double ry = sy - kc * a_u - g_term;
        vel_new.y = rider_vel.y + ry * dt;
        const Vec3 rider_acc = (vel_new - rider_vel) * (1.0 / dt);
        rider_vel = vel_new;
        rider_off += rider_vel * dt;
        const bool in_air = !w[0].grounded && !w[1].grounded;
        const double air_scale = in_air ? s.assist.air_control : 1.0;
        const Vec3 off_w = right * rider_off.x + up * rider_off.y - fwd * rider_off.z;
        // (a) shifted weight / inertial load of the rider acting off-centre
        const Vec3 spec_force = (Y * (-grav) - acc_f) * r.mass;
        T += cross(off_w, spec_force);
        // (b) reaction of accelerating the rider relative to the bike
        const Vec3 acc_w = right * rider_acc.x + up * rider_acc.y - fwd * rider_acc.z;
        const Vec3 Fr = acc_w * (-r.mass);
        Vec3 pos_b = d.rider_b + rider_off;
        // popping, the rider drives through both feet and both hands: the
        // push goes through the middle of the bike (weight held back or
        // forward still tips it: front or rear wheel first)
        // ... and shifts the pressure between hands and feet to keep the
        // bike from tipping while it leaves the ground.
        if (hop_phase == 1 || hop_phase == 2) {
            const double trim = clampd(kHopTrimP * pitch + kHopTrimD * pitch_rate, -kHopTrimMax, kHopTrimMax);
            pos_b.z = kHopLever * rider_off.z + (hop_phase == 1 ? -trim : trim);
        }
        const Vec3 pos_w = right * pos_b.x + up * pos_b.y - fwd * pos_b.z;
        // (while popping, the rider's vertical load on the bike is this leg
        // force and nothing else: what it does to the bike is kept out of the
        // acceleration the off-centre weight term (a) works with)
        if (hop_phase == 1 || hop_phase == 2) hop_leg = up * dot(Fr, up);
        F += Fr;
        T += cross(pos_w, Fr) * air_scale;

        // Body english: in the air the rider rotates relative to the bike
        // (pulls it up under them, twists it, lays it flat while staying
        // upright). Internal torque: the bike gets -I_rider * (relative
        // angular acceleration), so bike + rider angular momentum is conserved
        // exactly - a move reorients the bike by (I_rider / I_total) x the
        // relative angle and coming back to neutral undoes it. Sustained
        // rotation has to come from the lip or the wheels.
        {
            Vec3 tgt{};
            if (in_air && !crashed) {
                const double hold = (1.0 - kEngFeetOff * in.feet_off) * (1.0 - kEngHandsOff * in.hands_off);
                const double bars = hop_small ? 0.0 : smoothstep(kAirBarsLo, kAirBarsHi, unloaded_time);
                tgt = {in.body_fore * kEngPitchMax * hold, in.steer * kEngYawMax * hold * (1.0 - in.hands_off) * bars,
                       in.body_lat * kEngRollMax * hold};
                // a hop off the flat is too short to throw the bike about: the
                // rider keeps it under them
                // (and uses the same body english to bring it down level)
                if (hop_small)
                    tgt.x = clampd(tgt.x * kHopEnglish + kHopLevelP * pitch + kHopLevelD * pitch_rate, -kEngPitchMax, kEngPitchMax);
            }
            const double we = std::max(kEngFreq * wn, 0.5);
            const double den_e = 1.0 + dt * 2.0 * we + dt * dt * we * we;          // critically damped, implicit
            const Vec3 ev_new = (eng_vel + (tgt - eng) * (we * we * dt)) * (1.0 / den_e);
            const Vec3 e_acc = (ev_new - eng_vel) * (1.0 / dt);
            eng_vel = ev_new;
            eng += eng_vel * dt;
            if (in_air && !crashed) {
                const Vec3 Ir{std::min(r.mass * kEngRadPitch * kEngRadPitch, kEngInertiaCap * d.I.x),
                              std::min(r.mass * kEngRadYaw * kEngRadYaw, kEngInertiaCap * d.I.y),
                              std::min(r.mass * kEngRadRoll * kEngRadRoll, kEngInertiaCap * d.I.z)};
                const Vec3 tb = mul(Ir, e_acc) * (-air_scale);
                T += right * tb.x + up * tb.y - fwd * tb.z;
            }
        }
    }
    // ---- manual / wheelie pull, arcade lift / hold -------------------------
    // The pull: a rider throwing the weight back hangs off the bars and drives
    // the pegs forward; with the rear tyre on the ground that turns the bike
    // about the rear contact. Lumped as a nose-up angular impulse
    // proportional to the distance the rider's mass moved back, fading out
    // before the balance point for the present weight shift (it brings the
    // front up towards it, never past it).
    pull_torque = 0;
    if (w[1].grounded && !crashed) {
        const Vec3& gn = tel.wheel[1].contact_normal;
        const double slope = std::atan2(-dot(gn, head), std::max(gn.y, 0.2));
        const double x_ahead = geo.wheelbase * (1.0 - clampd(geo.com_rear_bias, 0.05, 0.95)) - s.rider.mass / d.M * rider_off.z;
        const double y_above = std::max(geo.com_height - s.wheel[1].radius, 0.05);
        const double bp_now = std::atan2(std::max(x_ahead, 0.0), y_above);
        if (rider_vel.z > 0) {
            const double grip_ = (1.0 - kFeetOffFore * in.feet_off) * (1.0 - in.hands_off);
            const double lead = pitch - slope + kPullRateLead * pitch_rate;
            const double gate = 1.0 - smoothstep(kPullFadeLo * bp_now, kPullFadeHi * bp_now, lead);
            // (only the throw the rider asked for: the body also settles back
            // under drive, and that must not lighten the front tyre in a turn)
            const double asked = smoothstep(kPullAskLo, kPullAskHi, -in.body_fore);
            pull_torque = kPullGain * s.rider.mass * rider_vel.z * grip_ * gate * asked;
            T += right * pull_torque;
        }
        // Wheelie reflex: with the front wheel up the rider works against the
        // bike's rotation (arms and hips give as it comes up, brace as it
        // drops): pitch-rate damping about the rear contact, stronger against
        // going over than against coming down. It holds nothing - a pinned
        // throttle still loops the bike - but the balance point is slow enough
        // to be ridden. Scaled by `balance` like the roll hold.
        if (!w[0].grounded) {
            const double Ic = d.I.x + d.M * (x_ahead * x_ahead + y_above * y_above);
            const double c = pitch_rate > 0 ? kReflexUp : kReflexDown;
            // (getting the front up is not resisted: it comes in towards the
            // balance point of the weight-back posture)
            const double bp_back = std::atan2(std::max(x_ahead + s.rider.mass / d.M * (rider_off.z - s.rider.shift_aft), 0.0), y_above);
            const double high = smoothstep(kReflexLo * bp_back, kReflexHi * bp_back, pitch - slope);
            T += right * (-c * high * std::min(bal, 1.0) * (1.0 - 0.5 * in.hands_off) * Ic * pitch_rate);
        }
        // Arcade lift / hold (assist, NOT physics): a pitch servo towards the
        // hold angle while the rider leans back with the throttle open.
        if (s.assist.manual_assist > 0) {
            const double ma = clampd(s.assist.manual_assist, 0.0, 1.0);
            const double ask = smoothstep(0.25, 0.75, -in.body_fore);
            const double target = hold_pitch - kHoldBelow;
            const double alpha = clampd(kHoldK * (target - (pitch - slope)) - kHoldC * pitch_rate, -kHoldAccDown, kHoldAccUp);
            // lifting needs the rider to ask for it; holding the bike back
            // from going over is always there
            const double on = alpha > 0 ? ma * ask * smoothstep(0.05, 0.35, in.throttle) * smoothstep(0.8, 2.5, std::fabs(vfwd))
                                        : ma * smoothstep(target - 0.10, target, pitch - slope);
            // about the rear contact: the inertia that torque has to turn
            const double Ic = d.I.x + d.M * (x_ahead * x_ahead + y_above * y_above);
            T += right * (Ic * alpha * on);
        }
    }

    // Arcade direct air rotation (assist layer, NOT momentum conserving): the
    // sticks command rotation rates / a lay-over angle.
    bool spin_cmd = false;
    bool spin_pitch = false, spin_yaw = false, spin_roll = false;
    double spin_yaw_w = 0;               // 0..1 how much of the yaw axis the bars have taken (the rest stays with the levelling)
    if (s.assist.air_spin > 0 && !crashed && !w[0].grounded && !w[1].grounded && unloaded_time > kAirDebounce) {
        const double g_ = clampd(s.assist.air_spin, 0, 1);
        auto dz = [](double x) { return std::fabs(x) <= kSpinDeadzone ? 0.0 : sgn(x) * (std::fabs(x) - kSpinDeadzone) / (1.0 - kSpinDeadzone); };
        // (no flips out of a hop off the flat: there is not the air for one)
        // (nor a flat spin; and the bars come in with the air time, see kAirBarsLo)
        const double cf = hop_small ? 0.0 : dz(in.body_fore), cl = dz(in.body_lat);
        const double cy = hop_small ? 0.0 : dz(in.steer) * smoothstep(kAirBarsLo, kAirBarsHi, unloaded_time);
        const Vec3 wb = qrot_inv(q, om);                     // body rates: x pitch(+up), y yaw(+left), z roll(+left)
        Vec3 alpha_b{};
        if (cf != 0) { alpha_b.x = clampd(kSpinGain * (-cf * kSpinPitchRate - wb.x), -45.0, 45.0); spin_cmd = spin_pitch = true; }
        // the bars spin the bike flat: about the world's vertical, so the spin
        // stays a spin whatever the pitch (the levelling below keeps holding
        // pitch and roll meanwhile)
        if (cy != 0) {
            // (progressive: a stick held half over - the corner the bike
            // left the ground in - asks for a ninth of the full rate and
            // leaves most of the yaw axis to the levelling, which keeps the
            // bike near its flight path; full stick is the full spin)
            spin_yaw_w = std::fabs(cy);
            const double a_yaw = spin_yaw_w * clampd(kSpinGain * (-cy * spin_yaw_w * kSpinYawRate - om.y), -45.0, 45.0);
            alpha_b = alpha_b + qrot_inv(q, Y * a_yaw);
            // ... and without the wheels' gyroscopic kick (it would roll the
            // bike over at this yaw rate): assist, not physics
            T += (cross(om, Lspin[0]) + cross(om, Lspin[1])) * (g_ * spin_yaw_w);
            spin_cmd = true;
            spin_yaw = spin_yaw_w > 0.5;
        }
        if (cl != 0 && std::fabs(pitch) < 60.0 * kDeg && up.y > 0) {
            const double a_roll = clampd(kSpinRollK * (cl * kSpinRollAngle - lean) - kSpinRollC * lean_rate, -kSpinRollAcc, kSpinRollAcc);
            alpha_b.z = -a_roll;                             // + lean = rotation about forward = -z body
            spin_cmd = spin_roll = true;
        }
        T += qrot(q, mul(d.I, alpha_b)) * g_;
        (void)spin_cmd;
    }
    if (s.assist.air_stability > 0 && !crashed && !w[0].grounded && !w[1].grounded) {
        // arcade flight levelling (assist layer, not physics): a PD towards the
        // flight path, a touch nose-up so the rear wheel lands first, roll to
        // zero. Applied as an angular acceleration (T = I * alpha).
        const double hold = clampd(s.assist.air_stability, 0, 1)
                * (1.0 - clampd(std::max(hop_small ? 0.0 : std::fabs(in.body_fore), std::fabs(in.body_lat)), 0.0, 1.0))
                * ((spin_pitch || spin_roll) ? 0.0 : 1.0) * smoothstep(0.0, kAirLevelIn, unloaded_time);
        if (hold > 0) {
            const double vh = std::sqrt(v.x * v.x + v.z * v.z);
            const double path = clampd(std::atan2(v.y, std::max(vh, 1.0)), -30.0 * kDeg, 30.0 * kDeg);
            // (mid-spin the nose is not on the flight path: hold the bike level)
            const double want_pitch = (spin_yaw ? 0.0 : path) + 5.0 * kDeg;
            const double k = 30.0, c = 9.0;                 // ~5.5 rad/s, slightly under-damped
            const double a_pitch = clampd(k * (want_pitch - pitch) - c * pitch_rate, -40.0, 40.0);
            const double a_roll = clampd(-k * lean - c * lean_rate, -40.0, 40.0);
            // (v3) and point the bike down its flight path again (after a whip
            // or a flat spin), by the shorter way round
            double a_yaw = 0;
            if (vh > 3.0 && up.y > 0.3 && spin_yaw_w < 1.0) {
                const double err = std::atan2(dot(v, right_h), dot(v, head));   // + = path is to the right of the nose
                a_yaw = clampd(-(0.6 * k * err) - c * om.y, -40.0, 40.0) * (1.0 - spin_yaw_w);      // yaw right = -Y
            }
            const Vec3 alpha_b = qrot_inv(q, right * a_pitch + head * a_roll + Y * a_yaw);
            T += qrot(q, mul(d.I, alpha_b)) * hold;
        }
    }

    // ---- integrate chassis --------------------------------------------------
    const Vec3 acc = F * (1.0 / d.M);
    acc_f += ((F - hop_leg) * (1.0 / d.M) - acc_f) * std::min(1.0, dt / 0.02);
    cs.lin_vel = v + acc * dt;
    {
        const Vec3 wb = qrot_inv(q, om);
        const Vec3 tb = qrot_inv(q, T);
        const Vec3 Iw_ = mul(d.I, wb);
        const Vec3 wdot = mul(d.Iinv, tb - cross(wb, Iw_));
        Vec3 wb_new = wb + wdot * dt;
        // Tuck: holding the crouch in the air pulls the rider in, which lowers
        // the pitch and yaw inertia; angular momentum is kept, so the rotation
        // speeds up (and slows again when the rider opens up).
        {
            const bool in_air = !w[0].grounded && !w[1].grounded;
            const double tuck_tgt = in_air && !crashed ? in.crouch * (1.0 - kFeetOffCrouch * in.feet_off) : 0.0;
            const double tuck_new = tuck + (tuck_tgt - tuck) * std::min(1.0, dt * kTuckRate);
            if (in_air) {
                wb_new.x *= (1.0 - kTuckPitch * tuck) / (1.0 - kTuckPitch * tuck_new);
                wb_new.y *= (1.0 - kTuckYaw * tuck) / (1.0 - kTuckYaw * tuck_new);
            }
            tuck = tuck_new;
        }
        cs.ang_vel = qrot(q, wb_new) + kick_w;
    }
    cs.pos = cs.pos + cs.lin_vel * dt;
    cs.rot = qintegrate(q, cs.ang_vel, dt);

    // ---- powertrain state, flight bookkeeping -------------------------------
    powertrain_integrate(s.power, pt, pt_out, speed, cfg.ambient_temp, dt);
    landing_impact *= 1.0 - std::min(1.0, dt / 0.6);
    tel.airborne = airborne;
    tel.air_time = airborne ? unloaded_time : 0.0;
    tel.ground_time = ground_time;

    // ---- crash detection ----------------------------------------------------
    // A loop-out can throw the bike clear of the ground before it passes
    // vertical, so remember recent grounded wheelies (a back-flip off a jump
    // never sets this and is not a crash while airborne).
    // (measured from the ground under the rear wheel: riding up a steep
    // take-off is not a wheelie)
    {
        double wheelie_pitch = pitch;
        if (w[1].grounded) {
            const Vec3& gn = tel.wheel[1].contact_normal;
            wheelie_pitch -= clampd(std::atan2(-dot(gn, head), std::max(gn.y, 0.2)), 0.0, 75.0 * kDeg);
        }
        if (w[1].grounded && wheelie_pitch > 45.0 * kDeg) since_wheelie = 0; else since_wheelie += dt;
    }
    if (cfg.crash_detection && !crashed) {
        CrashReason r = CrashReason::None;
        if (pitch > kCrashLoop && since_wheelie < 1.5) {
            r = CrashReason::LoopOut;
        } else if (any_contact || tail_contact) {
            if (std::fabs(lean) > kCrashLean) {
                const double vlat = dot(v, right_h);
                r = (lean * vlat > 0 && std::fabs(vlat) > 1.5) ? CrashReason::HighSide : CrashReason::LowSide;
            } else if (pitch > kCrashLoop || (tail_strike && pitch > 50.0 * kDeg)) {
                r = CrashReason::LoopOut;
            } else if (pitch < kCrashEndo) {
                r = CrashReason::Endo;
            } else if (top_contact || body_closing > kImpactSpeed || impact_speed > 14.0) {
                r = CrashReason::Impact;
            }
        }
        // Lying on the ground with no wheel on it (the host's chassis shapes
        // carry the bike, the wheel planes are parallel to the ground so their
        // rays find nothing): past the crash angles, close to the ground and
        // not in free fall for kDownedTime.
        if (r == CrashReason::None && !any_contact && !tail_contact &&
            (std::fabs(lean) > kCrashLean || pitch > kCrashLoop || pitch < kCrashEndo || up.y < 0.2)) {
            GroundHit gh;
            const double reach = std::max(geo.com_height, 0.3) * 1.05 + 0.10;
            const bool near = ground.raycast(cs.pos, Y * -1.0, reach, gh);
            // (the host's contact forces are not in `acc`: judge by the vertical speed it hands back)
            if (near && std::fabs(v.y) < kDownedVy) downed_time += dt; else downed_time = 0;
            if (downed_time > kDownedTime) {
                if (std::fabs(lean) > kCrashLean) {
                    const double vlat = dot(v, right_h);
                    r = (lean * vlat > 0 && std::fabs(vlat) > 1.5) ? CrashReason::HighSide : CrashReason::LowSide;
                } else r = pitch > 0 ? CrashReason::LoopOut : CrashReason::Endo;
            }
        } else {
            downed_time = 0;
        }
        if (r == CrashReason::None && bail_pending) r = CrashReason::TrickBail;
        if (r != CrashReason::None) { crashed = true; reason = r; ++crash_count; }
    }
    bail_pending = false;
    tel.landing_count = landing_count;
    tel.bottom_out_count = bottom_out_count;
    tel.crash_count = crash_count;
    tel.kerb_strike_count = kerb_strike_count;
    tel.kerb_contact = kerb_any;
    tel.rider_english = eng;
    tel.tuck = tuck;
    tel.lift_control = lift_cut;
    tel.hop_count = hop_count;
    tel.manual_pull = pull_torque;
    tel.lean_target = lean_target;
    tel.lean_limit = lean_limit;
    tel.lean_ease = lean_ease;
}

// ============================================================================
BikeSim::BikeSim(const BikeSpec& spec, const SimConfig& cfg) : impl_(new Impl) {
    impl_->spec = spec;
    impl_->cfg = cfg;
    impl_->derive();
    impl_->reset_state();
}
BikeSim::~BikeSim() { delete impl_; }

void BikeSim::reset(const ChassisState& chassis) {
    impl_->derive();
    impl_->reset_state();
    Impl& m = *impl_;
    m.tel.speed = length(chassis.lin_vel);
    const Vec3 right = qrot(chassis.rot, {1, 0, 0}), up = qrot(chassis.rot, {0, 1, 0}), fwd = qrot(chassis.rot, {0, 0, -1});
    const Vec3 cb[2] = {m.d.piv_b + m.d.ef_b * m.spec.geo.fork_offset, m.d.rc_b};
    for (int i = 0; i < 2; ++i)
        m.tel.wheel[i].center = chassis.pos + right * cb[i].x + up * cb[i].y - fwd * cb[i].z;
}

void BikeSim::advance(double dt, int substeps, const BikeInput& input,
                      const IGroundQuery& ground, ChassisState& chassis) {
    Impl& m = *impl_;
    if (!(dt > 0)) return;
    if (substeps < 1) substeps = 1;
    const double h = dt / substeps;
    const Vec3 v0 = chassis.lin_vel;
    chassis.rot = qnormalized(chassis.rot);
    for (int i = 0; i < substeps; ++i) m.substep(h, input, ground, chassis);

    // ---- telemetry ----------------------------------------------------------
    BikeTelemetry& t = m.tel;
    const Vec3 Y{0, 1, 0};
    const Vec3 right = qrot(chassis.rot, {1, 0, 0});
    const Vec3 up = qrot(chassis.rot, {0, 1, 0});
    const Vec3 fwd = qrot(chassis.rot, {0, 0, -1});
    Vec3 head = cross(Y, right);
    {
        double l = length(head);
        head = l > 1e-3 ? head * (1.0 / l) : normalized(Vec3{fwd.x, 0, fwd.z}, {0, 0, -1});
    }
    const Vec3 right_h = cross(head, Y);
    const double cos_lean = std::sqrt(right.x * right.x + right.z * right.z);
    t.speed = length(chassis.lin_vel);
    t.forward_speed = dot(chassis.lin_vel, head);
    t.lean_angle = std::atan2(-right.y, cos_lean);
    t.pitch_angle = std::atan2(fwd.y * cos_lean, up.y);
    t.steer_angle = m.steer;
    t.yaw_rate = -chassis.ang_vel.y;
    const double vlat = dot(chassis.lin_vel, right_h);
    t.drift_angle = t.speed > 1.0 ? std::atan2(vlat, std::fabs(t.forward_speed)) : 0.0;
    const Vec3 acc = (chassis.lin_vel - v0) * (1.0 / dt);
    t.accel_long = dot(acc, head);
    t.accel_lat = dot(acc, right_h);
    t.landing_impact = m.landing_impact;
    const PowertrainOut& po = m.pt_out;
    t.motor_rpm = std::fabs(m.w[1].spin) * m.spec.power.gear_ratio * 60.0 / (2.0 * kPi);
    t.motor_torque = po.motor_torque;
    t.wheel_torque = po.wheel_torque;
    t.power_kw = po.power_w * 1e-3;
    t.battery_voltage = m.pt.v_batt;
    t.battery_current = po.battery_current;
    t.phase_current = po.phase_current;
    t.soc = m.pt.soc;
    t.motor_temp = m.pt.motor_temp;
    t.motor_temp_norm = clampd((m.pt.motor_temp - m.cfg.ambient_temp) /
                               std::max(m.spec.power.motor_temp_limit - m.cfg.ambient_temp, 1.0), 0.0, 1.0);
    t.ctrl_temp = m.pt.ctrl_temp;
    t.ctrl_temp_norm = clampd((m.pt.ctrl_temp - m.cfg.ambient_temp) /
                              std::max(m.spec.power.ctrl_temp_limit - m.cfg.ambient_temp, 1.0), 0.0, 1.0);
    t.thermal_derate = thermal_derate(m.spec.power, m.pt);
    t.power_map = input.power_map;
    t.regen_level = std::clamp(input.regen_level, 0, 3);
    t.rider_offset = m.rider_off;
    t.crashed = m.crashed;
    t.crash_reason = m.reason;
}

const BikeTelemetry& BikeSim::telemetry() const { return impl_->tel; }
const BikeSpec& BikeSim::spec() const { return impl_->spec; }
void BikeSim::set_spec(const BikeSpec& spec) {
    impl_->spec = spec;
    impl_->derive();
}
double BikeSim::steer_angle() const { return impl_->steer; }
double BikeSim::wheel_rotation(int i) const { return impl_->w[i == 0 ? 0 : 1].rot; }
void BikeSim::clear_crash() {
    impl_->crashed = false;
    impl_->reason = CrashReason::None;
    impl_->bail_pending = false;
    impl_->tel.crashed = false;
    impl_->tel.crash_reason = CrashReason::None;
}
void BikeSim::force_crash(CrashReason reason) {
    Impl& m = *impl_;
    if (m.crashed) return;
    m.crashed = true;
    m.reason = reason == CrashReason::None ? CrashReason::Forced : reason;
    ++m.crash_count;
    m.bail_pending = false;
    m.tel.crashed = true;
    m.tel.crash_reason = m.reason;
    m.tel.crash_count = m.crash_count;
}
void BikeSim::set_state_of_charge(double soc) {
    impl_->pt.soc = std::isfinite(soc) ? clampd(soc, 0.0, 1.0) : impl_->pt.soc;
    impl_->pt.v_batt = pack_open_circuit_voltage(impl_->spec.power, impl_->pt.soc);
    impl_->tel.soc = impl_->pt.soc;
    impl_->tel.battery_voltage = impl_->pt.v_batt;
}
double BikeSim::total_mass() const { return impl_->d.M; }
Vec3 BikeSim::inertia_diagonal() const { return impl_->d.I; }

}  // namespace ebike
