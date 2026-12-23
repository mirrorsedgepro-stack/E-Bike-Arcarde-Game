#include "ground_query.h"

#include "convert.h"

#include <godot_cpp/classes/node3d.hpp>
#include <godot_cpp/core/object.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/typed_array.hpp>

#include <algorithm>
#include <cmath>

using namespace godot;

namespace ebike_gd {

static const char *const SURFACE_SHORT_NAMES[static_cast<int>(ebike::Surface::Count)] = {
    "dry_asphalt", "wet_asphalt", "paint_metal", "pump_tarmac", "hardpack",
    "gravel", "mud", "sand", "grass", "wood",
};

const char *GodotGroundQuery::surface_short_name(ebike::Surface s) {
    const int i = static_cast<int>(s);
    return (i >= 0 && i < static_cast<int>(ebike::Surface::Count)) ? SURFACE_SHORT_NAMES[i] : "unknown";
}

ebike::Surface GodotGroundQuery::surface_from_name(const String &name) {
    const String n = name.to_lower();
    for (int i = 0; i < static_cast<int>(ebike::Surface::Count); i++) {
        if (n == SURFACE_SHORT_NAMES[i]) {
            return static_cast<ebike::Surface>(i);
        }
    }
    return ebike::Surface::Count;
}

GodotGroundQuery::GodotGroundQuery() :
        key_position_(String("position")),
        key_normal_(String("normal")),
        key_collider_id_(String("collider_id")),
        meta_surface_("surface"),
        meta_surface_grid_("surface_grid"),
        meta_surface_grid_extent_("surface_grid_extent") {
    params_.instantiate();
    params_->set_collision_mask(mask_);
    params_->set_collide_with_areas(false);
    params_->set_collide_with_bodies(true);
    // A ray whose origin is already below the surface (wheel centre pushed
    // into a convex collider) must report a hit at distance 0, not fall through.
    params_->set_hit_from_inside(true);
}

void GodotGroundQuery::set_exclude(const RID &body) {
    TypedArray<RID> ex;
    ex.push_back(body);
    params_->set_exclude(ex);
}

void GodotGroundQuery::set_collision_mask(uint32_t mask) {
    mask_ = mask;
    params_->set_collision_mask(mask);
}

ebike::Surface GodotGroundQuery::resolve_surface(uint64_t collider_id, const Vector3 &hit_position) const {
    if (const HashMap<uint64_t, uint8_t>::Iterator it = surface_cache_.find(collider_id)) {
        if (it->value != kFromGrid) {
            return static_cast<ebike::Surface>(it->value);
        }
        // Per-hit lookup in the collider's surface grid (see ground_query.h).
        const HashMap<uint64_t, SurfaceGrid>::Iterator g = grid_cache_.find(collider_id);
        const Node3D *node = Object::cast_to<Node3D>(ObjectDB::get_instance(collider_id));
        if (!g || node == nullptr) {
            return default_surface_;
        }
        const SurfaceGrid &grid = g->value;
        const Vector3 local = hit_position - node->get_global_position();
        const float scale = static_cast<float>(grid.n) / grid.extent;
        const int ix = std::clamp(static_cast<int>(std::floor((local.x + grid.extent * 0.5f) * scale)), 0, grid.n - 1);
        const int iz = std::clamp(static_cast<int>(std::floor((local.z + grid.extent * 0.5f) * scale)), 0, grid.n - 1);
        const uint8_t raw = grid.cells.ptr()[iz * grid.n + ix];
        if (raw < static_cast<uint8_t>(ebike::Surface::Count)) {
            return static_cast<ebike::Surface>(raw);
        }
        return raw == 255 ? ebike::Surface::Mud : ebike::Surface::Grass;
    }
    ebike::Surface s = default_surface_;
    if (Object *obj = ObjectDB::get_instance(collider_id)) {
        if (obj->has_meta(meta_surface_grid_) && obj->has_meta(meta_surface_grid_extent_)) {
            const Variant cells = obj->get_meta(meta_surface_grid_);
            const float extent = obj->get_meta(meta_surface_grid_extent_);
            if (cells.get_type() == Variant::PACKED_BYTE_ARRAY && extent > 0.0f) {
                SurfaceGrid grid;
                grid.cells = cells;
                grid.extent = extent;
                grid.n = static_cast<int>(std::lround(std::sqrt(static_cast<double>(grid.cells.size()))));
                if (grid.n > 0 && static_cast<int64_t>(grid.n) * grid.n == grid.cells.size()) {
                    grid_cache_.insert(collider_id, grid);
                    surface_cache_.insert(collider_id, kFromGrid);
                    return resolve_surface(collider_id, hit_position);
                }
            }
        }
        if (obj->has_meta(meta_surface_)) {
            const Variant v = obj->get_meta(meta_surface_);
            if (v.get_type() == Variant::INT || v.get_type() == Variant::FLOAT) {
                const int64_t i = v;
                if (i >= 0 && i < static_cast<int64_t>(ebike::Surface::Count)) {
                    s = static_cast<ebike::Surface>(i);
                }
            } else if (v.get_type() == Variant::STRING || v.get_type() == Variant::STRING_NAME) {
                const ebike::Surface named = surface_from_name(v);
                if (named != ebike::Surface::Count) {
                    s = named;
                }
            }
        }
    }
    surface_cache_.insert(collider_id, static_cast<uint8_t>(s));
    return s;
}

bool GodotGroundQuery::raycast(const ebike::Vec3 &origin, const ebike::Vec3 &dir, double max_dist,
        ebike::GroundHit &out) const {
    if (space_ == nullptr) {
        return false;
    }
    rays_++;
    const Vector3 from = to_gd(origin);
    const Vector3 d = to_gd(dir);
    params_->set_from(from);
    params_->set_to(from + d * static_cast<real_t>(max_dist));

    // intersect_ray() hands back a Dictionary; that allocation is inherent to
    // the scripting-facing physics API and is the only one on this path.
    const Dictionary hit = space_->intersect_ray(params_);
    if (hit.is_empty()) {
        return false;
    }
    const Vector3 p = hit[key_position_];
    Vector3 n = hit[key_normal_];
    if (n.length_squared() < 0.25f) {
        n = -d;   // started inside a shape: Godot reports a zero normal
    }
    out.point = to_eb(p);
    out.normal = to_eb(n);
    out.distance = std::clamp(static_cast<double>((p - from).dot(d)), 0.0, max_dist);
    out.surface = resolve_surface(static_cast<uint64_t>(hit[key_collider_id_]), p);
    return true;
}

}  // namespace ebike_gd
