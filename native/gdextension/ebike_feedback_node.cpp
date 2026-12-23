// EBikeFeedback — Godot node that turns bike telemetry into controller haptics
// and procedural audio, using the engine-independent ebike_feedback library.
//
//   physics tick : telemetry -> HapticsMixer -> DualSense (hidraw) or, when no
//                  DualSense is open, dual-motor rumble through Godot's Input.
//                  telemetry -> AudioSynth::set_state (lock-free hand-off).
//   frame        : AudioSynth::render -> AudioStreamGenerator playback, which
//                  reaches PipeWire through Godot's audio driver.
//
// Add one as a child of the scene; it finds the bike via group "player_bike".
#ifdef EBIKE_HAS_FEEDBACK

#include "ebike_body_3d.h"
#include "ebike_registry.h"

#include <ebike/feedback/audio_synth.hpp>
#include <ebike/feedback/dualsense.hpp>
#include <ebike/feedback/haptics.hpp>

#include <godot_cpp/classes/audio_server.hpp>
#include <godot_cpp/classes/audio_stream.hpp>
#include <godot_cpp/classes/audio_stream_generator.hpp>
#include <godot_cpp/classes/audio_stream_generator_playback.hpp>
#include <godot_cpp/classes/audio_stream_player.hpp>
#include <godot_cpp/classes/engine.hpp>
#include <godot_cpp/classes/input.hpp>
#include <godot_cpp/classes/node.hpp>
#include <godot_cpp/classes/scene_tree.hpp>
#include <godot_cpp/variant/packed_vector2_array.hpp>

#include <algorithm>
#include <vector>

using namespace godot;
namespace fb = ebike::feedback;

class EBikeFeedback : public Node {
    GDCLASS(EBikeFeedback, Node)

public:
    void set_haptics_enabled(bool p_on) {
        haptics_enabled_ = p_on;
        if (!p_on) {
            silence_haptics();
        }
    }
    bool get_haptics_enabled() const { return haptics_enabled_; }
    void set_audio_enabled(bool p_on) { audio_enabled_ = p_on; }
    bool get_audio_enabled() const { return audio_enabled_; }
    void set_use_dualsense_hid(bool p_on) {
        use_dualsense_hid_ = p_on;
        if (!p_on) {
            dualsense_.close();
        }
    }
    bool get_use_dualsense_hid() const { return use_dualsense_hid_; }
    void set_joypad_device(int p_dev) { joypad_device_ = p_dev; }
    int get_joypad_device() const { return joypad_device_; }
    void set_volume(double p_v) {
        volume_ = p_v;
        synth_.set_master_gain(static_cast<float>(p_v));
    }
    double get_volume() const { return volume_; }
    bool is_dualsense_active() const { return dualsense_.is_open(); }
    // Options menu. rumble_gain scales every motor; road_gain scales only the
    // continuous layers (surface texture and motor hum). The default road
    // gain is 0: the pad moves for events, not for the whole ride.
    void set_rumble_gain(double p_v) { rumble_gain_ = std::clamp(p_v, 0.0, 1.0); apply_gains(); if (rumble_gain_ <= 0.0) silence_haptics(); }
    double get_rumble_gain() const { return rumble_gain_; }
    void set_road_gain(double p_v) { road_gain_ = std::clamp(p_v, 0.0, 1.0); apply_gains(); }
    double get_road_gain() const { return road_gain_; }
    // Game-side haptic events (see HapticsMixer::pulse / set_grind).
    void pulse(double p_low, double p_high, double p_seconds) {
        mixer_.pulse(static_cast<float>(p_low), static_cast<float>(p_high), p_seconds);
    }
    void set_grind(double p_level, double p_roughness) {
        mixer_.set_grind(static_cast<float>(p_level), static_cast<float>(p_roughness));
    }
    Vector2 get_rumble() const { return Vector2(mixer_.frame().low_rumble, mixer_.frame().high_rumble); }

