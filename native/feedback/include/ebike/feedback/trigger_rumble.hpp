// ebike/feedback/trigger_rumble.hpp — Xbox impulse-trigger backend interface.
//
// Godot exposes body rumble (Input.start_joy_vibration) but NOT the Xbox
// One/Series impulse-trigger motors. ITriggerRumbleBackend is the seam for
// that: the default build ships only the null backend; an experimental SDL3
// backend is compiled with -DEBIKE_FEEDBACK_SDL3=ON.
#pragma once
#include <memory>

#include <ebike/feedback/haptics.hpp>

namespace ebike::feedback {

class ITriggerRumbleBackend {
public:
    virtual ~ITriggerRumbleBackend() = default;
    virtual const char* name() const = 0;
    // True when a gamepad with impulse triggers is currently usable.
    virtual bool available() const = 0;
    // Housekeeping (hot-plug). Call ~1-2 Hz or every frame; must not block.
    virtual void poll() = 0;
    // left/right 0..1 (LT = front lock-up, RT = wheelspin). duration_ms is a
    // safety timeout: re-send every tick, the motors stop by themselves if the
    // game stalls. Returns false if nothing was sent.
    virtual bool rumble_triggers(float left, float right, unsigned duration_ms) = 0;
    // Optional body rumble through the same backend (default path is Godot).
    virtual bool rumble_body(float low, float high, unsigned duration_ms) = 0;
    virtual void stop() = 0;

    // Convenience: push the Xbox view of a frame (triggers only by default).
    bool submit(const HapticsFrame& f, bool include_body = false, unsigned duration_ms = 100) {
        const XboxRumble x = to_xbox(f);
        bool ok = rumble_triggers(x.left_trigger, x.right_trigger, duration_ms);
        if (include_body) ok = rumble_body(x.low, x.high, duration_ms) && ok;
        return ok;
    }
};

// Does nothing, always "unavailable". Safe default.
class NullTriggerRumbleBackend final : public ITriggerRumbleBackend {
public:
    const char* name() const override { return "null"; }
    bool available() const override { return false; }
    void poll() override {}
    bool rumble_triggers(float, float, unsigned) override { return false; }
    bool rumble_body(float, float, unsigned) override { return false; }
    void stop() override {}
};

// True when the library was built with -DEBIKE_FEEDBACK_SDL3=ON.
bool sdl3_trigger_backend_compiled();
// EXPERIMENTAL. Returns nullptr unless built with EBIKE_FEEDBACK_SDL3=ON and
// SDL's gamepad subsystem initialises. See sdl3_trigger_rumble.cpp for caveats.
std::unique_ptr<ITriggerRumbleBackend> make_sdl3_trigger_backend();

}  // namespace ebike::feedback
