// ebike/feedback/dualsense.hpp — DualSense / DualSense Edge output over hidraw.
//
// Two layers:
//   1. PURE report builders (HapticsFrame -> bytes). No I/O, unit-tested.
//   2. DualSenseDevice: discovery via sysfs, /dev/hidrawN, paced writes.
//
// Wire-format provenance (checked while writing this file, Dec 2026):
//   * Output report "common" block (47 bytes), USB id 0x02, Bluetooth id 0x31
//     with seq/tag header and CRC32 trailer, valid_flag0 bits 0x01/0x02,
//     valid_flag2 bit 0x04, motor byte order, firmware feature report 0x20:
//       Linux drivers/hid/hid-playstation.c (struct dualsense_output_report_common)
//       SDL 3.4 src/joystick/hidapi/SDL_hidapi_ps5.c (DS5EffectsState_t)
//     Both sources agree on every offset used here.
//   * Trigger-effect block position (common[10..20] right, common[21..31] left)
//     comes from SDL's DS5EffectsState_t (rgucRightTriggerEffect / rgucLeft...).
//   * NOT covered by the kernel or SDL (neither drives adaptive triggers):
//       - valid_flag0 bit 0x04 = "right trigger effect valid",
//                     bit 0x08 = "left trigger effect valid"
//       - the trigger effect byte formats (modes 0x05/0x21/0x25/0x26/0x01/0x02/0x06)
//     These follow the widely used community documentation (Nielk1's
//     "DualSense trigger effect factories", dualsensectl, DualSenseX) written
//     from memory. They are encoded exactly as documented there but are
//     UNVERIFIED ON HARDWARE in this project.
#pragma once
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

#include <ebike/feedback/haptics.hpp>

