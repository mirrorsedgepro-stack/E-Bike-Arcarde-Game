#include "powertrain.hpp"

#include <algorithm>
#include <cmath>

#include "math.hpp"

namespace ebike {

PowerMapParams power_map_params(PowerMap m) {
    const double d = 3.14159265358979323846 / 180.0;
    switch (m) {
    case PowerMap::Eco:    return {0.35, 0.60, 1.6, 1.0, 4 * d, 12 * d, 16 * d, 38 * d};
    case PowerMap::Street: return {0.60, 0.75, 1.3, 1.0, 6 * d, 20 * d, 24 * d, 52 * d};
    case PowerMap::Race:   return {0.85, 0.90, 1.1, 1.0, 26 * d, 54 * d, 200 * d, 220 * d};
    case PowerMap::Full:
    default:               return {1.00, 1.00, 1.0, 0.0, 0, 0, 0, 0};
    }
}

double pack_open_circuit_voltage(const PowertrainSpec& s, double soc) {
    soc = clampd(soc, 0.0, 1.0);
    // ~4.2 V/cell full, ~3.7 nominal near 50 %, knee towards empty.
    double f = 0.84 + 0.30 * soc - 0.06 * std::exp(-soc / 0.06);
    return s.pack_voltage_nominal * f;
}

double motor_kt(const PowertrainSpec& s) {
    return 60.0 / (2.0 * 3.14159265358979323846 * std::max(s.motor_kv, 1e-3));
}

double thermal_derate(const PowertrainSpec& s, const PowertrainState& st) {
    double m = clampd((s.motor_temp_limit - st.motor_temp) /
                      std::max(s.motor_temp_limit - s.motor_temp_derate_start, 1.0), 0.0, 1.0);
    double c = clampd((s.ctrl_temp_limit - st.ctrl_temp) / 15.0, 0.0, 1.0);
    return std::min(m, c);
}

PowertrainOut powertrain_eval(const PowertrainSpec& s, const PowertrainState& st,
                              double throttle, PowerMap map, int regen_level,
                              double wheel_spin, double wheel_radius, double regen_scale) {
    return powertrain_eval_params(s, st, throttle, power_map_params(map), regen_level, wheel_spin, wheel_radius, regen_scale);
}

PowertrainOut powertrain_eval_params(const PowertrainSpec& s, const PowertrainState& st,
                                     double throttle, const PowerMapParams& mp, int regen_level,
                                     double wheel_spin, double wheel_radius, double regen_scale) {
    PowertrainOut o;
    const double kt = motor_kt(s);
    const double g = s.gear_ratio;
    const double R = std::max(s.motor_resistance + s.ctrl_resistance, 1e-4);
    const double wm = wheel_spin * g;
    const double E = kt * wm;                       // back-EMF, signed
    const double voc = pack_open_circuit_voltage(s, st.soc);
    const double V = st.v_batt > 1.0 ? st.v_batt : voc;
    const double derate = thermal_derate(s, st);
    o.derate = derate;
    o.voltage = V;
    throttle = clampd(throttle, 0.0, 1.0);
    regen_level = std::clamp(regen_level, 0, 3);

    double I = 0;          // phase current, + = motoring
    double dI_dE = 0;
    {
        // the throttle opening past which the power / voltage limit, not the
        // twist grip, sets the torque (1 = the whole travel is live)
        const double i_max = s.phase_amps_max * mp.phase_frac * derate;
        const double i_lim = std::min((V - E) / R, (-E + std::sqrt(E * E + 4.0 * R * V * s.battery_amps_max * mp.power_frac * derate)) / (2.0 * R));
        o.torque_full_scale = kt * i_max * g * s.efficiency;
        o.sat_throttle = i_max > 1e-6 && i_lim < i_max
                       ? 0.02 + 0.98 * std::pow(clampd(i_lim / i_max, 0.0, 1.0), 1.0 / std::max(mp.curve, 0.1)) : 1.0;
    }
    if (throttle > 0.02 && st.soc > 0.0) {
        const double thr = std::pow((throttle - 0.02) / 0.98, mp.curve);
        const double i_cmd = thr * s.phase_amps_max * mp.phase_frac * derate;
        const double i_head = (V - E) / R;          // voltage headroom
        const double p_max = V * s.battery_amps_max * mp.power_frac * derate;
        const double disc = std::sqrt(E * E + 4.0 * R * p_max);
        const double i_pow = (-E + disc) / (2.0 * R);   // battery-current (power) limit
        I = i_cmd;
        if (i_pow < I) { I = i_pow; dI_dE = (-1.0 + E / disc) / (2.0 * R); }
        if (i_head < I) { I = i_head; dI_dE = -1.0 / R; }
        if (I < 0) { I = 0; dI_dE = 0; }
        o.motor_torque = kt * I;
        o.wheel_torque = o.motor_torque * g * s.efficiency;
        o.dtorque_dspin = kt * dI_dE * kt * g * g * s.efficiency;
        o.power_w = E * I + I * I * R;
    } else if (regen_level > 0 && wm > 0 && regen_scale > 0) {
        // a full pack cannot take charge: taper to nothing by 98 % SoC
        const double accept = clampd(regen_scale, 0.0, 1.0) * (1.0 - smoothstep(0.95, 0.98, st.soc));
        const double lvl = regen_level / 3.0 * accept;
        const double fade = smoothstep(1.0, 3.0, std::fabs(wheel_spin) * wheel_radius);
        const double i_batt_lim = s.regen_amps_max * lvl;
        // generator: E*I - I^2*R = V*i_batt  ->  smallest root
        double disc = E * E - 4.0 * R * V * i_batt_lim;
        double i_gen = disc > 0 ? (E - std::sqrt(disc)) / (2.0 * R) : E / (2.0 * R);
        double i_ph = std::min(i_gen, 0.45 * s.phase_amps_max * lvl) * fade * derate;
        if (!(accept > 0)) i_ph = 0;
        if (i_ph < 0) i_ph = 0;
        I = -i_ph;
        o.motor_torque = kt * I;
        o.wheel_torque = o.motor_torque * g;
        o.power_w = E * I + I * I * R;              // negative: into the pack
        if (o.power_w > 0) o.power_w = 0;
    }
    o.phase_current = std::fabs(I);
    o.battery_current = o.power_w / std::max(V, 1.0);
    return o;
}

void powertrain_integrate(const PowertrainSpec& s, PowertrainState& st,
                          const PowertrainOut& out, double speed,
                          double ambient, double dt) {
    const double voc = pack_open_circuit_voltage(s, st.soc);
    // terminal voltage follows the load with a short lag (keeps the algebraic
    // loop V <-> I stable and deterministic)
    const double v_target = std::max(voc - out.battery_current * s.pack_resistance, 0.5 * voc);
    if (st.v_batt < 1.0) st.v_batt = voc;
    st.v_batt += (v_target - st.v_batt) * std::min(1.0, dt / 0.02);
    st.soc = clampd(st.soc - out.battery_current * dt / (3600.0 * std::max(s.pack_capacity_ah, 1e-3)), 0.0, 1.0);

    const double i2 = out.phase_current * out.phase_current;
    const double air = 1.0 + 0.04 * std::fabs(speed);           // airflow helps cooling
    // copper resistance rises ~0.39 %/K
    const double r_hot = s.motor_resistance * (1.0 + 0.0039 * std::max(0.0, st.motor_temp - 25.0));
    const double qm = i2 * r_hot - s.motor_cooling * air * (st.motor_temp - ambient);
    st.motor_temp += dt * qm / std::max(s.motor_thermal_mass, 1.0);
    const double qc = i2 * s.ctrl_resistance - s.ctrl_cooling * air * (st.ctrl_temp - ambient);
    st.ctrl_temp += dt * qc / std::max(s.ctrl_thermal_mass, 1.0);
}

}  // namespace ebike
