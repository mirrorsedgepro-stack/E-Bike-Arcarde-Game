// Surface physics matrix: per-surface parameters and tyre-compound grip scaling.
#include "ebike/api.hpp"

namespace ebike {

namespace {
// name, mu_long, mu_lat, slide_ratio, stiffness, Crr, sinkage, sink_drag,
// roughness_amp, roughness_freq, roost, haptic_gain
const SurfaceParams kSurfaces[static_cast<int>(Surface::Count)] = {
    {"dry_asphalt", 1.10, 1.10, 0.85, 1.00, 0.012, 0.000, 0.0, 0.0006, 6.0, 0.02, 0.15},
    {"wet_asphalt", 0.75, 0.72, 0.75, 0.95, 0.014, 0.000, 0.0, 0.0006, 6.0, 0.25, 0.12},
    {"paint_metal", 0.42, 0.38, 0.65, 0.90, 0.010, 0.000, 0.0, 0.0002, 4.0, 0.05, 0.05},
    {"pump_tarmac", 1.00, 1.00, 0.88, 1.00, 0.010, 0.000, 0.0, 0.0002, 3.0, 0.00, 0.05},
    {"hardpack",    0.82, 0.80, 0.90, 0.75, 0.020, 0.004, 2.0, 0.0015, 2.5, 0.45, 0.35},
    {"gravel",      0.58, 0.55, 0.95, 0.50, 0.030, 0.012, 2.5, 0.0025, 5.0, 0.70, 0.60},
    {"mud",         0.40, 0.38, 0.97, 0.35, 0.045, 0.060, 2.5, 0.0040, 1.5, 0.90, 0.40},
    {"sand",        0.50, 0.45, 0.98, 0.30, 0.055, 0.070, 3.0, 0.0030, 1.2, 1.00, 0.30},
    {"grass",       0.50, 0.48, 0.85, 0.60, 0.035, 0.008, 2.5, 0.0030, 3.0, 0.30, 0.30},
    {"wood",        0.70, 0.70, 0.80, 0.95, 0.012, 0.000, 0.0, 0.0010, 5.0, 0.00, 0.20},
};

// [tire][surface] multiplier on mu.
const double kGrip[static_cast<int>(TireType::Count)][static_cast<int>(Surface::Count)] = {
    //             dry   wet   paint pump  hard  gravel mud   sand  grass wood
    /* Slick   */ {1.00, 0.90, 0.90, 1.00, 0.80, 0.70, 0.50, 0.60, 0.65, 1.00},
    /* Dual    */ {0.95, 0.98, 1.00, 0.95, 1.00, 0.95, 0.85, 0.85, 0.95, 0.97},
    /* Knobby  */ {0.88, 0.95, 0.95, 0.88, 1.12, 1.15, 1.25, 1.15, 1.20, 0.90},
};
}  // namespace

const SurfaceParams& surface_params(Surface s) {
    int i = static_cast<int>(s);
    if (i < 0 || i >= static_cast<int>(Surface::Count)) i = 0;
    return kSurfaces[i];
}

double tire_surface_grip(TireType t, Surface s) {
    int ti = static_cast<int>(t), si = static_cast<int>(s);
    if (ti < 0 || ti >= static_cast<int>(TireType::Count)) ti = 0;
    if (si < 0 || si >= static_cast<int>(Surface::Count)) si = 0;
    return kGrip[ti][si];
}

}  // namespace ebike