namespace ebike::feedback {

// ------------------------------------------------------------- constants --
inline constexpr uint16_t kSonyVendorId = 0x054C;
inline constexpr uint16_t kDualSensePid = 0x0CE6;
inline constexpr uint16_t kDualSenseEdgePid = 0x0DF2;

inline constexpr uint8_t kDsUsbReportId = 0x02;
inline constexpr uint8_t kDsBtReportId = 0x31;
inline constexpr uint8_t kDsBtTag = 0x10;       // DS_OUTPUT_TAG
inline constexpr uint8_t kDsBtCrcSeed = 0xA2;   // HIDP "output report" header byte

inline constexpr size_t kDsCommonSize = 47;
// SDL sends 48 bytes over USB (id + common); the kernel zero-pads to 63.
// Both are accepted by the controller; we use the 48-byte form.
inline constexpr size_t kDsUsbReportSize = 48;
inline constexpr size_t kDsBtReportSize = 78;
inline constexpr size_t kDsTriggerBlockSize = 11;

// valid_flag0
inline constexpr uint8_t kDsFlag0CompatibleVibration = 0x01;  // legacy rumble emulation
inline constexpr uint8_t kDsFlag0HapticsSelect = 0x02;        // rumble instead of audio haptics
inline constexpr uint8_t kDsFlag0RightTrigger = 0x04;         // community-documented
inline constexpr uint8_t kDsFlag0LeftTrigger = 0x08;          // community-documented
// valid_flag2
inline constexpr uint8_t kDsFlag2CompatibleVibration2 = 0x04; // "v2" rumble (fw >= 2.24, Edge)

// offsets inside the 47-byte common block
inline constexpr size_t kDsOffFlag0 = 0;
inline constexpr size_t kDsOffFlag1 = 1;
inline constexpr size_t kDsOffMotorRight = 2;   // light / high-frequency
inline constexpr size_t kDsOffMotorLeft = 3;    // heavy / low-frequency
inline constexpr size_t kDsOffRightTrigger = 10;
inline constexpr size_t kDsOffLeftTrigger = 21;
inline constexpr size_t kDsOffFlag2 = 38;

// Trigger effect mode bytes.
inline constexpr uint8_t kDsTrigOff = 0x05;
inline constexpr uint8_t kDsTrigFeedback = 0x21;         // zoned resistance
inline constexpr uint8_t kDsTrigWeapon = 0x25;           // zoned start/stop
inline constexpr uint8_t kDsTrigVibration = 0x26;        // zoned amplitude + Hz
inline constexpr uint8_t kDsTrigSimpleFeedback = 0x01;   // raw position + strength
inline constexpr uint8_t kDsTrigSimpleWeapon = 0x02;     // raw start, end, strength
inline constexpr uint8_t kDsTrigSimpleVibration = 0x06;  // raw frequency, amplitude, position

using DsTriggerBlock = std::array<uint8_t, kDsTriggerBlockSize>;
using DsCommon = std::array<uint8_t, kDsCommonSize>;
using DsUsbReport = std::array<uint8_t, kDsUsbReportSize>;
using DsBtReport = std::array<uint8_t, kDsBtReportSize>;

// --------------------------------------------------------- trigger blocks --
// "Zoned" formats: travel is split into 10 zones (0..9), strength is 1..8.
// Out-of-range arguments are clamped; strength/amplitude <= 0 yields Off.
DsTriggerBlock ds_trigger_off();
// 0x21: resistance `strength` (1..8) from zone `position` (0..9) to the end.
DsTriggerBlock ds_trigger_feedback(int position, int strength);
// 0x25: resistance between zone `start` (2..7) and `end` (start+1..8), strength 1..8.
DsTriggerBlock ds_trigger_weapon(int start, int end, int strength);
// 0x26: vibration from zone `position` (0..9), amplitude 1..8, frequency 1..255 Hz.
DsTriggerBlock ds_trigger_vibration(int position, int amplitude, int frequency_hz);
// "Simple" raw formats (0..255 arguments, older and coarser).
DsTriggerBlock ds_trigger_simple_feedback(uint8_t position, uint8_t strength);                // 0x01
DsTriggerBlock ds_trigger_simple_weapon(uint8_t start, uint8_t end, uint8_t strength);        // 0x02
DsTriggerBlock ds_trigger_simple_vibration(uint8_t frequency, uint8_t amplitude, uint8_t position);  // 0x06

enum class DsTriggerEncoding : uint8_t { Zoned = 0, Simple };
// Normalised TriggerEffect -> wire block.
DsTriggerBlock ds_encode_trigger(const TriggerEffect& e, DsTriggerEncoding enc = DsTriggerEncoding::Zoned);

// ----------------------------------------------------------------- CRC-32 --
// Standard reflected CRC-32 (poly 0xEDB88320, init/xorout 0xFFFFFFFF), same as
// zlib crc32(): crc32("123456789") == 0xCBF43926. Chainable via `crc`.
uint32_t ds_crc32(const uint8_t* data, size_t len, uint32_t crc = 0);
// CRC of [seed byte] + data, as required for Bluetooth reports (seed 0xA2).
uint32_t ds_crc32_seeded(uint8_t seed, const uint8_t* data, size_t len);

// ---------------------------------------------------------- report builders --
struct DsReportOptions {
    bool rumble = true;         // own the body motors (sets flag0 0x02 + 0x01 or flag2 0x04)
    bool triggers = true;       // own the adaptive triggers (flag0 0x04 | 0x08)
    bool vibration_v2 = true;   // true: flag2 0x04 (fw >= 2.24 / Edge); false: flag0 0x01
    float rumble_scale = 1.0f;  // SDL halves legacy-mode rumble (>> 1); set 0.5 to match
    DsTriggerEncoding trigger_encoding = DsTriggerEncoding::Zoned;
};
// The 47-byte common payload. Only motors + trigger blocks + their valid flags
// are populated; LED / lightbar / mic / audio fields and their enable bits stay
// zero so the controller keeps whatever the kernel driver / Steam configured.
DsCommon    ds_build_common(const HapticsFrame& f, const DsReportOptions& o = {});
DsUsbReport ds_build_usb_report(const HapticsFrame& f, const DsReportOptions& o = {});
// `seq` is the 4-bit output sequence number (stored in the high nibble of byte 1).
DsBtReport  ds_build_bt_report(const HapticsFrame& f, uint8_t seq, const DsReportOptions& o = {});
DsUsbReport ds_wrap_usb(const DsCommon& c);
DsBtReport  ds_wrap_bt(const DsCommon& c, uint8_t seq);

// ------------------------------------------------------------------ pacing --
// Decides whether a new report is worth a write: only when it differs from the
// last one sent (motor bytes by >= rumble_threshold, anything else by any bit),
// never faster than min_interval, plus a slow keep-alive.
class DsReportPacer {
public:
    struct Config {
        double min_interval = 0.004;   // s  (250 Hz cap)
        double keepalive = 1.0;        // s  re-send unchanged state this often (0 = never)
        int    rumble_threshold = 3;   // LSB of 255
    };
    DsReportPacer() = default;
    explicit DsReportPacer(const Config& c) : cfg_(c) {}
    bool should_send(const DsCommon& c, double now) const;
    void mark_sent(const DsCommon& c, double now);
    void reset() { have_last_ = false; }
    static bool differs(const DsCommon& a, const DsCommon& b, int rumble_threshold);

private:
    Config   cfg_;
    DsCommon last_{};
    double   last_time_ = 0;
    bool     have_last_ = false;
};

// --------------------------------------------------------------- discovery --
struct DualSenseInfo {
    std::string hidraw_name;   // "hidraw3"
    std::string dev_path;      // "/dev/hidraw3"
    std::string hid_name;      // HID_NAME from uevent
    uint16_t    vendor = 0;
    uint16_t    product = 0;
    bool        bluetooth = false;   // HID bus 0x0005 (USB is 0x0003)
    bool        edge = false;
};
// Parses the text of /sys/class/hidraw/hidrawN/device/uevent. Returns true and
// fills vendor/product/bluetooth/edge/hid_name when it describes a DualSense.
bool parse_dualsense_uevent(std::string_view uevent_text, DualSenseInfo& out);
// Scans <sysfs_root>/hidraw*/device/uevent. Roots are parameters for tests.
std::vector<DualSenseInfo> discover_dualsense(const std::string& sysfs_root = "/sys/class/hidraw",
                                              const std::string& dev_root = "/dev");

// ------------------------------------------------------------------ device --
class DualSenseDevice {
public:
    struct Options {
        DsReportPacer::Config pacing;
        DsTriggerEncoding     trigger_encoding = DsTriggerEncoding::Zoned;
        bool rumble = true;           // false: leave body rumble to Godot/evdev FF
        bool triggers = true;
        // true (default): submit() only stores the frame; a small worker thread
        //   does pacing + write(), so the caller can never stall on USB/BT.
        // false: submit() writes inline (hidraw write() on USB is a synchronous
        //   interrupt transfer, typically < 1-4 ms; O_NONBLOCK does not change that).
        bool threaded = true;
        bool query_firmware = true;   // read feature report 0x20 at open (one short ioctl)
    };
    struct Stats {
        uint64_t reports_written = 0;
        uint64_t write_retries = 0;   // EAGAIN / EINTR
        uint64_t write_errors = 0;
    };

