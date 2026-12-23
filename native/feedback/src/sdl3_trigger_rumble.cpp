// EXPERIMENTAL SDL3 impulse-trigger backend (only with -DEBIKE_FEEDBACK_SDL3=ON).
//
// CAVEAT — two SDL instances: Godot 4.5+ embeds its own copy of SDL3 as its
// joypad driver. Loading the system libSDL3 here creates a SECOND, independent
// SDL instance in the same process. Both may open the same controller:
//   * Via evdev (kernel xpad / xone / xpadneo) this is mostly harmless for
//     input, but force-feedback effects from two clients are mixed/overridden
//     by the kernel driver, and trigger rumble over evdev is only available
//     where the driver exposes it (xpadneo / xone map it to FF_RUMBLE
//     extensions; plain xpad does not) — SDL then reports no
//     SDL_PROP_GAMEPAD_CAP_TRIGGER_RUMBLE_BOOLEAN and this backend stays
//     unavailable.
//   * Via SDL's HIDAPI drivers (Xbox One/Series over USB/Bluetooth through
//     hidraw/libusb) both SDL instances would write output reports to the same
//     hidraw node and can fight over rumble state / init sequences. To reduce
//     that we never call SDL_Init(SDL_INIT_VIDEO) and never read input here,
//     but contention on rumble packets is NOT solved.
// Treat this as a research backend; the shipping default is Godot's
// Input.start_joy_vibration for body rumble and no impulse triggers.
// Unverified on hardware (no controller on the build machine).
#include <ebike/feedback/trigger_rumble.hpp>

#ifdef EBIKE_FEEDBACK_SDL3
#include <SDL3/SDL.h>

#include <algorithm>
#include <cmath>

namespace ebike::feedback {
namespace {

Uint16 to_u16(float v) {
    if (!(v > 0.f)) return 0;
    if (v > 1.f) v = 1.f;
    return static_cast<Uint16>(std::lround(v * 65535.f));
}

class Sdl3TriggerBackend final : public ITriggerRumbleBackend {
public:
    Sdl3TriggerBackend() {
        // Do not let this SDL instance install signal handlers.
        SDL_SetHint(SDL_HINT_NO_SIGNAL_HANDLERS, "1");
        SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "1");
        ok_ = SDL_InitSubSystem(SDL_INIT_GAMEPAD);
        if (ok_) scan();
    }
    ~Sdl3TriggerBackend() override {
        stop();
        if (pad_) SDL_CloseGamepad(pad_);
        if (ok_) SDL_QuitSubSystem(SDL_INIT_GAMEPAD);
    }
    bool initialised() const { return ok_; }

    const char* name() const override { return "sdl3"; }
    bool available() const override { return pad_ != nullptr && has_trigger_rumble_; }

    void poll() override {
        if (!ok_) return;
        SDL_UpdateGamepads();
        if (pad_ && !SDL_GamepadConnected(pad_)) {
            SDL_CloseGamepad(pad_);
            pad_ = nullptr;
            has_trigger_rumble_ = false;
        }
        if (!pad_) scan();
    }

    bool rumble_triggers(float left, float right, unsigned duration_ms) override {
        if (!available()) return false;
        return SDL_RumbleGamepadTriggers(pad_, to_u16(left), to_u16(right), duration_ms);
    }
    bool rumble_body(float low, float high, unsigned duration_ms) override {
        if (!pad_) return false;
        return SDL_RumbleGamepad(pad_, to_u16(low), to_u16(high), duration_ms);
    }
    void stop() override {
        if (!pad_) return;
        if (has_trigger_rumble_) SDL_RumbleGamepadTriggers(pad_, 0, 0, 0);
        SDL_RumbleGamepad(pad_, 0, 0, 0);
    }

private:
    void scan() {
        int count = 0;
        SDL_JoystickID* ids = SDL_GetGamepads(&count);
        if (!ids) return;
        // Prefer the first pad that advertises trigger rumble.
        for (int i = 0; i < count && !pad_; ++i) {
            SDL_Gamepad* g = SDL_OpenGamepad(ids[i]);
            if (!g) continue;
            const bool trig = SDL_GetBooleanProperty(SDL_GetGamepadProperties(g),
                                                     SDL_PROP_GAMEPAD_CAP_TRIGGER_RUMBLE_BOOLEAN, false);
            if (trig) { pad_ = g; has_trigger_rumble_ = true; }
            else      SDL_CloseGamepad(g);
        }
        SDL_free(ids);
    }

    bool         ok_ = false;
    SDL_Gamepad* pad_ = nullptr;
    bool         has_trigger_rumble_ = false;
};

}  // namespace

bool sdl3_trigger_backend_compiled() { return true; }

std::unique_ptr<ITriggerRumbleBackend> make_sdl3_trigger_backend() {
    auto b = std::make_unique<Sdl3TriggerBackend>();
    if (!b->initialised()) return nullptr;
    return b;
}

}  // namespace ebike::feedback

#else  // !EBIKE_FEEDBACK_SDL3

namespace ebike::feedback {
bool sdl3_trigger_backend_compiled() { return false; }
std::unique_ptr<ITriggerRumbleBackend> make_sdl3_trigger_backend() { return nullptr; }
}  // namespace ebike::feedback

#endif
