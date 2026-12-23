// ebike::IGroundQuery backed by Godot (Jolt) ray casts.
//
// SURFACE SCHEME (the only one): the collider hit by the ray carries a
// metadata entry `surface`, either
//   * an int  — a value of ebike::Surface (EBikeBody3D.SURFACE_* in GDScript)
//   * a string — the short name: "dry_asphalt", "wet_asphalt", "paint_metal",
//     "pump_tarmac", "hardpack", "gravel", "mud", "sand", "grass", "wood".
// Colliders without the metadata resolve to `default_surface`.
//
// PER-HIT SURFACE (terrain cells, game/world/terrain_cells.gd): a collider may
// also carry
//   * `surface_grid`        PackedByteArray, n x n raster values, row-major
//                           (z rows, x columns), 0..9 = ebike::Surface,
//                           255 = water (-> Mud), anything else -> Grass
//                           (the WorldData.surface_from_raw convention)
//   * `surface_grid_extent` float, metres covered by the grid, centred on the
//                           collider's global position (unrotated, unscaled)
// and then the surface is read from the grid cell under the hit point, per
// ray, with no script call. One height-field body can so carry any mix of
// surfaces (64 terrain bodies per chunk instead of ~200 masked ones).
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
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/rid.hpp>
#include <godot_cpp/variant/string_name.hpp>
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
    void clear_cache() {
        surface_cache_.clear();
        grid_cache_.clear();
    }
    int rays_cast() const { return rays_; }

    bool raycast(const ebike::Vec3 &origin, const ebike::Vec3 &dir, double max_dist,
            ebike::GroundHit &out) const override;

    // Short name <-> enum. Returns Surface::Count for unknown names.
    static ebike::Surface surface_from_name(const godot::String &name);
    static const char *surface_short_name(ebike::Surface s);

private:
    ebike::Surface resolve_surface(uint64_t collider_id, const godot::Vector3 &hit_position) const;

    struct SurfaceGrid {
        godot::PackedByteArray cells;
        int n = 0;
        float extent = 0.0f;
    };
    // surface_cache_ value of a collider whose surface comes from grid_cache_.
    static constexpr uint8_t kFromGrid = 0xFF;

    mutable godot::PhysicsDirectSpaceState3D *space_ = nullptr;
    mutable godot::Ref<godot::PhysicsRayQueryParameters3D> params_;
    mutable godot::HashMap<uint64_t, uint8_t> surface_cache_;
    mutable godot::HashMap<uint64_t, SurfaceGrid> grid_cache_;
    mutable int rays_ = 0;
    uint32_t mask_ = 1;
    ebike::Surface default_surface_ = ebike::Surface::DryAsphalt;
    // Result-dictionary keys, built once.
    godot::Variant key_position_, key_normal_, key_collider_id_;
    godot::StringName meta_surface_, meta_surface_grid_, meta_surface_grid_extent_;
};

}  // namespace ebike_gd
