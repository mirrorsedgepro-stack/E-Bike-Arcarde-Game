#!/usr/bin/env python3
"""Spectrogram summary of the WAVs written by render_audio_preview.gd.

    python3 game/audio/tools/spectro_summary.py build/audio_preview

Needs numpy only. Per file: peak, RMS, DC, spectral centroid, the strongest
spectral peak, energy share per band, and the largest sample-to-sample jump at
each loop repeat compared with the 99.9th percentile jump inside the loop
(a seam click shows up as a ratio well above 1). For the long renders it also
prints centroid and dominant frequency per half second, which is where "the
motor pitch rises" and "the siren alternates" become visible.
"""
import sys
import wave
from pathlib import Path

import numpy as np

BANDS = [(0, 150), (150, 500), (500, 1500), (1500, 4000), (4000, 12000)]


def read(path):
    with wave.open(str(path), "rb") as w:
        assert w.getsampwidth() == 2 and w.getnchannels() == 1, path
        rate = w.getframerate()
        x = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float64) / 32767.0
    return x, rate


def spectrum(x, rate):
    # Short one-shots are all onset: a Hann window would hide exactly that part.
    win = np.hanning(len(x)) if len(x) > rate else np.ones(len(x))
    mag = np.abs(np.fft.rfft(x * win))
    freq = np.fft.rfftfreq(len(x), 1.0 / rate)
    return freq, mag


def describe(x, rate):
    freq, mag = spectrum(x, rate)
    power = mag ** 2
    total = power.sum() + 1e-20
    centroid = float((freq * power).sum() / total)
    dominant = float(freq[int(np.argmax(mag[1:])) + 1])
    shares = [float(power[(freq >= lo) & (freq < hi)].sum() / total) for lo, hi in BANDS]
    return centroid, dominant, shares


def frames(x, rate, seconds):
    n = int(rate * seconds)
    for i in range(0, len(x) - n + 1, n):
        seg = x[i:i + n]
        rms = float(np.sqrt(np.mean(seg ** 2)))
        if rms < 1e-4:
            yield i / rate, rms, 0.0, 0.0
            continue
        c, d, _ = describe(seg, rate)
        yield i / rate, rms, c, d


def seam_ratio(x, period):
    """Largest jump across the loop joins / 99.9th percentile jump elsewhere."""
    d = np.abs(np.diff(x))
    joins = np.arange(period - 1, len(d), period)
    if len(joins) == 0:
        return 0.0
    inside = np.delete(d, joins)
    return float(d[joins].max() / (np.percentile(inside, 99.9) + 1e-9))


def main():
    root = Path(sys.argv[1] if len(sys.argv) > 1 else "build/audio_preview")
    print("bands:", " ".join("%d-%d" % b for b in BANDS), "Hz")
    print("%-20s %6s %6s %6s %8s %8s  %-29s %s" % ("sound", "sec", "peak", "rms", "centroid", "dominant", "energy share per band", "seam"))
    for path in sorted((root / "sounds").glob("*.wav")):
        x, rate = read(path)
        c, d, shares = describe(x, rate)
        # A loop was written repeated: find its period as the smallest exact repeat.
        seam = ""
        for reps in range(2, 40):
            if len(x) % reps == 0:
                p = len(x) // reps
                if np.array_equal(x[:p], x[p:2 * p]):
                    seam = "seam x%.2f" % seam_ratio(x, p)
        print("%-20s %6.2f %6.3f %6.3f %8.0f %8.0f  %s %s" % (
            path.stem, len(x) / rate, np.abs(x).max(), np.sqrt(np.mean(x ** 2)), c, d,
            " ".join("%4.0f%%" % (100 * s) for s in shares), seam))
    for name in ["motor_hub", "motor_mid", "motor_hv", "siren_pass", "ride_mix"]:
        path = root / (name + ".wav")
        if not path.exists():
            continue
        x, rate = read(path)
        print("\n%s: per 0.5 s  (time, rms, centroid Hz, dominant Hz)" % name)
        row = []
        for t, rms, c, d in frames(x, rate, 0.5):
            row.append("%4.1f s %.3f %5.0f %5.0f" % (t, rms, c, d))
        for i in range(0, len(row), 4):
            print("   " + "   |   ".join(row[i:i + 4]))
        if name == "siren_pass":
            print("  dominant frequency every 0.1 s (Hz):")
            dom = ["%4.0f" % d for _, _, _, d in frames(x, rate, 0.1)]
            for i in range(0, len(dom), 20):
                print("   " + " ".join(dom[i:i + 20]))
        print("  peak %.3f  dc %+.5f  samples at full scale: %d" % (np.abs(x).max(), x.mean(), int((np.abs(x) >= 0.999).sum())))


if __name__ == "__main__":
    main()