    DualSenseDevice();
    ~DualSenseDevice();   // close(): triggers Off + rumble 0, then closes the fd
    DualSenseDevice(const DualSenseDevice&) = delete;
    DualSenseDevice& operator=(const DualSenseDevice&) = delete;

    // Opens info.dev_path with O_RDWR|O_NONBLOCK|O_CLOEXEC. false + last_error() on failure.
    bool open(const DualSenseInfo& info, const Options& opt);
    bool open(const DualSenseInfo& info) { return open(info, Options{}); }
    // discover_dualsense() + open() the first controller that can be opened.
    bool open_first(const Options& opt);
    bool open_first() { return open_first(Options{}); }
    // Adopts an already-open descriptor (tests / sandbox portals). Takes ownership.
    bool open_fd(int fd, bool bluetooth, bool vibration_v2, const Options& opt);
    // Restores the controller (triggers Off, motors 0) and closes. Idempotent.
    void close();

    // True while the device is open and has not been unplugged / errored out.
    bool is_open() const { return connected_.load(std::memory_order_acquire); }

    // Hand over the newest frame. Never blocks on the device when threaded.
    void submit(const HapticsFrame& frame);

    const DualSenseInfo& info() const { return info_; }
    bool     bluetooth() const { return info_.bluetooth; }
    bool     vibration_v2() const { return report_opt_.vibration_v2; }
    uint16_t firmware_version() const { return firmware_; }   // 0 = unknown
    int      last_error() const { return last_errno_.load(std::memory_order_relaxed); }
    Stats    stats() const;

private:
    struct Worker;
    bool start(int fd, const Options& opt);
    void pump(const HapticsFrame& f, double now);       // pacing + one write attempt
    int  write_frame(const HapticsFrame& f);            // 1 ok, 0 retry later, -1 dead
    void mark_dead(int err);

    DualSenseInfo   info_;
    Options         opt_;
    DsReportOptions report_opt_;
    DsReportPacer   pacer_;
    int             fd_ = -1;
    uint16_t        firmware_ = 0;
    uint8_t         seq_ = 0;
    std::atomic<bool> connected_{false};
    std::atomic<int>  last_errno_{0};
    std::atomic<uint64_t> n_written_{0}, n_retry_{0}, n_error_{0};
    int             consecutive_errors_ = 0;
    Worker*         worker_ = nullptr;
};

}  // namespace ebike::feedback
