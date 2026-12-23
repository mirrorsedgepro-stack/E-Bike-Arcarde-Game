// DualSenseDevice — hidraw discovery and paced, non-blocking output.
#include <ebike/feedback/dualsense.hpp>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <thread>

#include <dirent.h>
#include <fcntl.h>
#include <linux/hidraw.h>
#include <sys/ioctl.h>
#include <unistd.h>

namespace ebike::feedback {
namespace {

double now_seconds() {
    using namespace std::chrono;
    return duration<double>(steady_clock::now().time_since_epoch()).count();
}

bool read_small_file(const std::string& path, std::string& out) {
    out.clear();
    int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    char buf[1024];
    for (;;) {
        ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n > 0) { out.append(buf, static_cast<size_t>(n)); if (out.size() > 16384) break; continue; }
        if (n < 0 && errno == EINTR) continue;
        break;
    }
    ::close(fd);
    return true;
}

}  // namespace

// --------------------------------------------------------------- discovery --
bool parse_dualsense_uevent(std::string_view text, DualSenseInfo& out) {
    // Lines of interest:
    //   HID_ID=0003:0000054C:00000CE6      (bus:vendor:product, hex)
    //   HID_NAME=Sony Interactive Entertainment DualSense Wireless Controller
    bool have_id = false;
    unsigned long bus = 0, vid = 0, pid = 0;
    std::string name;
    size_t pos = 0;
    while (pos < text.size()) {
        size_t eol = text.find('\n', pos);
        if (eol == std::string_view::npos) eol = text.size();
        std::string_view line = text.substr(pos, eol - pos);
        pos = eol + 1;
        if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
        if (line.rfind("HID_ID=", 0) == 0) {
            std::string v(line.substr(7));
            char* end = nullptr;
            bus = std::strtoul(v.c_str(), &end, 16);
            if (!end || *end != ':') continue;
            vid = std::strtoul(end + 1, &end, 16);
            if (!end || *end != ':') continue;
            pid = std::strtoul(end + 1, &end, 16);
            have_id = true;
        } else if (line.rfind("HID_NAME=", 0) == 0) {
            name.assign(line.substr(9));
        }
    }
    if (!have_id || vid != kSonyVendorId) return false;
    if (pid != kDualSensePid && pid != kDualSenseEdgePid) return false;
    if (bus != 0x0003 && bus != 0x0005) return false;   // BUS_USB / BUS_BLUETOOTH
    out.vendor = static_cast<uint16_t>(vid);
    out.product = static_cast<uint16_t>(pid);
    out.bluetooth = bus == 0x0005;
    out.edge = pid == kDualSenseEdgePid;
    out.hid_name = name;
    return true;
}

std::vector<DualSenseInfo> discover_dualsense(const std::string& sysfs_root, const std::string& dev_root) {
    std::vector<DualSenseInfo> found;
    DIR* d = ::opendir(sysfs_root.c_str());
    if (!d) return found;
    std::vector<std::string> names;
    while (dirent* e = ::readdir(d)) {
        if (std::strncmp(e->d_name, "hidraw", 6) == 0) names.emplace_back(e->d_name);
    }
    ::closedir(d);
    // deterministic order: hidraw0, hidraw1, ... hidraw10
    std::sort(names.begin(), names.end(), [](const std::string& a, const std::string& b) {
        return a.size() != b.size() ? a.size() < b.size() : a < b;
    });
    std::string text;
    for (const std::string& n : names) {
        if (!read_small_file(sysfs_root + "/" + n + "/device/uevent", text)) continue;
        DualSenseInfo info;
        if (!parse_dualsense_uevent(text, info)) continue;
        info.hidraw_name = n;
        info.dev_path = dev_root + "/" + n;
        found.push_back(std::move(info));
    }
    return found;
}

// ------------------------------------------------------------------ worker --
struct DualSenseDevice::Worker {
    std::thread             thread;
    std::mutex              m;
    std::condition_variable cv;
    HapticsFrame            latest;
    bool                    dirty = false;
    bool                    stop = false;
};

DualSenseDevice::DualSenseDevice() = default;
DualSenseDevice::~DualSenseDevice() { close(); }

DualSenseDevice::Stats DualSenseDevice::stats() const {
    return {n_written_.load(std::memory_order_relaxed), n_retry_.load(std::memory_order_relaxed),
            n_error_.load(std::memory_order_relaxed)};
}

bool DualSenseDevice::open(const DualSenseInfo& info, const Options& opt) {
    close();
    int fd = ::open(info.dev_path.c_str(), O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        last_errno_.store(errno, std::memory_order_relaxed);   // EACCES -> udev rule missing
        return false;
    }
    info_ = info;
    firmware_ = 0;
    if (opt.query_firmware) {
        // Feature report 0x20 (64 bytes): firmware "update version" is the LE16
        // at offset 44 (hid-playstation: update_version, SDL: firmware_version).
        uint8_t buf[64] = {0};
        buf[0] = 0x20;
        int n = ::ioctl(fd, HIDIOCGFEATURE(sizeof(buf)), buf);
        if (n >= 46) firmware_ = static_cast<uint16_t>(buf[44] | (buf[45] << 8));
    }
    // Same rule as SDL 3.4: Edge, unknown, or >= 2.24 -> "v2" rumble flag.
    // (The kernel uses >= 2.21; the legacy flag is honoured by all firmware.)
    report_opt_ = {};
    report_opt_.vibration_v2 = info.edge || firmware_ == 0 || firmware_ >= 0x0224;
    return start(fd, opt);
}

