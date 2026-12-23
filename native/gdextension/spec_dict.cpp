#include "spec_dict.h"

#include <godot_cpp/variant/string.hpp>
#include <godot_cpp/variant/variant.hpp>

using namespace godot;

namespace ebike_gd {
namespace {

#define F(m_field) v(#m_field, s.m_field)

template <class S, class V>
void visit_susp(S &s, V &v) {
    F(travel); F(spring_rate); F(progression); F(preload);
    F(damp_compression); F(damp_rebound); F(bump_stop_rate); F(bump_stop_len);
}
template <class S, class V>
void visit_wheel(S &s, V &v) {
    F(radius); F(unsprung_mass); F(spin_inertia); F(tire_stiffness);
    F(tire_damping); F(tire); F(tire_width); F(brake_torque_max);
    F(rotor_thermal_mass); F(rotor_cooling); F(brake_fade_temp);
}
template <class S, class V>
void visit_geo(S &s, V &v) {
    F(wheelbase); F(head_angle_deg); F(fork_offset); F(com_height);
    F(com_rear_bias); F(steer_inertia); F(steer_damping); F(steer_limit_deg);
    F(fork_flex); F(tail_x); F(tail_y); F(tail_z); F(drag_area); F(scrape_bar);
}
template <class S, class V>
void visit_power(S &s, V &v) {
    F(drive); F(pack_voltage_nominal); F(pack_capacity_ah); F(pack_resistance);
    F(battery_amps_max); F(phase_amps_max); F(motor_kv); F(motor_resistance);
    F(gear_ratio); F(efficiency); F(regen_amps_max); F(motor_thermal_mass);
    F(motor_cooling); F(motor_temp_limit); F(motor_temp_derate_start);
    F(ctrl_thermal_mass); F(ctrl_cooling); F(ctrl_resistance); F(ctrl_temp_limit);
}
template <class S, class V>
void visit_rider(S &s, V &v) {
    F(mass); F(shift_fore); F(shift_aft); F(shift_lat); F(shift_vert); F(agility);
}
template <class S, class V>
void visit_assist(S &s, V &v) {
    F(balance); F(low_speed_stability); F(max_lean_deg); F(wheelie_assist); F(air_control);
    F(grip_lean_margin); F(wheelie_control); F(air_stability); F(air_spin);
    F(hop_assist); F(manual_assist);
}

#undef F

// Tripwire: adding a field to one of these structs in api.hpp changes its size
// and fails here until the matching visit_*() above (and the count) is updated.
#define EBIKE_SPEC_SLOTS(m_struct, m_slots) \
    static_assert(sizeof(ebike::m_struct) == (m_slots) * sizeof(double), \
            #m_struct " changed in api.hpp: update its visit function in spec_dict.cpp")
EBIKE_SPEC_SLOTS(SuspensionSpec, 8);
EBIKE_SPEC_SLOTS(WheelSpec, 11);        // 10 doubles + TireType
EBIKE_SPEC_SLOTS(GeometrySpec, 14);
EBIKE_SPEC_SLOTS(PowertrainSpec, 19);   // DriveType + 18 doubles
EBIKE_SPEC_SLOTS(RiderSpec, 6);
EBIKE_SPEC_SLOTS(AssistSpec, 11);
#undef EBIKE_SPEC_SLOTS

struct Writer {
    Dictionary d;
    void operator()(const char *k, double x) { d[String(k)] = x; }
    void operator()(const char *k, ebike::TireType x) { d[String(k)] = static_cast<int>(x); }
    void operator()(const char *k, ebike::DriveType x) { d[String(k)] = static_cast<int>(x); }
};

struct Reader {
    const Dictionary &d;
    bool fetch(const char *k, Variant &out) const {
        const String key(k);
        if (!d.has(key)) {
            return false;
        }
        out = d[key];
        return out.get_type() == Variant::FLOAT || out.get_type() == Variant::INT;
    }
    void operator()(const char *k, double &x) const {
        Variant v;
        if (fetch(k, v)) {
            x = v;
        }
    }
    void operator()(const char *k, ebike::TireType &x) const {
        Variant v;
        if (fetch(k, v)) {
            const int64_t i = v;
            if (i >= 0 && i < static_cast<int64_t>(ebike::TireType::Count)) {
                x = static_cast<ebike::TireType>(i);
            }
        }
    }
    void operator()(const char *k, ebike::DriveType &x) const {
        Variant v;
        if (fetch(k, v)) {
            const int64_t i = v;
            x = (i == 0) ? ebike::DriveType::RearHub : ebike::DriveType::MidDrive;
        }
    }
};

template <class S, class Fn>
Dictionary write_section(const S &s, Fn visit) {
    Writer w;
    visit(s, w);
    return w.d;
}

template <class S, class Fn>
void read_section(const Dictionary &root, const char *section, S &s, Fn visit) {
    const String key(section);
    if (!root.has(key)) {
        return;
    }
    const Variant v = root[key];
    if (v.get_type() != Variant::DICTIONARY) {
        return;
    }
    const Dictionary d = v;
    Reader r{ d };
    visit(s, r);
}

}  // namespace

Dictionary spec_to_dict(const ebike::BikeSpec &spec) {
    Dictionary d;
    d["name"] = String(spec.name ? spec.name : "");
    d["bike_mass"] = spec.bike_mass;
    d["geo"] = write_section(spec.geo, [](auto &s, auto &v) { visit_geo(s, v); });
    d["front_susp"] = write_section(spec.susp[0], [](auto &s, auto &v) { visit_susp(s, v); });
    d["rear_susp"] = write_section(spec.susp[1], [](auto &s, auto &v) { visit_susp(s, v); });
    d["front_wheel"] = write_section(spec.wheel[0], [](auto &s, auto &v) { visit_wheel(s, v); });
    d["rear_wheel"] = write_section(spec.wheel[1], [](auto &s, auto &v) { visit_wheel(s, v); });
    d["power"] = write_section(spec.power, [](auto &s, auto &v) { visit_power(s, v); });
    d["rider"] = write_section(spec.rider, [](auto &s, auto &v) { visit_rider(s, v); });
    d["assist"] = write_section(spec.assist, [](auto &s, auto &v) { visit_assist(s, v); });
    return d;
}

void spec_from_dict(const Dictionary &dict, ebike::BikeSpec &spec) {
    Reader root{ dict };
    root("bike_mass", spec.bike_mass);
    read_section(dict, "geo", spec.geo, [](auto &s, auto &v) { visit_geo(s, v); });
    read_section(dict, "front_susp", spec.susp[0], [](auto &s, auto &v) { visit_susp(s, v); });
    read_section(dict, "rear_susp", spec.susp[1], [](auto &s, auto &v) { visit_susp(s, v); });
    read_section(dict, "front_wheel", spec.wheel[0], [](auto &s, auto &v) { visit_wheel(s, v); });
    read_section(dict, "rear_wheel", spec.wheel[1], [](auto &s, auto &v) { visit_wheel(s, v); });
    read_section(dict, "power", spec.power, [](auto &s, auto &v) { visit_power(s, v); });
    read_section(dict, "rider", spec.rider, [](auto &s, auto &v) { visit_rider(s, v); });
    read_section(dict, "assist", spec.assist, [](auto &s, auto &v) { visit_assist(s, v); });
}

}  // namespace ebike_gd
