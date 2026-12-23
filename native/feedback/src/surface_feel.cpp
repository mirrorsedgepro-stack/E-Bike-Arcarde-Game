#include <ebike/feedback/surface_feel.hpp>

namespace ebike::feedback {

SurfaceFeelTable default_surface_feel() {
    SurfaceFeelTable t{};
    auto set = [&t](Surface s, SurfaceFeel f) { t.s[static_cast<int>(s)] = f; };
    //                      gain  low   high  chat  sfreq thrum | roll  freq    q    gran  hiss  squeal
    set(Surface::DryAsphalt, {0.10f, 0.15f, 0.85f, 0.25f, 6.0f, 0.00f, 0.50f, 650.f, 0.8f, 0.00f, 0.05f, 1.00f});
    set(Surface::WetAsphalt, {0.08f, 0.15f, 0.85f, 0.20f, 6.0f, 0.00f, 0.45f, 800.f, 0.7f, 0.00f, 0.75f, 0.30f});
    // painted lines / metal grates: steady, buzzy, almost no randomness
    set(Surface::PaintMetal, {0.55f, 0.10f, 1.00f, 0.05f, 22.0f, 0.60f, 0.55f, 1500.f, 2.5f, 0.00f, 0.10f, 0.60f});
    set(Surface::PumpTarmac, {0.05f, 0.10f, 0.90f, 0.10f, 5.0f, 0.00f, 0.35f, 900.f, 1.0f, 0.00f, 0.03f, 0.90f});
    set(Surface::Hardpack,   {0.30f, 0.40f, 0.70f, 0.45f, 3.0f, 0.00f, 0.60f, 420.f, 0.7f, 0.15f, 0.10f, 0.10f});
    // gravel: strong irregular chatter, mostly high motor
    set(Surface::Gravel,     {0.75f, 0.35f, 1.00f, 0.90f, 9.0f, 0.00f, 0.70f, 1100.f, 0.6f, 1.00f, 0.15f, 0.00f});
    // mud: smooth and heavy -> low motor, little modulation
    set(Surface::Mud,        {0.45f, 1.00f, 0.10f, 0.15f, 1.2f, 0.00f, 0.55f, 220.f, 0.6f, 0.10f, 0.20f, 0.00f});
    set(Surface::Sand,       {0.35f, 0.80f, 0.30f, 0.20f, 2.0f, 0.00f, 0.60f, 1800.f, 0.4f, 0.05f, 0.80f, 0.00f});
    set(Surface::Grass,      {0.30f, 0.55f, 0.45f, 0.50f, 2.5f, 0.00f, 0.40f, 500.f, 0.5f, 0.05f, 0.30f, 0.00f});
    // wood: plank-gap thrum on the low motor
    set(Surface::Wood,       {0.40f, 0.90f, 0.35f, 0.10f, 7.0f, 1.00f, 0.60f, 300.f, 1.8f, 0.00f, 0.02f, 0.35f});
    return t;
}

}  // namespace ebike::feedback
