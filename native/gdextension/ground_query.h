// ebike::IGroundQuery backed by Godot (Jolt) ray casts.
//
// SURFACE SCHEME (the only one): the collider hit by the ray carries a
// metadata entry `surface`, either
//   * an int  — a value of ebike::Surface (EBikeBody3D.SURFACE_* in GDScript)
//   * a string — the short name: "dry_asphalt", "wet_asphalt", "paint_metal",
//     "pump_tarmac", "hardpack", "gravel", "mud", "sand", "grass", "wood".
// Colliders without the metadata resolve to `default_surface`.
//
// The lookup is cached per collider ObjectID, so the metadata is read once
// per collider, not once per ray. If a collider's `surface` meta is changed
// at runtime (e.g. rain turning dry asphalt wet), call clear_cache()
// (EBikeBody3D.clear_surface_cache()).
#pragma once
#include <ebike/api.hpp>

#include <godot_cpp/classes/physics_direct_space_state3d.hpp>
#include <godot_cpp/classes/physics_ray_query_parameters3d.hpp>
#include <godot_cpp/templates/hash_map.hpp>
#include <godot_cpp/variant/rid.hpp>
#include <godot_cpp/variant/variant.hpp>

namespace ebike_gd {

class GodotGroundQuery final : public ebike::IGroundQuery {
public:
    GodotGroundQuery();

    // Valid only for the duration of one _integrate_forces call.
    void begin(godot::PhysicsDirectSpaceState3D *space) const {
        space_ = space;
        rays_ = 0;
    }
    void end() const { space_ = nullptr; }

    void set_exclude(const godot::RID &body);
    void set_collision_mask(uint32_t mask);
    uint32_t get_collision_mask() const { return mask_; }
    void set_default_surface(ebike::Surface s) { default_surface_ = s; }
    ebike::Surface get_default_surface() const { return default_surface_; }
    void clear_cache() { surface_cache_.clear(); }
    int rays_cast() const { return rays_; }

    bool raycast(const ebike::Vec3 &origin, const ebike::Vec3 &dir, double max_dist,
            ebike::GroundHit &out) const override;

    // Short name <-> enum. Returns Surface::Count for unknown names.
    static ebike::Surface surface_from_name(const godot::String &name);
    static const char *surface_short_name(ebike::Surface s);

private:
    ebike::Surface resolve_surface(uint64_t collider_id) const;

    mutable godot::PhysicsDirectSpaceState3D *space_ = nullptr;
    mutable godot::Ref<godot::PhysicsRayQueryParameters3D> params_;
    mutable godot::HashMap<uint64_t, uint8_t> surface_cache_;
    mutable int rays_ = 0;
    uint32_t mask_ = 1;
    ebike::Surface default_surface_ = ebike::Surface::DryAsphalt;
    // Result-dictionary keys, built once.
    godot::Variant key_position_, key_normal_, key_collider_id_;
    godot::StringName meta_surface_;
};

}  // namespace ebike_gd
