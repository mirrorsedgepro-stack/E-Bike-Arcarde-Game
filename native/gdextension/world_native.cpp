// EBikeWorldNative: capability probe + small world helpers for the open-world
// streaming code (game/world/**). No bike physics in here.
//
// GDScript checks `ClassDB.class_exists(&"EBikeWorldNative")` (and
// `EBikeWorldNative.has_feature(...)`) before it relies on something the
// library must provide, so a project running against an older libebike (or
// none: the headless ARM64 server pack before a rebuild) falls back to the
// pure-GDScript path by itself.
//
// Features:
//   "surface_grid"  GodotGroundQuery reads the collider metas `surface_grid` /
//                   `surface_grid_extent` (ground_query.h): per-hit terrain
//                   surfaces, used by TerrainCells.native_provider.
#include "ebike_registry.h"

#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/core/class_db.hpp>
#include <godot_cpp/variant/packed_string_array.hpp>
#include <godot_cpp/variant/string.hpp>

using namespace godot;

class EBikeWorldNative : public RefCounted {
    GDCLASS(EBikeWorldNative, RefCounted)

public:
    static PackedStringArray features() {
        PackedStringArray out;
        out.push_back("surface_grid");
        return out;
    }
    static bool has_feature(const String &p_name) { return features().has(p_name); }

protected:
    static void _bind_methods() {
        ClassDB::bind_static_method("EBikeWorldNative", D_METHOD("features"), &EBikeWorldNative::features);
        ClassDB::bind_static_method("EBikeWorldNative", D_METHOD("has_feature", "name"), &EBikeWorldNative::has_feature);
    }
};

EBIKE_REGISTER_CLASS(EBikeWorldNative)