    void _ready() override {
        if (Engine::get_singleton()->is_editor_hint()) {
            set_process(false);
            set_physics_process(false);
            return;
        }
        mix_rate_ = static_cast<int>(AudioServer::get_singleton()->get_mix_rate());
        Ref<AudioStreamGenerator> gen;
        gen.instantiate();
        gen->set_mix_rate(mix_rate_);
        gen->set_buffer_length(0.06);
        player_ = memnew(AudioStreamPlayer);
        player_->set_stream(gen);
        add_child(player_);
        player_->play();
        scratch_.reserve(8192);
    }

    void _physics_process(double p_delta) override {
        EBikeBody3D *bike = find_bike();
        const ebike::BikeSim *sim = bike ? bike->native_sim() : nullptr;
        if (!sim) {
            silence_haptics();
            return;
        }
        if (sim != configured_for_) {  // new bike / preset rebuilt
            base_cfg_ = fb::HapticsConfig::from_spec(sim->spec());
            apply_gains();
            mixer_.reset();
            synth_.set_config(fb::SynthConfig::from_spec(sim->spec()));
            configured_for_ = sim;
        }
        const ebike::BikeTelemetry &tel = sim->telemetry();
        const ebike::BikeInput &in = bike->native_input();
        if (audio_enabled_) {
            synth_.set_state(tel, in);
        }
        if (!haptics_enabled_ || rumble_gain_ <= 0.0) {
            return;
        }
        const fb::HapticsFrame &frame = mixer_.update(tel, in, p_delta);

        // Device discovery does a little sysfs/ioctl work, so only every ~3 s.
        retry_timer_ -= p_delta;
        if (retry_timer_ <= 0.0) {
            retry_timer_ = 3.0;
            if (use_dualsense_hid_ && !dualsense_.is_open()) {
                dualsense_.open_first();
            }
            have_joypad_ = !Input::get_singleton()->get_connected_joypads().is_empty();
        }
        if (dualsense_.is_open()) {
            // The hidraw writer owns motors AND triggers; do not also rumble
            // through Godot or the two paths fight over the same bytes.
            dualsense_.submit(frame);
        } else if (have_joypad_) {
            const fb::XboxRumble x = fb::to_xbox(frame);
            Input::get_singleton()->start_joy_vibration(joypad_device_, x.high, x.low, 0.1);
        }
        haptics_live_ = true;
    }

    void _process(double) override {
        if (!player_ || !audio_enabled_) {
            return;
        }
        Ref<AudioStreamGeneratorPlayback> pb = player_->get_stream_playback();
        if (pb.is_null()) {
            return;
        }
        const int frames = std::min<int>(pb->get_frames_available(), 4096);
        if (frames <= 0) {
            return;
        }
        scratch_.resize(static_cast<size_t>(frames) * 2);
        synth_.render(scratch_.data(), frames, mix_rate_);
        push_.resize(frames);
        Vector2 *dst = push_.ptrw();
        for (int i = 0; i < frames; ++i) {
            dst[i] = Vector2(scratch_[2 * i], scratch_[2 * i + 1]);
        }
        pb->push_buffer(push_);
    }

