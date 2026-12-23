// Pure DualSense report builders — no I/O. See dualsense.hpp for provenance.
#include <ebike/feedback/dualsense.hpp>

#include <algorithm>
#include <cmath>
#include <cstring>

namespace ebike::feedback {
namespace {

inline int   iclamp(int v, int lo, int hi) { return v < lo ? lo : (v > hi ? hi : v); }
inline float fclamp01(float v) { return !(v > 0.f) ? 0.f : (v < 1.f ? v : 1.f); }
inline uint8_t to_u8(float v01) { return static_cast<uint8_t>(std::lround(fclamp01(v01) * 255.f)); }

struct CrcTable {
    uint32_t t[256];
    constexpr CrcTable() : t{} {
        for (uint32_t i = 0; i < 256; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) c = (c & 1U) ? (0xEDB88320U ^ (c >> 1)) : (c >> 1);
            t[i] = c;
        }
    }
};
constexpr CrcTable kCrc{};

}  // namespace

// ------------------------------------------------------------------ CRC-32 --
uint32_t ds_crc32(const uint8_t* data, size_t len, uint32_t crc) {
    crc = ~crc;
    for (size_t i = 0; i < len; ++i) crc = kCrc.t[(crc ^ data[i]) & 0xFFU] ^ (crc >> 8);
    return ~crc;
}
uint32_t ds_crc32_seeded(uint8_t seed, const uint8_t* data, size_t len) {
    return ds_crc32(data, len, ds_crc32(&seed, 1));
}

// ---------------------------------------------------------- trigger blocks --
DsTriggerBlock ds_trigger_off() {
    DsTriggerBlock b{};
    b[0] = kDsTrigOff;
    return b;
}

DsTriggerBlock ds_trigger_feedback(int position, int strength) {
    if (strength <= 0) return ds_trigger_off();
    position = iclamp(position, 0, 9);
    strength = iclamp(strength, 1, 8);
    const uint32_t force = static_cast<uint32_t>(strength - 1) & 0x07U;
    uint32_t force_zones = 0;
    uint16_t active_zones = 0;
    for (int i = position; i < 10; ++i) {
        force_zones |= force << (3 * i);
        active_zones = static_cast<uint16_t>(active_zones | (1U << i));
    }
    DsTriggerBlock b{};
    b[0] = kDsTrigFeedback;
    b[1] = static_cast<uint8_t>(active_zones & 0xFF);
    b[2] = static_cast<uint8_t>(active_zones >> 8);
    b[3] = static_cast<uint8_t>(force_zones & 0xFF);
    b[4] = static_cast<uint8_t>((force_zones >> 8) & 0xFF);
    b[5] = static_cast<uint8_t>((force_zones >> 16) & 0xFF);
    b[6] = static_cast<uint8_t>((force_zones >> 24) & 0xFF);
    return b;
}

DsTriggerBlock ds_trigger_weapon(int start, int end, int strength) {
    if (strength <= 0) return ds_trigger_off();
    start = iclamp(start, 2, 7);
    end = iclamp(end, start + 1, 8);
    strength = iclamp(strength, 1, 8);
    const auto zones = static_cast<uint16_t>((1U << start) | (1U << end));
    DsTriggerBlock b{};
    b[0] = kDsTrigWeapon;
    b[1] = static_cast<uint8_t>(zones & 0xFF);
    b[2] = static_cast<uint8_t>(zones >> 8);
    b[3] = static_cast<uint8_t>(strength - 1);
    return b;
}

