// BikeSpec <-> Dictionary for the garage / tuning UI.
//
// Layout (all values float unless noted):
//   { name: String, bike_mass,
//     geo: {...GeometrySpec},
//     front_susp / rear_susp:   {...SuspensionSpec},
//     front_wheel / rear_wheel: {...WheelSpec, tire: int (TireType)},
//     power: {...PowertrainSpec, drive: int (DriveType)},
//     rider: {...RiderSpec}, assist: {...AssistSpec} }
// Field names are exactly the C++ member names in ebike/api.hpp.
//
// To expose a field added to api.hpp, add one line to the matching visit()
// in spec_dict.cpp — reading and writing both come from that single list.
#pragma once
#include <ebike/api.hpp>
#include <godot_cpp/variant/dictionary.hpp>

namespace ebike_gd {

godot::Dictionary spec_to_dict(const ebike::BikeSpec &spec);

// Partial dictionaries are fine: missing sections/fields keep their current
// value in `spec`. Unknown keys are ignored. `name` is not handled here
// (BikeSpec::name is a borrowed const char*; the caller owns the storage).
void spec_from_dict(const godot::Dictionary &dict, ebike::BikeSpec &spec);

}  // namespace ebike_gd
