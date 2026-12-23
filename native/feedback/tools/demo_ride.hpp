// Scripted 12 s ride used by ebike_audio_demo and the tests. Purely synthetic
// telemetry (no physics core): accelerate on asphalt, wheelspin on gravel,
// hard braking with a short front lock, a jump, a hard landing, regen coast.
#pragma once
#include <algorithm>
#include <cmath>

#include <ebike/api.hpp>

namespace ebike::feedback::demo {

inline constexpr double kRideSeconds = 12.0;

inline double lerp(double a, double b, double t) { return a + (b - a) * std::clamp(t, 0.0, 1.0); }

// Fills telemetry + input for time `t` (seconds). Stateless.
inline void ride(double t, BikeTelemetry& tel, BikeInput& in) {
    tel = BikeTelemetry{};
    in = BikeInput{};
    double v = 0, throttle = 0, fbrake = 0, slip_r = 0.02, slip_f = 0.0, torque = 0;
    Surface surf = Surface::DryAsphalt;
    bool airborne = false;

    if (t < 0.4) {                         // standing still
    } else if (t < 3.0) {                  // 1) accelerate on asphalt
        const double u = (t - 0.4) / 2.6;
        v = 14.0 * u;
        throttle = 0.8;
        torque = 48 - 14 * u;
        slip_r = 0.05;
    } else if (t < 5.5) {                  // 2) gravel, full throttle, wheelspin
        const double u = (t - 3.0) / 2.5;
        v = lerp(14.0, 17.0, u);
        throttle = 1.0;
        torque = 55;
        surf = Surface::Gravel;
        slip_r = 0.35 + 0.25 * std::sin(u * 9.0);
    } else if (t < 7.6) {                  // 3) hard braking back on asphalt
        const double u = (t - 5.5) / 2.1;
        v = lerp(17.0, 3.0, u);
        fbrake = 0.9;
        torque = -6;                        // regen
        slip_r = -0.06;
        slip_f = (t > 6.4 && t < 6.75) ? -0.8 : -0.10;
    } else if (t < 8.5) {                  // 4) drive at the ramp
        const double u = (t - 7.6) / 0.9;
        v = lerp(3.0, 11.0, u);
        throttle = 0.9;
        torque = 50;
        surf = Surface::Hardpack;
        slip_r = 0.08;
    } else if (t < 9.3) {                  // 5) airborne
        v = 11.0;
        airborne = true;
        throttle = 0.2;
        torque = 4;
        surf = Surface::Hardpack;
    } else {                               // 6) landing, then regen coast to a stop
        const double u = (t - 9.3) / 2.5;
        v = lerp(10.5, 0.0, u);
        torque = v > 0.3 ? -8 : 0;
        surf = Surface::Hardpack;
        slip_r = -0.03;
    }

    const double wheel_rpm = v / 0.34 * 60.0 / 6.283185307179586;
    const double rear_rpm = wheel_rpm * (1.0 + std::max(slip_r, 0.0)) * (airborne ? 1.3 : 1.0);
    tel.speed = tel.forward_speed = v;
    tel.motor_rpm = rear_rpm * 7.6;
    tel.motor_torque = torque;
    tel.wheel_torque = torque * 7.6;
    tel.power_kw = torque * tel.motor_rpm * 6.283185307179586 / 60.0 / 1000.0;
    tel.airborne = airborne;
    tel.air_time = airborne ? t - 8.5 : 0.0;
    tel.landing_impact = t >= 9.3 ? 5.5 * std::exp(-(t - 9.3) / 0.25) : 0.0;
    for (int i = 0; i < 2; ++i) {
        WheelTelemetry& w = tel.wheel[i];
        w.grounded = !airborne;
        w.surface = surf;
        w.load = airborne ? 0.0 : 660.0;
        w.spin = (i == 1 ? rear_rpm : wheel_rpm) * 6.283185307179586 / 60.0;
        w.grip_usage = 0.3;
    }
    tel.wheel[0].slip_ratio = slip_f;
    tel.wheel[0].locked = slip_f < -0.5;
    tel.wheel[0].grip_usage = fbrake > 0 ? 0.9 : 0.3;
    tel.wheel[1].slip_ratio = slip_r;
    tel.wheel[1].grip_usage = slip_r > 0.2 ? 1.0 : 0.4;
    // landing: big compression spike, rear bottoms out briefly
    if (t >= 9.3 && t < 9.36) {
        tel.wheel[1].susp_velocity = 3.5;
        tel.wheel[0].susp_velocity = 2.5;
        tel.wheel[1].bottomed = true;
        tel.wheel[1].bottom_out_force = 4000;
        tel.wheel[0].load = tel.wheel[1].load = 2200;
    }
    in.throttle = throttle;
    in.front_brake = fbrake;
}

}  // namespace ebike::feedback::demo