DsTriggerBlock ds_trigger_vibration(int position, int amplitude, int frequency_hz) {
    if (amplitude <= 0 || frequency_hz <= 0) return ds_trigger_off();
    position = iclamp(position, 0, 9);
    amplitude = iclamp(amplitude, 1, 8);
    frequency_hz = iclamp(frequency_hz, 1, 255);
    const uint32_t amp = static_cast<uint32_t>(amplitude - 1) & 0x07U;
    uint32_t amp_zones = 0;
    uint16_t active_zones = 0;
    for (int i = position; i < 10; ++i) {
        amp_zones |= amp << (3 * i);
        active_zones = static_cast<uint16_t>(active_zones | (1U << i));
    }
    DsTriggerBlock b{};
    b[0] = kDsTrigVibration;
    b[1] = static_cast<uint8_t>(active_zones & 0xFF);
    b[2] = static_cast<uint8_t>(active_zones >> 8);
    b[3] = static_cast<uint8_t>(amp_zones & 0xFF);
    b[4] = static_cast<uint8_t>((amp_zones >> 8) & 0xFF);
    b[5] = static_cast<uint8_t>((amp_zones >> 16) & 0xFF);
    b[6] = static_cast<uint8_t>((amp_zones >> 24) & 0xFF);
    b[9] = static_cast<uint8_t>(frequency_hz);
    return b;
}

DsTriggerBlock ds_trigger_simple_feedback(uint8_t position, uint8_t strength) {
    if (strength == 0) return ds_trigger_off();
    DsTriggerBlock b{};
    b[0] = kDsTrigSimpleFeedback;
    b[1] = position;
    b[2] = strength;
    return b;
}
DsTriggerBlock ds_trigger_simple_weapon(uint8_t start, uint8_t end, uint8_t strength) {
    if (strength == 0) return ds_trigger_off();
    DsTriggerBlock b{};
    b[0] = kDsTrigSimpleWeapon;
    b[1] = start;
    b[2] = end;
    b[3] = strength;
    return b;
}
DsTriggerBlock ds_trigger_simple_vibration(uint8_t frequency, uint8_t amplitude, uint8_t position) {
    if (amplitude == 0 || frequency == 0) return ds_trigger_off();
    DsTriggerBlock b{};
    b[0] = kDsTrigSimpleVibration;
    b[1] = frequency;
    b[2] = amplitude;
    b[3] = position;
    return b;
}

DsTriggerBlock ds_encode_trigger(const TriggerEffect& e, DsTriggerEncoding enc) {
    const float s = fclamp01(e.strength);
    const float start = fclamp01(e.start);
    const float end = fclamp01(e.end);
    const int   strength8 = s <= 0.f ? 0 : iclamp(static_cast<int>(std::lround(s * 8.f)), 1, 8);
    const int   freq = iclamp(static_cast<int>(std::lround(std::isfinite(e.frequency_hz) ? e.frequency_hz : 0.f)), 0, 255);
    const bool  simple = enc == DsTriggerEncoding::Simple;
    switch (e.mode) {
        case TriggerEffect::Mode::Feedback:
            if (strength8 == 0) break;
            return simple ? ds_trigger_simple_feedback(to_u8(start), to_u8(s))
                          : ds_trigger_feedback(static_cast<int>(std::lround(start * 9.f)), strength8);
        case TriggerEffect::Mode::Weapon:
            if (strength8 == 0) break;
            return simple ? ds_trigger_simple_weapon(to_u8(start), to_u8(std::max(end, start)), to_u8(s))
                          : ds_trigger_weapon(static_cast<int>(std::lround(start * 9.f)),
                                              static_cast<int>(std::lround(end * 9.f)), strength8);
        case TriggerEffect::Mode::Vibration:
            if (strength8 == 0 || freq == 0) break;
            return simple ? ds_trigger_simple_vibration(static_cast<uint8_t>(freq), to_u8(s), to_u8(start))
                          : ds_trigger_vibration(static_cast<int>(std::lround(start * 9.f)), strength8, freq);
        case TriggerEffect::Mode::Off:
        default:
            break;
    }
    return ds_trigger_off();
}

