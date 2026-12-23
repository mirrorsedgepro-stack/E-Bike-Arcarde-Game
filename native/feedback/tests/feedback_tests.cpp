// ebike_feedback_tests — plain-assert tests, no framework, no hardware.
#include <atomic>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <string>
#include <thread>
#include <vector>

#include <fcntl.h>
#include <unistd.h>

#include <ebike/feedback/audio_synth.hpp>
#include <ebike/feedback/dualsense.hpp>
#include <ebike/feedback/haptics.hpp>
#include <ebike/feedback/trigger_rumble.hpp>

#include "../tools/demo_ride.hpp"

using namespace ebike;
using namespace ebike::feedback;

static int g_checks = 0;
#define CHECK(cond)                                                                        \
    do {                                                                                   \
        ++g_checks;                                                                        \
        if (!(cond)) {                                                                     \
            std::fprintf(stderr, "CHECK FAILED %s:%d: %s\n", __FILE__, __LINE__, #cond);   \
            std::exit(1);                                                                  \
        }                                                                                  \
    } while (0)
#define CHECK_NEAR(a, b, tol) CHECK(std::fabs(double(a) - double(b)) <= double(tol))

static std::vector<uint8_t> unhex(const char* s) {
    std::vector<uint8_t> v;
    for (size_t i = 0; s[i] && s[i + 1]; i += 2) v.push_back(uint8_t(std::stoul(std::string(s + i, 2), nullptr, 16)));
    return v;
}
template <class A>
static bool eq(const A& a, const std::vector<uint8_t>& b) { return a.size() == b.size() && std::memcmp(a.data(), b.data(), b.size()) == 0; }
static bool eq(const DsTriggerBlock& a, const DsTriggerBlock& b) { return a == b; }

// ----------------------------------------------------------------- helpers --
static BikeTelemetry riding(double speed, Surface s = Surface::DryAsphalt) {
    BikeTelemetry t;
    t.speed = t.forward_speed = speed;
    for (auto& w : t.wheel) {
        w.grounded = true;
        w.surface = s;
        w.load = 650;
        w.spin = speed / 0.34;
        w.grip_usage = 0.3;
    }
    t.motor_rpm = speed * 213.0;
    t.motor_torque = 20;
    t.power_kw = 2;
    return t;
}
static bool frame_in_range(const HapticsFrame& f) {
    auto ok = [](float v) { return std::isfinite(v) && v >= 0.f && v <= 1.f; };
    auto tok = [&](const TriggerEffect& e) {
        return ok(e.start) && ok(e.end) && ok(e.strength) && std::isfinite(e.frequency_hz) && e.frequency_hz >= 0.f &&
               e.frequency_hz <= 255.f;
    };
    return ok(f.low_rumble) && ok(f.high_rumble) && ok(f.trigger_rumble_left) && ok(f.trigger_rumble_right) &&
           tok(f.left_trigger) && tok(f.right_trigger);
}
static const double kDt = 1.0 / 240.0;
static HapticsFrame run(HapticsMixer& m, const BikeTelemetry& t, const BikeInput& in, double seconds) {
    HapticsFrame f;
    for (int i = 0, n = int(seconds / kDt); i < n; ++i) {
        f = m.update(t, in, kDt);
        CHECK(frame_in_range(f));
    }
    return f;
}

// ------------------------------------------------------------------- CRC ----
static void test_crc() {
    const uint8_t* s = reinterpret_cast<const uint8_t*>("123456789");
    CHECK(ds_crc32(s, 9) == 0xCBF43926u);                      // standard CRC-32 check value
    CHECK(ds_crc32(s + 4, 5, ds_crc32(s, 4)) == 0xCBF43926u);  // chaining
    CHECK(ds_crc32(nullptr, 0) == 0u);
    // seeded variant == CRC of (0xA2 || data); reference from zlib.crc32(b"\xa2123456789")
    CHECK(ds_crc32_seeded(0xA2, s, 9) == 0x63DA9F12u);
    uint8_t cat[10] = {0xA2};
    std::memcpy(cat + 1, s, 9);
    CHECK(ds_crc32_seeded(0xA2, s, 9) == ds_crc32(cat, 10));
}

// --------------------------------------------------------- trigger blocks ---
static void test_trigger_blocks() {
    CHECK(eq(ds_trigger_off(), unhex("0500000000000000000000")));
    // vectors computed independently (python) from the documented zone formats
    CHECK(eq(ds_trigger_feedback(3, 5), unhex("21f8030048922400000000")));
    CHECK(eq(ds_trigger_feedback(0, 8), unhex("21ff03ffffff3f00000000")));
    CHECK(eq(ds_trigger_vibration(1, 6, 40), unhex("26fe0368dbb62d00002800")));
    CHECK(eq(ds_trigger_weapon(2, 5, 8), unhex("2524000700000000000000")));
    CHECK(eq(ds_trigger_simple_feedback(0x40, 0xC0), unhex("0140c00000000000000000")));
    CHECK(eq(ds_trigger_simple_weapon(0x20, 0x80, 0xFF), unhex("022080ff00000000000000")));
    CHECK(eq(ds_trigger_simple_vibration(30, 200, 10), unhex("061ec80a00000000000000")));
    // clamping / degenerate input -> Off or clamped, never out-of-range zones
    CHECK(ds_trigger_feedback(4, 0)[0] == kDsTrigOff);
    CHECK(ds_trigger_vibration(0, 5, 0)[0] == kDsTrigOff);
    CHECK(eq(ds_trigger_feedback(99, 99), ds_trigger_feedback(9, 8)));
    CHECK(eq(ds_trigger_weapon(0, 0, 3), ds_trigger_weapon(2, 3, 3)));
    CHECK(ds_trigger_vibration(0, 8, 1000)[9] == 255);
    // normalised -> wire
    CHECK(eq(ds_encode_trigger(TriggerEffect::off()), ds_trigger_off()));
    CHECK(eq(ds_encode_trigger(TriggerEffect::feedback(3.f / 9.f, 5.f / 8.f)), ds_trigger_feedback(3, 5)));
    CHECK(eq(ds_encode_trigger(TriggerEffect::weapon(2.f / 9.f, 5.f / 9.f, 1.f)), ds_trigger_weapon(2, 5, 8)));
    CHECK(eq(ds_encode_trigger(TriggerEffect::vibration(1.f / 9.f, 6.f / 8.f, 40.f)), ds_trigger_vibration(1, 6, 40)));
    CHECK(ds_encode_trigger(TriggerEffect::feedback(0.2f, 0.f))[0] == kDsTrigOff);
    CHECK(ds_encode_trigger(TriggerEffect::feedback(0.2f, 0.01f))[0] == kDsTrigFeedback);   // tiny but non-zero -> 1
    CHECK(ds_encode_trigger(TriggerEffect::feedback(0.25f, 0.75f), DsTriggerEncoding::Simple)[0] == kDsTrigSimpleFeedback);
    CHECK(ds_encode_trigger(TriggerEffect::vibration(0.1f, 0.5f, 30.f), DsTriggerEncoding::Simple)[1] == 30);
    TriggerEffect bad = TriggerEffect::vibration(NAN, 7.f, INFINITY);
    CHECK(ds_encode_trigger(bad)[0] == kDsTrigOff);
}

// ---------------------------------------------------------------- reports ---
static HapticsFrame ref_frame() {
    HapticsFrame f;
    f.low_rumble = 128.f / 255.f;
    f.high_rumble = 64.f / 255.f;
    f.right_trigger = TriggerEffect::vibration(1.f / 9.f, 6.f / 8.f, 40.f);
    f.left_trigger = TriggerEffect::feedback(3.f / 9.f, 5.f / 8.f);
    return f;
}

static void test_reports() {
    const HapticsFrame f = ref_frame();
    // ---- USB, v2 rumble
    const DsUsbReport u = ds_build_usb_report(f);
    CHECK(u.size() == 48 && kDsUsbReportSize == 48 && kDsCommonSize == 47);
    CHECK(u[0] == 0x02);
    CHECK(u[1] == (0x02 | 0x04 | 0x08));   // haptics-select + right trigger + left trigger
    CHECK(u[2] == 0x00);                   // valid_flag1: nothing (LED / mic / power-save untouched)
    CHECK(u[3] == 64);                     // motor_right = high / light
    CHECK(u[4] == 128);                    // motor_left  = low / heavy
    for (int i = 5; i <= 10; ++i) CHECK(u[i] == 0);     // volumes, audio ctl, mute LED, power save
    CHECK(std::memcmp(&u[11], unhex("26fe0368dbb62d00002800").data(), 11) == 0);   // right trigger @ common+10
    CHECK(std::memcmp(&u[22], unhex("21f8030048922400000000").data(), 11) == 0);   // left trigger  @ common+21
    for (int i = 33; i <= 38; ++i) CHECK(u[i] == 0);
    CHECK(u[39] == 0x04);                  // valid_flag2: compatible vibration v2 only
    for (int i = 40; i < 48; ++i) CHECK(u[i] == 0);     // lightbar setup, brightness, player LEDs, RGB
    // ---- USB, legacy rumble flag
    DsReportOptions legacy;
    legacy.vibration_v2 = false;
    const DsUsbReport ul = ds_build_usb_report(f, legacy);
    CHECK(ul[1] == (0x01 | 0x02 | 0x04 | 0x08));
    CHECK(ul[39] == 0x00);
    // ---- ownership switches
    DsReportOptions no_rumble;
    no_rumble.rumble = false;
    const DsUsbReport nr = ds_build_usb_report(f, no_rumble);
    CHECK(nr[1] == (0x04 | 0x08) && nr[3] == 0 && nr[4] == 0 && nr[39] == 0);
    DsReportOptions no_trig;
    no_trig.triggers = false;
    const DsUsbReport nt = ds_build_usb_report(f, no_trig);
    CHECK(nt[1] == 0x02 && nt[11] == 0 && nt[22] == 0);
    // ---- clamping
    HapticsFrame wild;
    wild.low_rumble = 7.f;
    wild.high_rumble = -3.f;
    const DsUsbReport w = ds_build_usb_report(wild);
    CHECK(w[4] == 255 && w[3] == 0);
    CHECK(w[11] == kDsTrigOff && w[22] == kDsTrigOff);   // Off blocks are still written (mode 0x05)

    // ---- Bluetooth
    const DsBtReport b = ds_build_bt_report(f, 5);
    CHECK(b.size() == 78 && kDsBtReportSize == 78);
    CHECK(b[0] == 0x31);
    CHECK(b[1] == 0x50);                   // seq 5 in the high nibble, tag bits 0
    CHECK(b[2] == 0x10);
    CHECK(std::memcmp(&b[3], &u[1], 47) == 0);          // same common block at offset 3
    for (int i = 50; i < 74; ++i) CHECK(b[i] == 0);
    // CRC32 over 0xA2 + first 74 bytes, little-endian; reference value from python zlib
    CHECK(b[74] == 0x06 && b[75] == 0x7F && b[76] == 0xA4 && b[77] == 0xC9);
    const uint32_t crc = uint32_t(b[74]) | uint32_t(b[75]) << 8 | uint32_t(b[76]) << 16 | uint32_t(b[77]) << 24;
    CHECK(crc == 0xC9A47F06u);
    CHECK(crc == ds_crc32_seeded(0xA2, b.data(), 74));
    CHECK(ds_build_bt_report(f, 0x15)[1] == 0x50);      // seq wraps to 4 bits
    CHECK(ds_build_bt_report(f, 6)[74] != b[74] || ds_build_bt_report(f, 6)[75] != b[75]);
}

static void test_pacer() {
    DsReportPacer::Config cfg;
    DsReportPacer p(cfg);
    HapticsFrame  f;
    DsCommon a = ds_build_common(f);
    CHECK(p.should_send(a, 10.0));           // first report always goes out
    p.mark_sent(a, 10.0);
    CHECK(!p.should_send(a, 10.5));          // unchanged, before keep-alive
    CHECK(p.should_send(a, 11.01));          // keep-alive
    f.low_rumble = 2.f / 255.f;              // zero -> non-zero always counts
    DsCommon b = ds_build_common(f);
    CHECK(!p.should_send(b, 10.002));        // rate limit (250 Hz)
    CHECK(p.should_send(b, 10.005));
    p.mark_sent(b, 10.005);
    f.low_rumble = 4.f / 255.f;              // +2 LSB: below threshold
    CHECK(!p.should_send(ds_build_common(f), 10.02));
    f.low_rumble = 6.f / 255.f;              // +4 LSB
    CHECK(p.should_send(ds_build_common(f), 10.02));
    f.low_rumble = 2.f / 255.f;
    f.right_trigger = TriggerEffect::feedback(0.1f, 0.5f);   // any trigger change counts
    CHECK(p.should_send(ds_build_common(f), 10.02));
}

// -------------------------------------------------------------- discovery ---
static void test_discovery() {
    DualSenseInfo i;
    CHECK(parse_dualsense_uevent("DRIVER=playstation\nHID_ID=0003:0000054C:00000CE6\n"
                                 "HID_NAME=Sony Interactive Entertainment DualSense Wireless Controller\n"
                                 "HID_PHYS=usb-0000:00:14.0-2/input3\nMODALIAS=hid:b0003g0001v0000054Cp00000CE6\n", i));
    CHECK(i.vendor == 0x054C && i.product == 0x0CE6 && !i.bluetooth && !i.edge);
    CHECK(i.hid_name == "Sony Interactive Entertainment DualSense Wireless Controller");
    CHECK(parse_dualsense_uevent("HID_ID=0005:0000054C:00000DF2\nHID_NAME=DualSense Edge Wireless Controller\n", i));
    CHECK(i.bluetooth && i.edge && i.product == 0x0DF2);
    CHECK(parse_dualsense_uevent("HID_ID=0005:0000054c:00000ce6\r\n", i));          // lower case + CRLF
    CHECK(!parse_dualsense_uevent("HID_ID=0003:0000045E:00000B12\nHID_NAME=Xbox\n", i));   // Xbox pad
    CHECK(!parse_dualsense_uevent("HID_ID=0003:0000054C:000009CC\n", i));          // DualShock 4
    CHECK(!parse_dualsense_uevent("", i));
    CHECK(!parse_dualsense_uevent("HID_ID=garbage\n", i));

    // fake sysfs tree
    namespace fs = std::filesystem;
    const fs::path root = fs::temp_directory_path() / ("ebike_fb_test_" + std::to_string(::getpid()));
    fs::remove_all(root);
    auto mk = [&](const char* name, const char* uevent) {
        fs::create_directories(root / name / "device");
        std::ofstream(root / name / "device" / "uevent") << uevent;
    };
    mk("hidraw0", "HID_ID=0003:0000046D:0000C52B\nHID_NAME=Logitech USB Receiver\n");
    mk("hidraw10", "HID_ID=0005:0000054C:00000DF2\nHID_NAME=DualSense Edge Wireless Controller\n");
    mk("hidraw2", "HID_ID=0003:0000054C:00000CE6\nHID_NAME=DualSense Wireless Controller\n");
    fs::create_directories(root / "hidraw7");   // no device/uevent: skipped
    const auto found = discover_dualsense(root.string(), "/dev");
    CHECK(found.size() == 2);
    CHECK(found[0].hidraw_name == "hidraw2" && found[0].dev_path == "/dev/hidraw2" && !found[0].bluetooth);
    CHECK(found[1].hidraw_name == "hidraw10" && found[1].bluetooth && found[1].edge);
    fs::remove_all(root);
    CHECK(discover_dualsense((root / "missing").string()).empty());

    // the real machine: must not crash whatever is plugged in
    const auto real = discover_dualsense();
    std::printf("  discover_dualsense(): %zu DualSense controller(s) on this machine\n", real.size());
}

// ----------------------------------------------------- device (via a pipe) --
static size_t read_all(int fd, uint8_t* buf, size_t cap) {
    size_t total = 0;
    for (;;) {
        ssize_t n = ::read(fd, buf + total, cap - total);
        if (n <= 0) break;
        total += size_t(n);
    }
    return total;
}

static void test_device() {
    std::signal(SIGPIPE, SIG_IGN);
    uint8_t buf[4096];
    // ---- inline (non-threaded), USB framing
    {
        int p[2];
        CHECK(::pipe2(p, O_NONBLOCK | O_CLOEXEC) == 0);
        DualSenseDevice::Options o;
        o.threaded = false;
        o.pacing.min_interval = 0;   // no rate limit: deterministic test
        DualSenseDevice d;
        CHECK(!d.is_open());
        d.submit(ref_frame());       // no-op while closed
        CHECK(d.open_fd(p[1], /*bluetooth=*/false, /*v2=*/true, o));
        CHECK(d.is_open());
        d.submit(ref_frame());
        d.submit(ref_frame());       // unchanged -> not re-sent
        CHECK(read_all(p[0], buf, sizeof(buf)) == 48);
        CHECK(std::memcmp(buf, ds_build_usb_report(ref_frame()).data(), 48) == 0);
        CHECK(d.stats().reports_written == 1);
        d.close();                   // must restore: triggers Off, motors 0
        CHECK(!d.is_open());
        CHECK(read_all(p[0], buf, sizeof(buf)) == 48);
        CHECK(std::memcmp(buf, ds_build_usb_report(HapticsFrame{}).data(), 48) == 0);
        CHECK(buf[3] == 0 && buf[4] == 0 && buf[11] == kDsTrigOff && buf[22] == kDsTrigOff);
        d.close();                   // idempotent
        ::close(p[0]);
    }
    // ---- Bluetooth framing: sequence numbers + valid CRC on every report
    {
        int p[2];
        CHECK(::pipe2(p, O_NONBLOCK | O_CLOEXEC) == 0);
        DualSenseDevice::Options o;
        o.threaded = false;
        o.pacing.min_interval = 0;
        {
            DualSenseDevice d;
            CHECK(d.open_fd(p[1], true, false, o));
            HapticsFrame f = ref_frame();
            d.submit(f);
            f.low_rumble = 1.f;
            d.submit(f);
        }   // destructor restores + closes
        const size_t n = read_all(p[0], buf, sizeof(buf));
        CHECK(n == 3 * 78);
        for (int i = 0; i < 3; ++i) {
            const uint8_t* r = buf + 78 * i;
            CHECK(r[0] == 0x31 && r[1] == uint8_t(i << 4) && r[2] == 0x10);
            CHECK((r[3] & 0x01) == 0x01 && r[3 + 38] == 0);   // legacy rumble flag as requested
            const uint32_t crc = uint32_t(r[74]) | uint32_t(r[75]) << 8 | uint32_t(r[76]) << 16 | uint32_t(r[77]) << 24;
            CHECK(crc == ds_crc32_seeded(0xA2, r, 74));
        }
        CHECK(buf[78 + 3 + 3] == 255);                          // 2nd report: motor_left = 255
        CHECK(buf[156 + 3 + 2] == 0 && buf[156 + 3 + 3] == 0);  // 3rd report: restore
        CHECK(buf[156 + 3 + 10] == kDsTrigOff && buf[156 + 3 + 21] == kDsTrigOff);
        ::close(p[0]);
    }
    // ---- threaded worker
    {
        int p[2];
        CHECK(::pipe2(p, O_NONBLOCK | O_CLOEXEC) == 0);
        DualSenseDevice d;
        CHECK(d.open_fd(p[1], false, true, DualSenseDevice::Options{}));
        HapticsFrame f = ref_frame();
        for (int i = 0; i < 200; ++i) {   // 200 submits in ~100 ms -> rate limited to <= 250 Hz
            f.low_rumble = float(i) / 200.f;
            d.submit(f);
            std::this_thread::sleep_for(std::chrono::microseconds(500));
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(30));
        const auto st = d.stats();
        CHECK(st.reports_written >= 2 && st.reports_written <= 60);
        d.close();
        const size_t n = read_all(p[0], buf, sizeof(buf));
        CHECK(n == 48 * (st.reports_written + 1));
        CHECK(std::memcmp(buf + n - 48, ds_build_usb_report(HapticsFrame{}).data(), 48) == 0);
        std::printf("  threaded device: 200 submits in 0.1 s -> %llu writes\n", (unsigned long long)st.reports_written);
        ::close(p[0]);
    }
    // ---- hot-unplug: write error marks the device dead, submit() becomes a no-op
    {
        int p[2];
        CHECK(::pipe2(p, O_NONBLOCK | O_CLOEXEC) == 0);
        ::close(p[0]);   // reader gone -> EPIPE
        DualSenseDevice::Options o;
        o.threaded = false;
        DualSenseDevice d;
        CHECK(d.open_fd(p[1], false, true, o));
        d.submit(ref_frame());
        CHECK(!d.is_open());
        CHECK(d.last_error() == EPIPE);
        CHECK(d.stats().write_errors == 1);
        d.submit(ref_frame());
        d.close();
    }
    // ---- back-pressure (EAGAIN) never blocks and never kills the device
    {
        int p[2];
        CHECK(::pipe2(p, O_NONBLOCK | O_CLOEXEC) == 0);
        std::memset(buf, 0, sizeof(buf));
        while (::write(p[1], buf, sizeof(buf)) > 0) {}   // fill the pipe
        DualSenseDevice::Options o;
        o.threaded = false;
        o.pacing.min_interval = 0;
        DualSenseDevice d;
        CHECK(d.open_fd(p[1], false, true, o));
        const auto t0 = std::chrono::steady_clock::now();
        for (int i = 0; i < 100; ++i) d.submit(ref_frame());
        const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        CHECK(d.is_open());
        CHECK(d.stats().write_retries == 100 && d.stats().reports_written == 0);
        CHECK(ms < 200.0);
        ::close(p[0]);   // let close() fail fast instead of retrying into a full pipe
    }
    // ---- open() on a missing node fails cleanly
    {
        DualSenseDevice d;
        DualSenseInfo   info;
        info.dev_path = "/dev/ebike-no-such-hidraw";
        CHECK(!d.open(info));
        CHECK(d.last_error() == ENOENT && !d.is_open());
    }
    // ---- null trigger backend / SDL factory
    {
        NullTriggerRumbleBackend nb;
        CHECK(!nb.available() && !nb.submit(ref_frame()));
        if (!sdl3_trigger_backend_compiled()) CHECK(make_sdl3_trigger_backend() == nullptr);
    }
}

// ------------------------------------------------------------------ mixer ---
static void test_mixer() {
    BikeInput in;
    // idle, stopped: no rumble; L2 keeps its bite point, R2 light rest tension
    {
        HapticsMixer  m;
        BikeTelemetry t;
        t.wheel[0].grounded = t.wheel[1].grounded = true;
        t.wheel[0].load = t.wheel[1].load = 650;
        const HapticsFrame f = run(m, t, in, 0.5);
        CHECK(f.low_rumble == 0.f && f.high_rumble == 0.f);
        CHECK(f.trigger_rumble_left == 0.f && f.trigger_rumble_right == 0.f);
        CHECK(f.left_trigger.mode == TriggerEffect::Mode::Feedback && f.left_trigger.strength > 0.5f);
        CHECK(f.right_trigger.mode == TriggerEffect::Mode::Feedback && f.right_trigger.strength < 0.2f);
    }
    // R2 tension follows torque and drops with thermal derate
    {
        HapticsMixer  m;
        BikeTelemetry t = riding(10);
        in = {};
        in.throttle = 1.0;
        t.motor_torque = 5;
        const float light = run(m, t, in, 0.5).right_trigger.strength;
        t.motor_torque = 60;
        const HapticsFrame heavy = run(m, t, in, 0.5);
        CHECK(heavy.right_trigger.mode == TriggerEffect::Mode::Feedback);
        CHECK(heavy.right_trigger.strength > light + 0.2f);
        CHECK(heavy.right_trigger.strength <= 0.55f);   // "light" tension, never a wall
        t.thermal_derate = 0.2;
        const float derated = run(m, t, in, 0.5).right_trigger.strength;
        CHECK(derated < heavy.right_trigger.strength - 0.1f);
    }
    // wheelspin -> R2 vibration, frequency rises with slip, Xbox RT impulse
    {
        HapticsMixer  m;
        BikeTelemetry t = riding(8, Surface::Gravel);
        in = {};
        in.throttle = 1.0;
        t.wheel[1].slip_ratio = 0.05;
        CHECK(run(m, t, in, 0.3).right_trigger.mode == TriggerEffect::Mode::Feedback);
        t.wheel[1].slip_ratio = 0.30;
        const HapticsFrame a = run(m, t, in, 0.3);
        CHECK(a.right_trigger.mode == TriggerEffect::Mode::Vibration);
        CHECK(a.right_trigger.strength > 0.3f && a.trigger_rumble_right > 0.2f);
        CHECK(a.left_trigger.mode == TriggerEffect::Mode::Feedback);   // front brake unaffected
        t.wheel[1].slip_ratio = 0.90;
        const HapticsFrame b = run(m, t, in, 0.3);
        CHECK(b.right_trigger.mode == TriggerEffect::Mode::Vibration);
        CHECK(b.right_trigger.frequency_hz > a.right_trigger.frequency_hz + 5.f);
        CHECK(b.trigger_rumble_right > a.trigger_rumble_right);
        CHECK(to_xbox(b).right_trigger == b.trigger_rumble_right && to_xbox(b).low == b.low_rumble);
        // rear wheel spinning in the air is not wheelspin on the ground
        t.wheel[1].grounded = false;
        CHECK(run(m, t, in, 0.5).right_trigger.mode == TriggerEffect::Mode::Feedback);
    }
    // front lock-up -> L2 vibration + LT impulse; released -> back to bite point
    {
        HapticsMixer  m;
        BikeTelemetry t = riding(12);
        in = {};
        in.front_brake = 1.0;
        t.wheel[0].locked = true;
        t.wheel[0].slip_ratio = -1.0;
        HapticsFrame f = run(m, t, in, 0.2);
        CHECK(f.left_trigger.mode == TriggerEffect::Mode::Vibration);
        CHECK(f.left_trigger.strength >= 0.5f && f.left_trigger.frequency_hz >= 10.f);
        CHECK(f.trigger_rumble_left > 0.5f);
        t.wheel[0].locked = false;
        t.wheel[0].slip_ratio = -0.5;        // strongly negative slip also counts
        CHECK(run(m, t, in, 0.2).left_trigger.mode == TriggerEffect::Mode::Vibration);
        t.wheel[0].slip_ratio = -0.05;
        f = run(m, t, in, 0.5);
        CHECK(f.left_trigger.mode == TriggerEffect::Mode::Feedback && f.trigger_rumble_left == 0.f);
    }
    // rear lock -> body rumble cue (not a trigger effect)
    {
        HapticsMixer  m;
        BikeTelemetry t = riding(12, Surface::PumpTarmac);
        in = {};
        const float base = run(m, t, in, 0.5).low_rumble;
        in.rear_brake = 1.0;
        t.wheel[1].locked = true;
        t.wheel[1].slip_ratio = -1.0;
        float peak = 0;
        for (int i = 0; i < 120; ++i) peak = std::max(peak, m.update(t, in, kDt).low_rumble);
        CHECK(peak > base + 0.3f);
        CHECK(m.frame().trigger_rumble_left == 0.f && m.frame().left_trigger.mode == TriggerEffect::Mode::Feedback);
    }
    // surface character
    {
        auto avg = [](Surface s, double speed, double load, float* low, float* high, float* var) {
            HapticsMixer  m;
            BikeTelemetry t = riding(speed, s);
            t.motor_rpm = 0; t.power_kw = 0; t.motor_torque = 0;   // isolate texture from motor hum
            for (auto& w : t.wheel) w.load = load;
            BikeInput in;
            run(m, t, in, 0.3);
            double sl = 0, sh = 0, sh2 = 0;
            const int n = 2400;
            for (int i = 0; i < n; ++i) {
                const HapticsFrame& f = m.update(t, in, kDt);
                sl += f.low_rumble; sh += f.high_rumble; sh2 += double(f.high_rumble) * f.high_rumble;
            }
            *low = float(sl / n); *high = float(sh / n);
            *var = float(sh2 / n - (sh / n) * (sh / n));
        };
        float al, ah, av, gl, gh, gv, ml, mh, mv, wl, wh, wv, pl, ph, pv;
        avg(Surface::DryAsphalt, 12, 650, &al, &ah, &av);
        avg(Surface::Gravel, 12, 650, &gl, &gh, &gv);
        avg(Surface::Mud, 12, 650, &ml, &mh, &mv);
        avg(Surface::Wood, 12, 650, &wl, &wh, &wv);
        avg(Surface::PaintMetal, 12, 650, &pl, &ph, &pv);
        std::printf("  texture @12 m/s (low/high): asphalt %.3f/%.3f gravel %.3f/%.3f mud %.3f/%.3f wood %.3f/%.3f grate %.3f/%.3f\n",
                    al, ah, gl, gh, ml, mh, wl, wh, pl, ph);
        CHECK(gh > 3 * ah && gh > 0.15f);        // gravel is much stronger than asphalt
        CHECK(gv > 10 * mv);                     // gravel chatters, mud is smooth
        CHECK(ml > 3 * mh && ml > 0.1f);         // mud: heavy, low motor
        CHECK(wl > wh);                          // wood: low thrum
        CHECK(ph > 3 * pl && ph > 0.1f);         // grates: buzzy high motor
        CHECK(pv < gv);                          // ... and steadier than gravel
        float sl2, sh2, sv2, hl, hh, hv, zl, zh, zv;
        avg(Surface::Gravel, 3, 650, &sl2, &sh2, &sv2);
        CHECK(sh2 < gh);                         // texture scales with speed
        avg(Surface::Gravel, 12, 200, &hl, &hh, &hv);
        CHECK(hh < 0.6f * gh);                   // ... and wheel load
        avg(Surface::Gravel, 0, 650, &zl, &zh, &zv);
        CHECK(zl == 0.f && zh == 0.f);           // stationary: nothing
    }
    // motor hum: subtle, grows with rpm & power
    {
        HapticsMixer  m;
        BikeTelemetry t;   // wheels off the ground: no texture
        in = {};
        t.motor_rpm = 1000; t.power_kw = 0.5;
        const float lo = run(m, t, in, 0.3).high_rumble;
        t.motor_rpm = 5500; t.power_kw = 6;
        const float hi = run(m, t, in, 0.3).high_rumble;
        CHECK(lo > 0.f && hi > lo && hi <= 0.10f);
    }
    // landing impulse: scales with impact and decays
    {
        auto land = [](double impact, float* peak, float* after) {
            HapticsMixer  m;
            BikeTelemetry t;
            BikeInput     in;
            t.airborne = true;
            run(m, t, in, 0.3);
            t = riding(0.0);   // touch down (no speed: isolates the impulse)
            *peak = 0;
            for (int i = 0; i < 240; ++i) {
                t.landing_impact = impact * std::exp(-i * kDt / 0.25);   // core-side decay
                const HapticsFrame& f = m.update(t, in, kDt);
                CHECK(frame_in_range(f));
                if (i == 0) *peak = f.low_rumble;
                if (i > 0) CHECK(f.low_rumble <= *peak + 1e-6f);
                if (i == 239) *after = f.low_rumble;
            }
        };
        float p_small, a_small, p_big, a_big;
        land(1.5, &p_small, &a_small);
        land(6.0, &p_big, &a_big);
        CHECK(p_small > 0.15f && p_big > 0.9f && p_big > p_small + 0.3f);
        CHECK(a_big < 0.02f && a_small < 0.02f);   // gone after 1 s
    }
    // bottom-out: sharp punch on both motors, faster decay than a landing
    {
        HapticsMixer  m;
        BikeTelemetry t = riding(0.0);
        in = {};
        run(m, t, in, 0.1);
        t.wheel[1].bottomed = true;
        t.wheel[1].bottom_out_force = 6000;
        const HapticsFrame f0 = m.update(t, in, kDt);
        CHECK(f0.high_rumble > 0.6f && f0.low_rumble > 0.5f);
        const HapticsFrame f1 = run(m, t, in, 0.25);   // still flagged bottomed: no re-trigger
        CHECK(f1.high_rumble < 0.02f);
    }
    // tail scrape: gritty (noisy) high rumble
    {
        HapticsMixer  m;
        BikeTelemetry t;
        in = {};
        t.speed = 8; t.wheel[1].grounded = true; t.wheel[1].load = 900; t.wheel[1].surface = Surface::PumpTarmac;
        const float base = run(m, t, in, 0.3).high_rumble;
        t.tail_contact = true;
        t.tail_scrape_speed = 8;
        run(m, t, in, 0.1);
        float mn = 1, mx = 0;
        for (int i = 0; i < 240; ++i) {
            const float h = m.update(t, in, kDt).high_rumble;
            mn = std::min(mn, h); mx = std::max(mx, h);
        }
        CHECK(mn > base + 0.1f && mx - mn > 0.1f);
    }
    // crash: big hit, then silence (rumble 0, triggers Off)
    {
        HapticsMixer  m;
        BikeTelemetry t = riding(15, Surface::Gravel);
        in = {};
        in.throttle = 1;
        t.wheel[1].slip_ratio = 0.6;
        run(m, t, in, 0.5);
        t.crashed = true;
        t.crash_reason = CrashReason::HighSide;
        const HapticsFrame hit = m.update(t, in, kDt);
        CHECK(hit.low_rumble > 0.9f && hit.high_rumble > 0.7f);
        CHECK(hit.right_trigger.mode == TriggerEffect::Mode::Off && hit.left_trigger.mode == TriggerEffect::Mode::Off);
        const HapticsFrame quiet = run(m, t, in, 1.0);
        CHECK(quiet == HapticsFrame{});
        t.crashed = false;   // respawn
        CHECK(run(m, t, in, 0.3).high_rumble > 0.05f);
    }
    // determinism + range over the whole scripted ride, plus hostile inputs
    {
        HapticsMixer a, b;
        BikeTelemetry t;
        std::vector<HapticsFrame> fa, fb;
        int r2 = 0, l2 = 0;
        float land_peak = 0;
        for (int k = 0; k < int(demo::kRideSeconds * 240); ++k) {
            demo::ride(k * kDt, t, in);
            fa.push_back(a.update(t, in, kDt));
            CHECK(frame_in_range(fa.back()));
            r2 += fa.back().right_trigger.mode == TriggerEffect::Mode::Vibration;
            l2 += fa.back().left_trigger.mode == TriggerEffect::Mode::Vibration;
            if (k * kDt >= 9.3 && k * kDt < 9.4) land_peak = std::max(land_peak, fa.back().low_rumble);
        }
        for (int k = 0; k < int(demo::kRideSeconds * 240); ++k) {
            demo::ride(k * kDt, t, in);
            fb.push_back(b.update(t, in, kDt));
        }
        CHECK(fa.size() == fb.size());
        for (size_t i = 0; i < fa.size(); ++i) {   // field-wise exact equality (struct has padding)
            CHECK(fa[i] == fb[i]);
            CHECK(ds_build_common(fa[i]) == ds_build_common(fb[i]));
        }
        CHECK(r2 > 400 && l2 > 40 && land_peak > 0.8f);
        a.reset();
        demo::ride(0.0, t, in);
        CHECK(a.update(t, in, kDt) == fa.front());   // reset() restores the initial state

        HapticsMixer h;
        BikeTelemetry bad = riding(1e9, Surface(200));   // out-of-range enum, absurd speed
        bad.wheel[0].load = INFINITY; bad.wheel[1].slip_ratio = NAN; bad.motor_torque = NAN;
        bad.landing_impact = 1e30; bad.thermal_derate = -5; bad.motor_rpm = -INFINITY; bad.power_kw = NAN;
        bad.tail_contact = true; bad.tail_scrape_speed = NAN; bad.wheel[0].bottomed = true; bad.wheel[0].bottom_out_force = NAN;
        BikeInput bin;
        bin.throttle = 50; bin.front_brake = NAN;
        for (double dt : {kDt, 0.0, -1.0, 5.0, double(NAN)}) CHECK(frame_in_range(h.update(bad, bin, dt)));
        HapticsConfig loud;
        loud.rumble_gain = 10; loud.trigger_gain = 10; loud.texture_gain = 10;
        HapticsMixer l(loud);
        for (int k = 0; k < 2880; ++k) { demo::ride(k * kDt, t, in); CHECK(frame_in_range(l.update(t, in, kDt))); }
    }
    // core v3 kerb strike + game-side events (pulse, grind)
    {
        HapticsMixer h;
        BikeInput in;
        BikeTelemetry t = riding(15.0);
        const HapticsFrame base = run(h, t, in, 1.0);
        t.kerb_strike_count = 1; t.kerb_strike_speed = 1.2; t.kerb_strike_side = 1;
        const HapticsFrame hit = h.update(t, in, kDt);
        CHECK(hit.high_rumble > base.high_rumble + 0.5);        // a sharp knock ...
        CHECK(h.kerb_level() > 0.7);
        const HapticsFrame after = run(h, t, in, 0.5);
        CHECK(std::fabs(after.high_rumble - base.high_rumble) < 0.02);   // ... that is gone in half a second
        CHECK(h.kerb_level() < 0.01);
        BikeTelemetry soft = t; soft.kerb_strike_count = 2; soft.kerb_strike_speed = 0.2;
        h.update(soft, in, kDt);
        CHECK(h.kerb_level() > 0.3 && h.kerb_level() < 0.5);    // scaled by the closing speed
        run(h, soft, in, 0.5);

        // landing verdict pulse: decays with its own time constant, the stronger one wins
        h.pulse(0.9f, 0.4f, 0.20);
        h.pulse(0.3f, 0.3f, 0.05);
        const HapticsFrame p0 = h.update(soft, in, kDt);
        CHECK(p0.low_rumble > base.low_rumble + 0.8);
        const HapticsFrame p1 = run(h, soft, in, 0.2);
        CHECK(p1.low_rumble > base.low_rumble + 0.25 && p1.low_rumble < base.low_rumble + 0.40);   // ~e^-1
        run(h, soft, in, 1.5);
        CHECK(h.event_level() < 0.01);

        // grind: steel = light motor only, concrete = both and stronger; off when released
        auto mean = [&](double seconds) {
            double lo = 0, hi = 0; int n = int(seconds / kDt);
            for (int i = 0; i < n; ++i) { const HapticsFrame f = h.update(soft, in, kDt); lo += f.low_rumble; hi += f.high_rumble; CHECK(frame_in_range(f)); }
            return std::pair<double, double>(lo / n, hi / n);
        };
        const auto none = mean(0.5);
        h.set_grind(1.0f, 0.0f); run(h, soft, in, 0.3);
        const auto steel = mean(1.0);
        h.set_grind(1.0f, 1.0f); run(h, soft, in, 0.3);
        const auto concrete = mean(1.0);
        h.set_grind(0.0f, 1.0f); run(h, soft, in, 0.6);
        const auto off = mean(0.5);
        CHECK(steel.second > none.second + 0.15 && steel.first < none.first + 0.02);
        CHECK(concrete.first > steel.first + 0.12);
        CHECK(std::fabs(off.first - none.first) < 0.01 && std::fabs(off.second - none.second) < 0.01);
        h.pulse(NAN, 2.0f, NAN); h.set_grind(NAN, NAN);
        CHECK(frame_in_range(h.update(soft, in, kDt)));
        h.reset();
        CHECK(h.kerb_level() == 0 && h.event_level() == 0);
    }
    // from_spec normalisation
    {
        BikeSpec spec;
        const HapticsConfig c = HapticsConfig::from_spec(spec);
        CHECK_NEAR(c.ref_motor_rpm, 3600, 1);       // kv 60 * 60 V
        CHECK_NEAR(c.ref_motor_torque, 60.5, 0.5);  // 60/(2 pi 60) * 380 A
        CHECK_NEAR(c.ref_power_kw, 6.6, 0.01);
        CHECK_NEAR(c.ref_wheel_load, (58 + 78) * 9.81 / 2, 0.01);
    }
}

// ------------------------------------------------------------------ synth ---
struct Stats { double rms = 0; float peak = 0; float peak_l = 0, peak_r = 0; double rms_l = 0, rms_r = 0; };
static Stats measure(const std::vector<float>& buf) {
    Stats s;
    double sl = 0, sr = 0;
    for (size_t i = 0; i + 1 < buf.size(); i += 2) {
        const float l = buf[i], r = buf[i + 1];
        CHECK(std::isfinite(l) && std::isfinite(r));
        CHECK(std::fpclassify(l) != FP_SUBNORMAL && std::fpclassify(r) != FP_SUBNORMAL);
        CHECK(std::fabs(l) <= 1.0f && std::fabs(r) <= 1.0f);
        s.peak_l = std::max(s.peak_l, std::fabs(l));
        s.peak_r = std::max(s.peak_r, std::fabs(r));
        sl += double(l) * l; sr += double(r) * r;
    }
    const double n = double(buf.size() / 2);
    s.rms_l = std::sqrt(sl / n); s.rms_r = std::sqrt(sr / n);
    s.rms = std::sqrt((sl + sr) / (2 * n));
    s.peak = std::max(s.peak_l, s.peak_r);
    return s;
}
// renders `seconds` in odd-sized blocks (exercises block splitting); returns the last `keep` seconds
static std::vector<float> render(AudioSynth& s, double seconds, int sr = 48000, double keep = -1) {
    const int total = int(seconds * sr);
    std::vector<float> all(size_t(total) * 2);
    int done = 0, k = 0;
    static const int sizes[] = {256, 1, 37, 512, 64, 1024, 5};
    while (done < total) {
        const int n = std::min(sizes[k++ % 7], total - done);
        s.render(all.data() + 2 * size_t(done), n, sr);
        done += n;
    }
    if (keep > 0 && keep < seconds) all.erase(all.begin(), all.end() - 2 * ptrdiff_t(keep * sr));
    return all;
}
// fundamental estimate by normalised autocorrelation (left channel), Hz
static double pitch(const std::vector<float>& buf, int sr, double fmin, double fmax) {
    std::vector<double> x;
    for (size_t i = 0; i < buf.size(); i += 2) x.push_back(buf[i]);
    const int n = int(x.size());
    const int lag_min = int(sr / fmax), lag_max = int(sr / fmin);
    CHECK(n > 4 * lag_max);
    const int win = n - lag_max;
    std::vector<double> ac(size_t(lag_max) + 1, 0.0);
    double best = 0;
    for (int lag = lag_min; lag <= lag_max; ++lag) {
        double a = 0;
        for (int i = 0; i < win; ++i) a += x[size_t(i)] * x[size_t(i + lag)];
        ac[size_t(lag)] = a;
        best = std::max(best, a);
    }
    // highest point of the FIRST region near the global maximum = the true
    // period (not a multiple of it, and not a ripple from the PWM partial)
    int lag = lag_min + 1;
    while (lag < lag_max && ac[size_t(lag)] <= 0.9 * best) ++lag;
    int top = lag;
    for (; lag < lag_max && ac[size_t(lag)] > 0.9 * best; ++lag)
        if (ac[size_t(lag)] > ac[size_t(top)]) top = lag;
    if (top > lag_min && top < lag_max) {
        const double d = ac[size_t(top - 1)] - 2 * ac[size_t(top)] + ac[size_t(top + 1)];
        const double frac = d != 0 ? 0.5 * (ac[size_t(top - 1)] - ac[size_t(top + 1)]) / d : 0.0;
        return sr / (top + frac);
    }
    return 0;
}

static void test_synth() {
    BikeInput in;
    // stopped + idle -> silent-ish (also from a cold start)
    {
        AudioSynth    s;
        BikeTelemetry t;
        t.wheel[0].grounded = t.wheel[1].grounded = true;
        t.wheel[0].load = t.wheel[1].load = 650;
        s.set_state(t, in);
        const Stats st = measure(render(s, 1.0));
        std::printf("  idle: peak %.2e\n", st.peak);
        CHECK(st.peak < 1e-4f);
    }
    // riding -> clearly audible, bounded; then stop -> decays back to silence
    {
        AudioSynth    s;
        BikeTelemetry t = riding(14);
        in = {};
        in.throttle = 0.8;
        s.set_state(t, in);
        const Stats st = measure(render(s, 2.0, 48000, 1.0));
        std::printf("  riding 14 m/s asphalt: rms %.3f peak %.3f\n", st.rms, st.peak);
        CHECK(st.rms > 0.02 && st.peak < 0.99f);
        BikeTelemetry stop;
        stop.wheel[0].grounded = stop.wheel[1].grounded = true;
        in = {};
        s.set_state(stop, in);
        const Stats q = measure(render(s, 2.0, 48000, 0.5));
        CHECK(q.peak < 1e-4f);
    }
    // motor pitch follows rpm (pole pairs 4: f = rpm * 4 / 60)
    {
        SynthConfig c;
        c.pole_pairs = 4;
        c.mid_drive = false;   // no gear mesh partial: pure motor voice
        double f[3];
        const double rpms[3] = {1500, 3000, 4500};
        for (int i = 0; i < 3; ++i) {
            AudioSynth    s(c);
            BikeTelemetry t;   // wheels in the air, no speed: motor only
            t.motor_rpm = rpms[i];
            t.motor_torque = 30;
            t.power_kw = 3;
            s.set_state(t, in);
            const auto buf = render(s, 1.0, 48000, 0.5);
            CHECK(measure(buf).rms > 0.02);
            f[i] = pitch(buf, 48000, 40, 1000);
        }
        std::printf("  motor pitch: %.1f / %.1f / %.1f Hz at 1500 / 3000 / 4500 rpm (expect 100 / 200 / 300)\n", f[0], f[1], f[2]);
        CHECK_NEAR(f[0], 100, 1);
        CHECK_NEAR(f[1], 200, 2);
        CHECK_NEAR(f[2], 300, 3);
        // pole-pair count is honoured
        c.pole_pairs = 8;
        AudioSynth    s(c);
        BikeTelemetry t;
        t.motor_rpm = 1500; t.motor_torque = 30; t.power_kw = 3;
        s.set_state(t, in);
        CHECK_NEAR(pitch(render(s, 1.0, 48000, 0.5), 48000, 40, 1000), 200, 6);
    }
    // louder / brighter with torque; regen changes the timbre; mid-drive adds mesh whine
    {
        auto motor = [&](double torque, bool mid) {
            SynthConfig c;
            c.mid_drive = mid;
            AudioSynth    s(c);
            BikeTelemetry t;
            t.motor_rpm = 3000; t.motor_torque = torque; t.power_kw = torque * 0.31;
            s.set_state(t, in);
            return render(s, 1.0, 48000, 0.5);
        };
        const auto lo = motor(5, false), hi = motor(55, false), rg = motor(-55, false), md = motor(55, true);
        CHECK(measure(hi).rms > 2 * measure(lo).rms);
        double diff = 0;
        for (size_t i = 0; i < hi.size(); ++i) diff += std::fabs(hi[i] - rg[i]);
        CHECK(diff / double(hi.size()) > 0.01);       // regen is not the same waveform
        CHECK(measure(md).rms > measure(hi).rms);     // gear whine adds energy
    }
    // tyre / surface / wind voices respond
    {
        auto coast = [&](double v, Surface surf, double slip_ratio = 0, double slip_angle = 0) {
            AudioSynth    s;
            BikeTelemetry t = riding(v, surf);
            t.motor_rpm = 0; t.motor_torque = 0; t.power_kw = 0;
            for (auto& w : t.wheel) { w.slip_ratio = slip_ratio; w.slip_angle = slip_angle; w.grip_usage = slip_angle != 0 || slip_ratio != 0 ? 1.0 : 0.3; }
            s.set_state(t, in);
            return measure(render(s, 1.5, 48000, 1.0)).rms;
        };
        const double a5 = coast(5, Surface::DryAsphalt), a25 = coast(25, Surface::DryAsphalt);
        const double g12 = coast(12, Surface::Gravel), a12 = coast(12, Surface::DryAsphalt), w12 = coast(12, Surface::WetAsphalt);
        const double drift = coast(12, Surface::DryAsphalt, 0, 0.35), skid = coast(12, Surface::DryAsphalt, -0.9, 0);
        std::printf("  coast rms: asphalt 5 m/s %.4f, 12 %.4f, 25 %.4f | gravel 12 %.4f | wet 12 %.4f | drift %.4f | skid %.4f\n",
                    a5, a12, a25, g12, w12, drift, skid);
        CHECK(a5 > 1e-3 && a25 > 2 * a5);
        CHECK(g12 > 1.3 * a12);
        CHECK(w12 > 1.1 * a12);            // wet hiss
        CHECK(drift > 1.5 * a12 && skid > 1.5 * a12);   // scrub / squeal
    }
    // one-shot events add energy: landing thump, bottom-out thunk, chain slap, crash
    {
        auto burst = [&](int which) {
            AudioSynth    s;
            BikeTelemetry t;
            in = {};
            s.set_state(t, in);
            render(s, 0.1);
            switch (which) {
                case 0: t.landing_impact = 6; break;
                case 1: t.wheel[1].bottomed = true; t.wheel[1].bottom_out_force = 5000; break;
                case 2: t.wheel[1].susp_velocity = 3.0; break;
                case 3: t.crashed = true; break;
                case 4: t.speed = 5; in.throttle = 1.0; break;   // throttle snap -> driveline lash (speed alone is silent: airborne)
            }
            s.set_state(t, in);
            const Stats head = measure(render(s, 0.15));
            const Stats tail = measure(render(s, 3.0, 48000, 0.5));
            CHECK(which == 4 || tail.peak < 1e-3f);   // one-shots die away
            return head.peak;
        };
        const float land = burst(0), thunk = burst(1), slap = burst(2), crash = burst(3), lash = burst(4);
        std::printf("  one-shot peaks: landing %.2f bottom-out %.2f chain %.2f crash %.2f throttle-lash %.2f\n", land, thunk, slap, crash, lash);
        CHECK(land > 0.3f && thunk > 0.2f && slap > 0.05f && crash > 0.4f && lash > 0.03f);
    }
    // tail scrape + light brake squeal
    {
        AudioSynth    s;
        BikeTelemetry t;
        in = {};
        t.tail_contact = true; t.tail_scrape_speed = 9;
        s.set_state(t, in);
        CHECK(measure(render(s, 0.5, 48000, 0.25)).rms > 0.02);
        AudioSynth    b;
        BikeTelemetry tb = riding(2.5);
        tb.motor_rpm = 0; tb.motor_torque = 0; tb.power_kw = 0;
        b.set_state(tb, in);
        const double quiet = measure(render(b, 0.5, 48000, 0.25)).rms;
        in.front_brake = 0.9;
        b.set_state(tb, in);
        const double sq = measure(render(b, 0.5, 48000, 0.25)).rms;
        CHECK(sq > quiet * 1.2 && sq < 0.1);   // audible but light
        in = {};
    }
    // sirens: gain + pan, all modes, off -> silence
    {
        AudioSynth    s;
        BikeTelemetry t;
        s.set_state(t, in);
        s.set_siren(0, SirenMode::Wail, 0.8f, -1.f);
        Stats st = measure(render(s, 1.0, 48000, 0.5));
        CHECK(st.rms_l > 0.05 && st.rms_r < 0.02 * st.rms_l);
        s.set_siren(0, SirenMode::Yelp, 0.8f, 1.f);
        st = measure(render(s, 1.0, 48000, 0.5));
        CHECK(st.rms_r > 0.05 && st.rms_l < 0.02 * st.rms_r);
        s.set_siren(0, SirenMode::HiLo, 0.4f, 0.f);
        st = measure(render(s, 1.0, 48000, 0.5));
        CHECK(st.rms_l > 0.02 && std::fabs(st.rms_l - st.rms_r) < 0.1 * st.rms_l);
        bool hi_seen = false, lo_seen = false;   // two-tone: both pitches appear within one cycle
        for (int i = 0; i < 14; ++i) {
            const double f = pitch(render(s, 0.1), 48000, 300, 900);
            hi_seen |= std::fabs(f - 610) < 15;
            lo_seen |= std::fabs(f - 460) < 15;
        }
        CHECK(hi_seen && lo_seen);
        s.set_siren(0, SirenMode::Off, 0, 0);
        s.set_siren(-1, SirenMode::Wail, 1, 0);   // out of range: ignored
        s.set_siren(99, SirenMode::Wail, 1, 0);
        CHECK(measure(render(s, 1.0, 48000, 0.3)).peak < 1e-4f);
    }
    // bounded under abuse: everything maxed, 4 sirens, master x4, NaN telemetry, odd sample rates
    {
        for (int sr : {22050, 44100, 48000, 96000}) {
            SynthConfig c;
            c.master_gain = 4; c.motor_gain = 4; c.tyre_gain = 4; c.wind_gain = 4; c.fx_gain = 4;
            AudioSynth s(c);
            s.set_master_gain(100.f);
            for (int i = 0; i < AudioSynth::kMaxSirens; ++i) s.set_siren(i, SirenMode(1 + i % 3), 1.f, float(i) - 1.5f);
            BikeTelemetry t = riding(60, Surface::Gravel);
            t.motor_rpm = 20000; t.motor_torque = 500; t.power_kw = 100;
            t.tail_contact = true; t.tail_scrape_speed = 40; t.landing_impact = 30; t.crashed = true;
            for (auto& w : t.wheel) { w.slip_ratio = 3; w.slip_angle = 1; w.grip_usage = 2; w.load = 1e5; w.bottomed = true; w.bottom_out_force = 1e6; w.susp_velocity = 20; }
            in = {};
            in.throttle = 1; in.front_brake = 1;
            s.set_state(t, in);
            const Stats st = measure(render(s, 0.5, sr));
            CHECK(st.peak <= 1.0f && st.peak > 0.5f);
            t.motor_rpm = NAN; t.speed = INFINITY; t.motor_torque = -INFINITY; t.wheel[0].load = NAN; t.wheel[1].slip_angle = NAN;
            t.landing_impact = NAN; t.tail_scrape_speed = NAN; t.wheel[0].surface = Surface(250);
            s.set_master_gain(NAN);
            s.set_state(t, in);
            measure(render(s, 0.25, sr));   // CHECKs finite / bounded inside
            s.set_master_gain(1.f);
            s.reset();
            for (int i = 0; i < AudioSynth::kMaxSirens; ++i) s.set_siren(i, SirenMode::Off, 0, 0);
            CHECK(measure(render(s, 0.25, sr)).peak < 1e-4f);
        }
        AudioSynth s;
        float tiny[8] = {1, 1, 1, 1, 1, 1, 1, 1};
        s.render(tiny, 0, 48000);            // no-op
        s.render(nullptr, 16, 48000);        // no-op
        CHECK(tiny[0] == 1);
        s.render(tiny, 4, 100);              // unsupported rate -> zeros
        CHECK(tiny[0] == 0 && tiny[7] == 0);
    }
    // scripted ride: bounded, non-silent, deterministic
    {
        auto ride = [] {
            AudioSynth    s;
            BikeTelemetry t;
            BikeInput     in;
            std::vector<float> all(size_t(demo::kRideSeconds * 48000) * 2);
            for (int k = 0; k < int(demo::kRideSeconds * 240); ++k) {
                demo::ride(k * kDt, t, in);
                s.set_state(t, in);
                s.render(all.data() + size_t(k) * 400, 200, 48000);
            }
            return all;
        };
        const auto a = ride(), b = ride();
        const Stats st = measure(a);
        std::printf("  scripted ride: rms %.3f peak %.3f\n", st.rms, st.peak);
        CHECK(st.rms > 0.03 && st.peak <= 1.0f);
        CHECK(std::memcmp(a.data(), b.data(), a.size() * sizeof(float)) == 0);
    }
    // lock-free handoff: physics thread hammering set_state while audio renders
    {
        AudioSynth        s;
        std::atomic<bool> stop{false};
        std::thread producer([&] {
            BikeTelemetry t;
            BikeInput     in;
            long k = 0;
            while (!stop.load(std::memory_order_relaxed)) {
                demo::ride(std::fmod(k++ * 0.003, demo::kRideSeconds), t, in);
                s.set_state(t, in);
                s.set_siren(int(k & 3), SirenMode(k % 4), 0.3f, 0.f);
            }
        });
        std::vector<float> buf(512);
        for (int i = 0; i < 2000; ++i) {
            s.render(buf.data(), 256, 48000);
            for (float v : buf) CHECK(std::isfinite(v) && std::fabs(v) <= 1.0f);
        }
        stop = true;
        producer.join();
    }
    // from_spec
    {
        BikeSpec spec;
        CHECK(SynthConfig::from_spec(spec).mid_drive && SynthConfig::from_spec(spec).pole_pairs == 4);
        spec.power.drive = DriveType::RearHub;
        CHECK(!SynthConfig::from_spec(spec).mid_drive && SynthConfig::from_spec(spec).pole_pairs == 23);
    }
}

static void bench_synth() {
    AudioSynth    s;
    BikeTelemetry t;
    BikeInput     in;
    const int sr = 48000, block = 256, seconds = 20;
    std::vector<float> buf(size_t(block) * 2);
    s.set_siren(0, SirenMode::Wail, 0.3f, -0.5f);
    s.set_siren(1, SirenMode::Yelp, 0.3f, 0.5f);
    double worst = 1e9;
    for (int rep = 0; rep < 3; ++rep) {   // best of 3: the build machine is shared
        const auto t0 = std::chrono::steady_clock::now();
        const int blocks = seconds * sr / block;
        for (int b = 0; b < blocks; ++b) {
            // new telemetry every block: all voices busy, events firing
            demo::ride(std::fmod(b * double(block) / sr, demo::kRideSeconds), t, in);
            s.set_state(t, in);
            s.render(buf.data(), block, sr);
        }
        worst = std::min(worst, std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count());
    }
    const double pct = 100.0 * worst / seconds;
    std::printf("  BENCH render+set_state: %d s of 48 kHz stereo (2 sirens on) in %.1f ms -> %.2f %% of one core, %.0f ns/frame\n",
                seconds, worst * 1e3, pct, worst * 1e9 / (double(seconds) * sr));
#if defined(__OPTIMIZE__) && !defined(__SANITIZE_THREAD__) && !defined(__SANITIZE_ADDRESS__)
    if (!std::getenv("EBIKE_BENCH_NO_ASSERT")) CHECK(pct < 2.0);   // target from the spec
#else
    std::printf("  (unoptimised / sanitizer build: 2 %% target not enforced)\n");
#endif
}

int main() {
    struct { const char* name; void (*fn)(); } tests[] = {
        {"crc32", test_crc},          {"trigger blocks", test_trigger_blocks}, {"reports", test_reports},
        {"pacer", test_pacer},        {"discovery", test_discovery},           {"device (pipe)", test_device},
        {"haptics mixer", test_mixer}, {"audio synth", test_synth},            {"synth benchmark", bench_synth},
    };
    for (auto& t : tests) {
        std::printf("[ RUN ] %s\n", t.name);
        std::fflush(stdout);
        t.fn();
        std::printf("[  OK ] %s\n", t.name);
    }
    std::printf("ebike_feedback_tests: all passed (%d checks)\n", g_checks);
    return 0;
}
