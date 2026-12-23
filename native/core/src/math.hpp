// Internal math helpers for the ebike physics core (not part of the public API).
#pragma once
#include <cmath>

#include "ebike/api.hpp"

namespace ebike {

inline Vec3 operator+(const Vec3& a, const Vec3& b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
inline Vec3 operator-(const Vec3& a, const Vec3& b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
inline Vec3 operator-(const Vec3& a) { return {-a.x, -a.y, -a.z}; }
inline Vec3 operator*(const Vec3& a, double s) { return {a.x * s, a.y * s, a.z * s}; }
inline Vec3 operator*(double s, const Vec3& a) { return {a.x * s, a.y * s, a.z * s}; }
inline Vec3& operator+=(Vec3& a, const Vec3& b) { a.x += b.x; a.y += b.y; a.z += b.z; return a; }
inline Vec3& operator-=(Vec3& a, const Vec3& b) { a.x -= b.x; a.y -= b.y; a.z -= b.z; return a; }
inline double dot(const Vec3& a, const Vec3& b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
inline Vec3 cross(const Vec3& a, const Vec3& b) {
    return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x};
}
inline double length(const Vec3& a) { return std::sqrt(dot(a, a)); }
inline Vec3 normalized(const Vec3& a, const Vec3& fallback = {0, 1, 0}) {
    double l = length(a);
    return l > 1e-12 ? a * (1.0 / l) : fallback;
}
inline Vec3 mul(const Vec3& a, const Vec3& b) { return {a.x * b.x, a.y * b.y, a.z * b.z}; }

inline double clampd(double v, double lo, double hi) { return v < lo ? lo : (v > hi ? hi : v); }
inline double sgn(double v) { return v > 0 ? 1.0 : (v < 0 ? -1.0 : 0.0); }
inline double smoothstep(double e0, double e1, double x) {
    double t = clampd((x - e0) / (e1 - e0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}
inline double lerp(double a, double b, double t) { return a + (b - a) * t; }

inline Vec3 qrot(const Quat& q, const Vec3& v) {
    Vec3 u{q.x, q.y, q.z};
    Vec3 t = cross(u, v) * 2.0;
    return v + t * q.w + cross(u, t);
}
inline Vec3 qrot_inv(const Quat& q, const Vec3& v) {
    Quat c{-q.x, -q.y, -q.z, q.w};
    return qrot(c, v);
}
inline Quat qnormalized(const Quat& q) {
    double l = std::sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
    if (l < 1e-12) return {0, 0, 0, 1};
    double s = 1.0 / l;
    return {q.x * s, q.y * s, q.z * s, q.w * s};
}
// q <- q + 0.5*dt*(w (x) q), w in world frame.
inline Quat qintegrate(const Quat& q, const Vec3& w, double dt) {
    Quat d;
    d.x = 0.5 * dt * (w.x * q.w + w.y * q.z - w.z * q.y);
    d.y = 0.5 * dt * (w.y * q.w + w.z * q.x - w.x * q.z);
    d.z = 0.5 * dt * (w.z * q.w + w.x * q.y - w.y * q.x);
    d.w = 0.5 * dt * (-w.x * q.x - w.y * q.y - w.z * q.z);
    return qnormalized({q.x + d.x, q.y + d.y, q.z + d.z, q.w + d.w});
}
// Rodrigues rotation of v about unit axis k by angle a (right-handed).
inline Vec3 rot_axis(const Vec3& v, const Vec3& k, double a) {
    double c = std::cos(a), s = std::sin(a);
    return v * c + cross(k, v) * s + k * (dot(k, v) * (1.0 - c));
}
inline bool finite3(const Vec3& a) { return std::isfinite(a.x) && std::isfinite(a.y) && std::isfinite(a.z); }

}  // namespace ebike