bool DualSenseDevice::open_first(const Options& opt) {
    int err = ENODEV;
    for (const DualSenseInfo& info : discover_dualsense()) {
        if (open(info, opt)) return true;
        err = last_error();
    }
    last_errno_.store(err, std::memory_order_relaxed);
    return false;
}

bool DualSenseDevice::open_fd(int fd, bool bluetooth, bool vibration_v2, const Options& opt) {
    close();
    if (fd < 0) { last_errno_.store(EBADF, std::memory_order_relaxed); return false; }
    info_ = {};
    info_.bluetooth = bluetooth;
    firmware_ = 0;
    report_opt_ = {};
    report_opt_.vibration_v2 = vibration_v2;
    return start(fd, opt);
}

bool DualSenseDevice::start(int fd, const Options& opt) {
    fd_ = fd;
    opt_ = opt;
    report_opt_.rumble = opt.rumble;
    report_opt_.triggers = opt.triggers;
    report_opt_.trigger_encoding = opt.trigger_encoding;
    pacer_ = DsReportPacer(opt.pacing);
    seq_ = 0;
    consecutive_errors_ = 0;
    last_errno_.store(0, std::memory_order_relaxed);
    connected_.store(true, std::memory_order_release);
    if (opt.threaded) {
        worker_ = new Worker;
        Worker* w = worker_;
        w->thread = std::thread([this, w] {
            const auto tick = std::chrono::duration<double>(std::max(opt_.pacing.min_interval, 0.001));
            bool have = false;
            HapticsFrame f;
            for (;;) {
                {
                    std::unique_lock<std::mutex> lk(w->m);
                    w->cv.wait_for(lk, std::chrono::milliseconds(100), [w] { return w->stop || w->dirty; });
                    if (w->stop) break;
                    if (w->dirty) { f = w->latest; w->dirty = false; have = true; }
                }
                if (!connected_.load(std::memory_order_acquire)) break;
                if (have) pump(f, now_seconds());
                std::this_thread::sleep_for(tick);   // hard cap on the write rate
            }
        });
    }
    return true;
}

void DualSenseDevice::close() {
    if (worker_) {
        {
            std::lock_guard<std::mutex> lk(worker_->m);
            worker_->stop = true;
        }
        worker_->cv.notify_all();
        if (worker_->thread.joinable()) worker_->thread.join();
        delete worker_;
        worker_ = nullptr;
    }
    if (fd_ >= 0) {
        if (connected_.load(std::memory_order_acquire)) {
            // Restore: triggers Off, motors 0. A few short retries, never loops forever.
            const HapticsFrame rest{};
            for (int i = 0; i < 5; ++i) {
                int r = write_frame(rest);
                if (r != 0) break;
                ::usleep(2000);
            }
        }
        ::close(fd_);
        fd_ = -1;
    }
    connected_.store(false, std::memory_order_release);
    pacer_.reset();
}

void DualSenseDevice::submit(const HapticsFrame& frame) {
    if (!connected_.load(std::memory_order_acquire)) return;
    if (worker_) {
        {
            // Held only for a ~50-byte copy; the worker never holds it across I/O.
            std::lock_guard<std::mutex> lk(worker_->m);
            worker_->latest = frame;
            worker_->dirty = true;
        }
        worker_->cv.notify_one();
    } else {
        pump(frame, now_seconds());
    }
}

void DualSenseDevice::pump(const HapticsFrame& f, double now) {
    const DsCommon c = ds_build_common(f, report_opt_);
    if (!pacer_.should_send(c, now)) return;
    if (write_frame(f) == 1) pacer_.mark_sent(c, now);
}

void DualSenseDevice::mark_dead(int err) {
    last_errno_.store(err, std::memory_order_relaxed);
    connected_.store(false, std::memory_order_release);   // fd is closed later by close()
}

int DualSenseDevice::write_frame(const HapticsFrame& f) {
    if (fd_ < 0) return -1;
    const DsCommon c = ds_build_common(f, report_opt_);
    ssize_t n;
    size_t  want;
    if (info_.bluetooth) {
        const DsBtReport r = ds_wrap_bt(c, seq_);
        want = r.size();
        n = ::write(fd_, r.data(), r.size());
    } else {
        const DsUsbReport r = ds_wrap_usb(c);
        want = r.size();
        n = ::write(fd_, r.data(), r.size());
    }
    if (n == static_cast<ssize_t>(want)) {
        seq_ = static_cast<uint8_t>((seq_ + 1) & 0x0F);
        consecutive_errors_ = 0;
        n_written_.fetch_add(1, std::memory_order_relaxed);
        return 1;
    }
    const int err = n < 0 ? errno : EIO;
    if (err == EAGAIN || err == EWOULDBLOCK || err == EINTR || err == EBUSY) {
        n_retry_.fetch_add(1, std::memory_order_relaxed);
        return 0;   // try again on the next submit / worker tick
    }
    n_error_.fetch_add(1, std::memory_order_relaxed);
    const bool gone = err == ENODEV || err == ENXIO || err == EPIPE || err == ENOTCONN ||
                      err == ESHUTDOWN || err == EBADF;
    if (gone || ++consecutive_errors_ >= 8) {   // hot-unplug, or persistent EIO
        mark_dead(err);
        return -1;
    }
    last_errno_.store(err, std::memory_order_relaxed);
    return 0;
}

}  // namespace ebike::feedback