    void _notification(int p_what) {
        // Never leave triggers stiff or motors spinning while paused / on exit.
        if (p_what == NOTIFICATION_PAUSED || p_what == NOTIFICATION_EXIT_TREE) {
            silence_haptics();
            if (p_what == NOTIFICATION_EXIT_TREE) {
                dualsense_.close();
                if (player_) {  // drop the generator so it is not leaked at quit
                    player_->stop();
                    player_->set_stream(Ref<AudioStream>());
                }
            }
        }
    }

protected:
    static void _bind_methods() {
        ClassDB::bind_method(D_METHOD("set_haptics_enabled", "enabled"), &EBikeFeedback::set_haptics_enabled);
        ClassDB::bind_method(D_METHOD("get_haptics_enabled"), &EBikeFeedback::get_haptics_enabled);
        ClassDB::bind_method(D_METHOD("set_audio_enabled", "enabled"), &EBikeFeedback::set_audio_enabled);
        ClassDB::bind_method(D_METHOD("get_audio_enabled"), &EBikeFeedback::get_audio_enabled);
        ClassDB::bind_method(D_METHOD("set_use_dualsense_hid", "enabled"), &EBikeFeedback::set_use_dualsense_hid);
        ClassDB::bind_method(D_METHOD("get_use_dualsense_hid"), &EBikeFeedback::get_use_dualsense_hid);
        ClassDB::bind_method(D_METHOD("set_joypad_device", "device"), &EBikeFeedback::set_joypad_device);
        ClassDB::bind_method(D_METHOD("get_joypad_device"), &EBikeFeedback::get_joypad_device);
        ClassDB::bind_method(D_METHOD("set_volume", "volume"), &EBikeFeedback::set_volume);
        ClassDB::bind_method(D_METHOD("get_volume"), &EBikeFeedback::get_volume);
        ClassDB::bind_method(D_METHOD("set_rumble_gain", "gain"), &EBikeFeedback::set_rumble_gain);
        ClassDB::bind_method(D_METHOD("get_rumble_gain"), &EBikeFeedback::get_rumble_gain);
        ClassDB::bind_method(D_METHOD("set_road_gain", "gain"), &EBikeFeedback::set_road_gain);
        ClassDB::bind_method(D_METHOD("get_road_gain"), &EBikeFeedback::get_road_gain);
        ClassDB::bind_method(D_METHOD("is_dualsense_active"), &EBikeFeedback::is_dualsense_active);
        ClassDB::bind_method(D_METHOD("pulse", "low", "high", "seconds"), &EBikeFeedback::pulse);
        ClassDB::bind_method(D_METHOD("set_grind", "level", "roughness"), &EBikeFeedback::set_grind);
        ClassDB::bind_method(D_METHOD("get_rumble"), &EBikeFeedback::get_rumble);
        ADD_PROPERTY(PropertyInfo(Variant::BOOL, "haptics_enabled"), "set_haptics_enabled", "get_haptics_enabled");
        ADD_PROPERTY(PropertyInfo(Variant::BOOL, "audio_enabled"), "set_audio_enabled", "get_audio_enabled");
        ADD_PROPERTY(PropertyInfo(Variant::BOOL, "use_dualsense_hid"), "set_use_dualsense_hid", "get_use_dualsense_hid");
        ADD_PROPERTY(PropertyInfo(Variant::INT, "joypad_device"), "set_joypad_device", "get_joypad_device");
        ADD_PROPERTY(PropertyInfo(Variant::FLOAT, "volume", PROPERTY_HINT_RANGE, "0,2,0.01"), "set_volume", "get_volume");
    }

private:
    EBikeBody3D *find_bike() {
        SceneTree *tree = get_tree();
        return tree ? Object::cast_to<EBikeBody3D>(tree->get_first_node_in_group(group_)) : nullptr;
    }

    void apply_gains() {
        fb::HapticsConfig c = base_cfg_;
        c.rumble_gain = static_cast<float>(rumble_gain_);
        c.texture_gain = static_cast<float>(road_gain_);
        c.hum_gain = static_cast<float>(road_gain_);
        c.ambient_floor = 0.04f;
        mixer_.set_config(c);
    }

    void silence_haptics() {
        if (!haptics_live_) {
            return;
        }
        haptics_live_ = false;
        mixer_.reset();
        if (dualsense_.is_open()) {
            dualsense_.submit(fb::HapticsFrame{});
        } else if (have_joypad_) {
            Input::get_singleton()->stop_joy_vibration(joypad_device_);
        }
    }

    fb::HapticsMixer mixer_;
    fb::HapticsConfig base_cfg_;
    double rumble_gain_ = 0.6;
    double road_gain_ = 0.0;
    fb::AudioSynth synth_;
    fb::DualSenseDevice dualsense_;
    const ebike::BikeSim *configured_for_ = nullptr;
    AudioStreamPlayer *player_ = nullptr;
    std::vector<float> scratch_;
    PackedVector2Array push_;
    StringName group_ = StringName("player_bike");
    int mix_rate_ = 48000;
    int joypad_device_ = 0;
    double volume_ = 1.0;
    double retry_timer_ = 0.0;
    bool haptics_enabled_ = true;
    bool audio_enabled_ = true;
    bool use_dualsense_hid_ = true;
    bool have_joypad_ = false;
    bool haptics_live_ = false;
};

EBIKE_REGISTER_CLASS(EBikeFeedback)

#endif  // EBIKE_HAS_FEEDBACK
