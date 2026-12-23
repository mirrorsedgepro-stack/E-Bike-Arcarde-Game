// ebike/feedback/surface_feel.hpp — per-surface FEEL table used by haptics + audio.
//
// The physics core owns ebike::SurfaceParams (surface_params()). This library
// must build and test without linking the core, so it carries its own small
// table describing how each surface *feels and sounds*. The integrator may
// overwrite haptic_gain / roughness from the core table at start-up:
//
//     auto feel = ebike::feedback::default_surface_feel();
//     for (int i = 0; i < int(Surface::Count); ++i) {
//         feel.s[i].haptic_gain = float(ebike::surface_params(Surface(i)).haptic_gain);
//     }
//     mixer.set_surface_feel(feel);  synth.set_surface_feel(feel);
#pragma once
#include <ebike/api.hpp>

namespace ebike::feedback {

struct SurfaceFeel {
    // ---- haptics
    float haptic_gain;    // 0..1 base texture strength (mirrors SurfaceParams::haptic_gain)
    float low_mix;        // share of texture sent to the heavy (low) motor
    float high_mix;       // share of texture sent to the light (high) motor
    float chatter;        // 0..1 random amplitude modulation depth (gravel = high)
    float spatial_freq;   // 1/m: how fast the modulation pattern moves with distance
    float thrum;          // 0..1 periodic low-frequency component (wood planks, grate bars)
    // ---- audio
    float roll_gain;      // tyre roll noise level
    float roll_freq;      // Hz band centre at ~10 m/s
    float roll_q;         // band-pass Q
    float granular;       // 0..1 gravel-crunch grain bursts
    float hiss;           // 0..1 broadband high hiss (wet spray, sand)
    float squeal;         // 0..1 how readily the tyre squeals/scrubs (hard surfaces)
};

struct SurfaceFeelTable {
    SurfaceFeel s[static_cast<int>(Surface::Count)];
    const SurfaceFeel& operator[](Surface x) const {
        int i = static_cast<int>(x);
        if (i < 0 || i >= static_cast<int>(Surface::Count)) i = 0;
        return s[i];
    }
};

SurfaceFeelTable default_surface_feel();

}  // namespace ebike::feedback
