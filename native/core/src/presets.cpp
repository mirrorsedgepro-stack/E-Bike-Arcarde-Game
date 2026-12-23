// Four bike tiers. Class-style names only; numbers are representative of each
// class, not of any specific product.
#include <cmath>

#include "ebike/api.hpp"

namespace ebike {

namespace {
// Place the tail scrape point so that it touches flat ground when the bike is
// pitched `scrape_deg` nose-up about the rear contact. `behind_axle` is the
// horizontal distance of the point behind the rear axle (static pose).
// tail_y is the height above the ground, tail_z the distance behind the CoM.
void place_tail(BikeSpec& s, double behind_axle, double scrape_deg) {
    const double th = scrape_deg * 3.14159265358979323846 / 180.0;
    const double R = s.wheel[1].radius;
    const double up = (behind_axle * std::sin(th) - R) / std::cos(th);
    s.geo.tail_x = 0.0;
    s.geo.tail_y = R + up;
    s.geo.tail_z = s.geo.wheelbase * (1.0 - s.geo.com_rear_bias) + behind_axle;
}
}  // namespace

BikeSpec make_preset(BikePreset p) {
    BikeSpec s;
    switch (p) {
    // ------------------------------------------------------------------ T1 --
    case BikePreset::DiyHub1000W: {
        s.name = "diy_hub_1000w";
        s.bike_mass = 32;
        s.geo.wheelbase = 1.16;
        s.geo.head_angle_deg = 67.0;
        s.geo.fork_offset = 0.045;
        s.geo.com_height = 0.95;
        s.geo.com_rear_bias = 0.60;
        s.geo.steer_inertia = 0.12;
        s.geo.steer_damping = 0.8;
        s.geo.steer_limit_deg = 50.0;
        s.geo.fork_flex = 0.7;
        s.geo.drag_area = 0.60;
        // short, soft, underdamped fork
        s.susp[0] = {0.12, 8000, 0.0, 0.010, 260, 380, 180000, 0.012};
        // hardtail: tyre carcass + frame flex only
        s.susp[1] = {0.03, 60000, 0.0, 0.0, 700, 900, 400000, 0.008};
        s.wheel[0] = {0.36, 2.6, 0.17, 95000, 220, TireType::DualSport, 0.058, 140, 120, 0.40, 240};   // small rotors, organic pads
        s.wheel[1] = {0.36, 11.5, 0.30, 95000, 220, TireType::DualSport, 0.058, 110, 110, 0.35, 240};   // (hub motor shrouds the rotor)
        PowertrainSpec& pt = s.power;
        pt.drive = DriveType::RearHub;
        pt.pack_voltage_nominal = 48;
        pt.pack_capacity_ah = 20;
        pt.pack_resistance = 0.10;
        pt.battery_amps_max = 30;
        pt.phase_amps_max = 80;
        pt.motor_kv = 7.4;
        pt.motor_resistance = 0.13;
        pt.gear_ratio = 1.0;
        pt.efficiency = 0.98;
        pt.regen_amps_max = 12;
        pt.motor_thermal_mass = 2200;
        pt.motor_cooling = 5.5;
        pt.motor_temp_limit = 130;
        pt.motor_temp_derate_start = 100;
        pt.ctrl_thermal_mass = 350;
        pt.ctrl_cooling = 3.5;
        pt.ctrl_resistance = 0.012;
        pt.ctrl_temp_limit = 85;
        s.rider = {78, 0.25, 0.35, 0.18, 0.16, 9.0};
        place_tail(s, 0.46, 80.0);
        break;
    }
    // ------------------------------------------------------------------ T2 --
    case BikePreset::LightEmoto6kW: {
        s.name = "light_emoto_6kw";
        s.bike_mass = 57;
        s.geo.wheelbase = 1.26;
        s.geo.head_angle_deg = 64.0;
        s.geo.fork_offset = 0.040;
        s.geo.com_height = 0.70;
        s.geo.com_rear_bias = 0.55;
        s.geo.steer_inertia = 0.22;
        s.geo.steer_damping = 1.5;
        s.geo.steer_limit_deg = 42.0;
        s.geo.fork_flex = 0.25;
        s.geo.drag_area = 0.55;
        s.susp[0] = {0.20, 7000, 0.05, 0.012, 500, 900, 250000, 0.015};
        s.susp[1] = {0.20, 10000, 0.30, 0.010, 700, 1200, 250000, 0.015};
        s.wheel[0] = {0.325, 6.0, 0.30, 150000, 350, TireType::Knobby, 0.070, 400, 380, 0.80, 340};
        s.wheel[1] = {0.325, 7.5, 0.35, 150000, 350, TireType::Knobby, 0.075, 250, 300, 0.75, 340};
        PowertrainSpec& pt = s.power;
        pt.drive = DriveType::MidDrive;
        pt.pack_voltage_nominal = 60;
        pt.pack_capacity_ah = 38;
        pt.pack_resistance = 0.045;
        pt.battery_amps_max = 110;
        pt.phase_amps_max = 300;
        pt.motor_kv = 76;
        pt.motor_resistance = 0.012;
        pt.gear_ratio = 7.6;
        pt.efficiency = 0.90;
        pt.regen_amps_max = 30;
        pt.motor_thermal_mass = 4500;
        pt.motor_cooling = 14;
        pt.motor_temp_limit = 120;
        pt.motor_temp_derate_start = 95;
        pt.ctrl_thermal_mass = 900;
        pt.ctrl_cooling = 6;
        pt.ctrl_resistance = 0.004;
        pt.ctrl_temp_limit = 90;
        s.rider = {78, 0.22, 0.30, 0.16, 0.14, 9.0};
        place_tail(s, 0.42, 80.0);
        break;
    }
    // ------------------------------------------------------------------ T3 --
    case BikePreset::Emoto20kW: {
        s.name = "emoto_20kw";
        s.bike_mass = 88;
        s.geo.wheelbase = 1.32;
        s.geo.head_angle_deg = 63.5;
        s.geo.fork_offset = 0.035;
        s.geo.com_height = 0.72;
        s.geo.com_rear_bias = 0.54;
        s.geo.steer_inertia = 0.28;
        s.geo.steer_damping = 2.0;
        s.geo.steer_limit_deg = 42.0;
        s.geo.fork_flex = 0.12;
        s.geo.drag_area = 0.56;
        s.susp[0] = {0.22, 8500, 0.05, 0.012, 650, 1150, 260000, 0.018};
        s.susp[1] = {0.22, 12500, 0.40, 0.010, 900, 1500, 260000, 0.018};
        s.wheel[0] = {0.34, 8.0, 0.42, 170000, 400, TireType::DualSport, 0.080, 480, 520, 1.00, 400};
        s.wheel[1] = {0.34, 10.0, 0.50, 170000, 400, TireType::DualSport, 0.100, 300, 380, 0.90, 400};
        PowertrainSpec& pt = s.power;
        pt.drive = DriveType::MidDrive;
        pt.pack_voltage_nominal = 72;
        pt.pack_capacity_ah = 55;
        pt.pack_resistance = 0.022;
        pt.battery_amps_max = 280;
        pt.phase_amps_max = 550;
        pt.motor_kv = 66;
        pt.motor_resistance = 0.010;
        pt.gear_ratio = 6.2;
        pt.efficiency = 0.90;
        pt.regen_amps_max = 60;
        pt.motor_thermal_mass = 7000;
        pt.motor_cooling = 22;
        pt.motor_temp_limit = 130;
        pt.motor_temp_derate_start = 100;
        pt.ctrl_thermal_mass = 1500;
        pt.ctrl_cooling = 12;
        pt.ctrl_resistance = 0.0025;
        pt.ctrl_temp_limit = 95;
        s.rider = {78, 0.22, 0.30, 0.16, 0.15, 9.0};
        place_tail(s, 0.44, 80.0);
        break;
    }
    // ------------------------------------------------------------------ T4 --
    case BikePreset::Apex60kW:
    default: {
        s.name = "apex_60kw";
        s.bike_mass = 118;
        s.geo.wheelbase = 1.485;
        s.geo.head_angle_deg = 63.5;
        s.geo.fork_offset = 0.022;
        s.geo.com_height = 0.78;
        s.geo.com_rear_bias = 0.52;
        s.geo.steer_inertia = 0.32;
        s.geo.steer_damping = 2.5;
        s.geo.steer_limit_deg = 43.0;
        s.geo.fork_flex = 0.0;
        s.geo.drag_area = 0.60;
        // 310 mm travel, firm high-quality damping
        s.susp[0] = {0.31, 9200, 0.05, 0.005, 850, 1450, 300000, 0.020};
        s.susp[1] = {0.31, 9500, 0.60, 0.005, 1050, 1750, 300000, 0.020};
        s.wheel[0] = {0.35, 9.5, 0.55, 190000, 450, TireType::Knobby, 0.080, 600, 700, 1.20, 460};        // MX discs, sintered pads
        s.wheel[1] = {0.34, 11.5, 0.62, 190000, 450, TireType::Knobby, 0.110, 380, 480, 1.00, 460};
        PowertrainSpec& pt = s.power;
        pt.drive = DriveType::MidDrive;
        pt.pack_voltage_nominal = 360;
        pt.pack_capacity_ah = 18;        // ~6.5 kWh
        pt.pack_resistance = 0.09;
        pt.battery_amps_max = 160;       // ~60 kW
        pt.phase_amps_max = 290;         // ~940 N m at the rear wheel
        pt.motor_kv = 27.5;
        pt.motor_resistance = 0.025;
        pt.gear_ratio = 10.2;
        pt.efficiency = 0.93;
        pt.regen_amps_max = 40;
        pt.motor_thermal_mass = 12000;
        pt.motor_cooling = 45;
        pt.motor_temp_limit = 140;
        pt.motor_temp_derate_start = 110;
        pt.ctrl_thermal_mass = 2500;
        pt.ctrl_cooling = 30;
        pt.ctrl_resistance = 0.006;
        pt.ctrl_temp_limit = 95;
        s.rider = {78, 0.24, 0.32, 0.17, 0.16, 9.0};
        place_tail(s, 0.46, 80.0);
        break;
    }
    }
    return s;
}

}  // namespace ebike
