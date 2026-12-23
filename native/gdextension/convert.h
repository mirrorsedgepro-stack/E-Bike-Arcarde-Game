// ebike <-> Godot math conversions. Both sides use right=+X, up=+Y, fwd=-Z.
#pragma once
#include <ebike/api.hpp>
#include <godot_cpp/variant/quaternion.hpp>
#include <godot_cpp/variant/vector3.hpp>

namespace ebike_gd {

inline godot::Vector3 to_gd(const ebike::Vec3 &v) {
    return godot::Vector3(static_cast<godot::real_t>(v.x), static_cast<godot::real_t>(v.y),
            static_cast<godot::real_t>(v.z));
}
inline ebike::Vec3 to_eb(const godot::Vector3 &v) {
    return ebike::Vec3{ v.x, v.y, v.z };
}
inline godot::Quaternion to_gd(const ebike::Quat &q) {
    return godot::Quaternion(static_cast<godot::real_t>(q.x), static_cast<godot::real_t>(q.y),
            static_cast<godot::real_t>(q.z), static_cast<godot::real_t>(q.w));
}
inline ebike::Quat to_eb(const godot::Quaternion &q) {
    return ebike::Quat{ q.x, q.y, q.z, q.w };
}

}  // namespace ebike_gd
