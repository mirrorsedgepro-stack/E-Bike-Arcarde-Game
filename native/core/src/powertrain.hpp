// Electric powertrain model (battery sag, controller limits, motor, thermal).
#pragma once
#include "ebike/api.hpp"

namespace ebike {

struct PowertrainState {
    double soc = 1.0;
    double v_batt = 0.0;       // sagged terminal voltage (lagged one sub-step)
    double motor_temp = 25.0;
    double ctrl_temp = 25.0;
};

struct PowertrainOut {
    double wheel_torque = 0;   // N m at the rear wheel (- = regen)
    double sat_throttle = 1;   // throttle past which the power / voltage limit sets the torque
    double torque_full_scale = 0; // N m at the wheel the map's whole phase current would give
    double dtorque_dspin = 0;  // d(wheel_torque)/d(wheel spin), <= 0
    double motor_torque = 0;   // N m at the shaft
    double phase_current = 0;  // A (magnitude)
    double battery_current = 0;// A (- = charging)
    double voltage = 0;        // V sagged
    double power_w = 0;        // electrical W (- = regen)
    double derate = 1;
};

// lift_*: front-lift (wheelie / launch) control window in rad of pitch above
// the ground, lo = torque starts to fade, hi = no torque; *_ask = the same
// with the rider leaning fully back. lift = 0 disables it (Full map).
struct PowerMapParams {
    double power_frac, phase_frac, curve;
    double lift = 0, lift_lo = 0, lift_hi = 0, lift_lo_ask = 0, lift_hi_ask = 0;
};
PowerMapParams power_map_params(PowerMap m);

double pack_open_circuit_voltage(const PowertrainSpec& s, double soc);
double motor_kt(const PowertrainSpec& s);
double thermal_derate(const PowertrainSpec& s, const PowertrainState& st);

// Pure function of the current state; does not modify `st`.
// regen_scale (0..1) gates regenerative braking (0 while the driven wheel is
// in the air); regen also tapers to zero between 95 % and 98 % SoC.
PowertrainOut powertrain_eval(const PowertrainSpec& s, const PowertrainState& st,
                              double throttle, PowerMap map, int regen_level,
                              double wheel_spin, double wheel_radius,
                              double regen_scale = 1.0);

// The same with the map given as parameters (the sim blends power_frac,
// phase_frac and curve over a moment when the rider switches maps).
PowertrainOut powertrain_eval_params(const PowertrainSpec& s, const PowertrainState& st,
                                     double throttle, const PowerMapParams& mp, int regen_level,
                                     double wheel_spin, double wheel_radius,
                                     double regen_scale = 1.0);

// Integrate SoC, sag and temperatures using the currents of `out`.
void powertrain_integrate(const PowertrainSpec& s, PowertrainState& st,
                          const PowertrainOut& out, double speed,
                          double ambient, double dt);

}  // namespace ebike