// ---------------------------------------------------------- report builders --
DsCommon ds_build_common(const HapticsFrame& f, const DsReportOptions& o) {
    DsCommon c{};
    if (o.rumble) {
        c[kDsOffFlag0] |= kDsFlag0HapticsSelect;
        if (o.vibration_v2) c[kDsOffFlag2] |= kDsFlag2CompatibleVibration2;
        else                c[kDsOffFlag0] |= kDsFlag0CompatibleVibration;
        const float k = fclamp01(o.rumble_scale);
        c[kDsOffMotorRight] = to_u8(fclamp01(f.high_rumble) * k);
        c[kDsOffMotorLeft] = to_u8(fclamp01(f.low_rumble) * k);
    }
    if (o.triggers) {
        c[kDsOffFlag0] |= kDsFlag0RightTrigger | kDsFlag0LeftTrigger;
        const DsTriggerBlock r = ds_encode_trigger(f.right_trigger, o.trigger_encoding);
        const DsTriggerBlock l = ds_encode_trigger(f.left_trigger, o.trigger_encoding);
        std::memcpy(&c[kDsOffRightTrigger], r.data(), r.size());
        std::memcpy(&c[kDsOffLeftTrigger], l.data(), l.size());
    }
    // valid_flag1 stays 0: mic LED, power save, lightbar, player LEDs untouched.
    return c;
}

DsUsbReport ds_wrap_usb(const DsCommon& c) {
    DsUsbReport r{};
    r[0] = kDsUsbReportId;
    std::memcpy(&r[1], c.data(), c.size());
    return r;
}

DsBtReport ds_wrap_bt(const DsCommon& c, uint8_t seq) {
    DsBtReport r{};
    r[0] = kDsBtReportId;
    r[1] = static_cast<uint8_t>((seq & 0x0F) << 4);   // DS_OUTPUT_SEQ_NO in bits 7..4, tag 0
    r[2] = kDsBtTag;
    std::memcpy(&r[3], c.data(), c.size());
    // bytes 50..73 reserved (zero); CRC32 little-endian over 0xA2 + bytes 0..73
    const uint32_t crc = ds_crc32_seeded(kDsBtCrcSeed, r.data(), r.size() - 4);
    r[74] = static_cast<uint8_t>(crc & 0xFF);
    r[75] = static_cast<uint8_t>((crc >> 8) & 0xFF);
    r[76] = static_cast<uint8_t>((crc >> 16) & 0xFF);
    r[77] = static_cast<uint8_t>((crc >> 24) & 0xFF);
    return r;
}

DsUsbReport ds_build_usb_report(const HapticsFrame& f, const DsReportOptions& o) {
    return ds_wrap_usb(ds_build_common(f, o));
}
DsBtReport ds_build_bt_report(const HapticsFrame& f, uint8_t seq, const DsReportOptions& o) {
    return ds_wrap_bt(ds_build_common(f, o), seq);
}

// ------------------------------------------------------------------ pacing --
bool DsReportPacer::differs(const DsCommon& a, const DsCommon& b, int rumble_threshold) {
    for (size_t i = 0; i < a.size(); ++i) {
        if (a[i] == b[i]) continue;
        if (i == kDsOffMotorRight || i == kDsOffMotorLeft) {
            const int d = std::abs(static_cast<int>(a[i]) - static_cast<int>(b[i]));
            // always report transitions to / from zero so motors never get stuck on
            if (d >= rumble_threshold || a[i] == 0 || b[i] == 0) return true;
            continue;
        }
        return true;
    }
    return false;
}

bool DsReportPacer::should_send(const DsCommon& c, double now) const {
    if (!have_last_) return true;
    const double since = now - last_time_;
    if (since < cfg_.min_interval) return false;
    if (differs(c, last_, cfg_.rumble_threshold)) return true;
    return cfg_.keepalive > 0 && since >= cfg_.keepalive;
}

void DsReportPacer::mark_sent(const DsCommon& c, double now) {
    last_ = c;
    last_time_ = now;
    have_last_ = true;
}

}  // namespace ebike::feedback
