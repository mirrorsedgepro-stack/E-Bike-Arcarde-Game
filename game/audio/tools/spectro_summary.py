#!/usr/bin/env python3
"""Objective analysis of the WAVs written by render_audio_preview.gd.

    python3 game/audio/tools/spectro_summary.py build/audio_preview [--json out.json]

Needs numpy only. Nobody listens here: every figure is a measurement, and the
flags at the end of a line are thresholds picked from common mixing practice,
not a judgement by ear.

Per sound (one loop period, or the whole one-shot):
  peak, RMS, crest factor, A-weighted level, DC, samples at full scale and
  the longest flat top (clipping), spectral centroid, energy share per band
  (BANDS), the harsh 2-5 kHz share, the share above 8 kHz and the share in
  the top 10 % below Nyquist (naive saw / square aliasing piles up there).
Loops additionally:
  seam: the sample step across the wrap and the slope (2nd difference) step,
  both as a ratio to the 99.9th percentile inside the loop (a click is a
  ratio well above 1), the level step between the last and first 20 ms, and
  a spectral click check (high-band energy of a short window on the wrap
  against the same window everywhere else in the loop);
  pitch range: the same band shares with the spectrum moved up by the
  highest pitch scale the game plays the loop at, and the share that would
  fold above the mixer's Nyquist.
Long renders: motor pitch tracking per drive type (monotonic, ratio against
the model's pitch scale), load steps, the ride mix (limiter, masking) and the
loudness table (balance.csv: every source at its mix gain, dB(A)).
"""
import csv
import json
import sys
import wave
from pathlib import Path

import numpy as np

BANDS = [(0, 150), (150, 500), (500, 2000), (2000, 5000), (5000, 8000), (8000, 1e9)]
MIX_NYQUIST = 22050.0          # the engine mixes at 44.1 or 48 kHz


def read(path):
    with wave.open(str(path), "rb") as w:
        assert w.getsampwidth() == 2, path
        rate = w.getframerate()
        x = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2").astype(np.float64) / 32767.0
        if w.getnchannels() == 2:
            x = x.reshape(-1, 2).mean(axis=1)
    return x, rate


def a_weight(freq):
    """Linear A-weighting gain per frequency."""
    f2 = np.maximum(freq, 1e-3) ** 2
    ra = (12194.0 ** 2 * f2 ** 2) / ((f2 + 20.6 ** 2) * np.sqrt((f2 + 107.7 ** 2) * (f2 + 737.9 ** 2)) * (f2 + 12194.0 ** 2))
    return ra * 10 ** (2.0 / 20.0)


def db(v):
    return 20.0 * np.log10(max(float(v), 1e-9))


def line_spectrum(x, rate):
    """Power per bin of a rectangular-window FFT, scaled so the sum equals mean(x^2)."""
    n = len(x)
    spec = np.abs(np.fft.rfft(x)) ** 2
    spec[1:] *= 2.0
    if n % 2 == 0:
        spec[-1] *= 0.5
    spec /= float(n) * n
    return np.fft.rfftfreq(n, 1.0 / rate), spec


def shares(freq, power, shift=1.0):
    f = freq[1:] * shift
    p = power[1:]
    total = p.sum() + 1e-30
    return [float(p[(f >= lo) & (f < hi)].sum() / total) for lo, hi in BANDS]


def describe(x, rate, pitch_max=1.0):
    n = len(x)
    out = {}
    peak = float(np.abs(x).max())
    rms = float(np.sqrt(np.mean(x ** 2)))
    out["sec"] = n / rate
    out["peak"] = peak
    out["rms_db"] = db(rms)
    out["crest_db"] = db(peak) - db(rms)
    out["dc"] = float(x.mean())
    out["full_scale"] = int((np.abs(x) >= 0.999).sum())
    # longest run of identical samples near the peak: a clipped (flat) top
    near = np.abs(x) >= 0.98 * peak
    same = np.concatenate(([False], np.diff(x) == 0.0)) & near
    run = best = 0
    for s in same:
        run = run + 1 if s else 0
        best = max(best, run)
    out["flat_top"] = int(best + 1 if best else 0)
    freq, power = line_spectrum(x, rate)
    total = power[1:].sum() + 1e-30
    out["centroid"] = float((freq[1:] * power[1:]).sum() / total)
    out["dba"] = 10.0 * np.log10(float((power[1:] * a_weight(freq[1:]) ** 2).sum()) + 1e-18)
    sh = shares(freq, power)
    out["bands"] = sh
    out["harsh"] = sh[3]
    out["above_8k"] = sh[5]
    out["near_nyquist"] = float(power[freq >= 0.9 * rate / 2].sum() / total)
    if pitch_max != 1.0:
        shp = shares(freq, power, pitch_max)
        out["pitch_max"] = pitch_max
        out["harsh_at_max"] = shp[3]
        out["above_5k_at_max"] = shp[4] + shp[5]
        out["above_8k_at_max"] = shp[5]
        out["centroid_at_max"] = out["centroid"] * pitch_max
        out["dba_at_max"] = 10.0 * np.log10(float((power[1:] * a_weight(freq[1:] * pitch_max) ** 2).sum()) + 1e-18)
        out["folds_at_max"] = float(power[freq * pitch_max > MIX_NYQUIST].sum() / total)
    return out


def seam(x, rate):
    """Click checks on one loop period (the wrap joins x[-1] to x[0])."""
    n = len(x)
    out = {}
    d = np.abs(np.diff(x))
    out["step_ratio"] = float(abs(x[0] - x[-1]) / (np.percentile(d, 99.9) + 1e-9))
    xw = np.concatenate((x[-2:], x, x[:2]))
    d2 = np.abs(np.diff(xw, 2))                    # d2[i] is centred on xw[i + 1] = x[i - 1]
    wrap = max(d2[0], d2[1], d2[-1], d2[-2])       # the four that straddle the join
    out["slope_ratio"] = float(wrap / (np.percentile(d2[2:-2], 99.9) + 1e-9))
    k = max(8, int(rate * 0.02))
    out["level_step_db"] = db(np.sqrt(np.mean(x[:k] ** 2)) + 1e-9) - db(np.sqrt(np.mean(x[-k:] ** 2)) + 1e-9)
    # Spectral click: energy above rate/4 in a 64-sample Hann window on the
    # wrap against the same measure in every other window of the loop.
    w = 64
    if n >= w * 8:
        win = np.hanning(w)
        rolled = np.roll(x, w // 2)                # the join now sits in the middle of the first window
        hop = w // 4
        count = (n - w) // hop
        idx = np.arange(w)[None, :] + hop * np.arange(count)[:, None]
        mags = np.abs(np.fft.rfft(rolled[idx] * win, axis=1)) ** 2
        hi = mags[:, w // 4:].sum(axis=1)
        out["click_ratio"] = float(hi[0] / (np.percentile(hi[2:], 99.0) + 1e-12))
    else:
        out["click_ratio"] = 0.0
    return out


def flags(m, loop, rhythmic=False):
    f = []
    if m["full_scale"] or m["flat_top"] >= 3:
        f.append("CLIP")
    if abs(m["dc"]) > 0.003:
        f.append("DC")
    if loop:
        if m["seam"]["step_ratio"] > 1.5 or m["seam"]["slope_ratio"] > 2.0 or m["seam"]["click_ratio"] > 2.0:
            f.append("SEAM")
        if abs(m["seam"]["level_step_db"]) > 6.0 and m["crest_db"] < 14.0 and not rhythmic:
            f.append("LEVELSTEP")
    if m.get("harsh_at_max", m["harsh"]) > 0.5 and m["rms_db"] > -16.0:
        f.append("HARSH")
    if m["near_nyquist"] > 0.02:
        f.append("NYQUIST")
    if m.get("folds_at_max", 0.0) > 0.001:
        f.append("FOLDS")
    return f


def frames(x, rate, seconds):
    n = int(rate * seconds)
    for i in range(0, len(x) - n + 1, n):
        seg = x[i:i + n]
        rms = float(np.sqrt(np.mean(seg ** 2)))
        if rms < 1e-4:
            yield i / rate, rms, 0.0, 0.0
            continue
        win = np.hanning(n)
        mag = np.abs(np.fft.rfft(seg * win))
        freq = np.fft.rfftfreq(n, 1.0 / rate)
        p = mag ** 2
        yield i / rate, rms, float((freq * p).sum() / (p.sum() + 1e-20)), float(freq[int(np.argmax(mag[1:])) + 1])


def sounds(root, manifest, report):
    print("bands (Hz): <150 | 150-500 | 500-2k | 2-5k | 5-8k | >8k.   'at max' = spectrum moved up by the highest pitch scale used in game")
    print("%-18s %5s %5s %6s %5s %6s %7s %6s  %-29s %5s  %s" % (
        "sound", "sec", "peak", "rms dB", "crest", "dB(A)", "dc", "centr", "band shares %", "nyq%", "loop seam (step / slope / click ratio, level step dB) | at max pitch"))
    for name in sorted(manifest):
        info = manifest[name]
        path = root / "sounds" / (name + ".wav")
        if not path.exists():
            continue
        x, rate = read(path)
        loop = bool(info["loop"])
        period = int(info["samples"])
        x = x[:period]
        m = describe(x, rate, float(info.get("pitch_max", 1.0)))
        tail = ""
        if loop:
            m["seam"] = seam(x, rate)
            s = m["seam"]
            tail = "seam %.2f / %.2f / %.2f, %+.1f dB" % (s["step_ratio"], s["slope_ratio"], s["click_ratio"], s["level_step_db"])
        if "pitch_max" in m:
            tail += " | x%.2f: centroid %5.0f Hz, 2-5k %2.0f%%, >5k %2.0f%%, >8k %2.0f%%, %+.1f dB(A), folds %.2f%%" % (
                m["pitch_max"], m["centroid_at_max"], 100 * m["harsh_at_max"], 100 * m["above_5k_at_max"], 100 * m["above_8k_at_max"],
                m["dba_at_max"] - m["dba"], 100 * m["folds_at_max"])
        fl = flags(m, loop, name.startswith("music_"))      # a beat on the first sample is not a seam fault
        m["flags"] = fl
        report["sounds"][name] = m
        print("%-18s %5.2f %5.3f %6.1f %5.1f %6.1f %+7.4f %6.0f  %s %5.2f  %s%s" % (
            name, m["sec"], m["peak"], m["rms_db"], m["crest_db"], m["dba"], m["dc"], m["centroid"],
            " ".join("%4.0f" % (100 * s) for s in m["bands"]), 100 * m["near_nyquist"], tail,
            ("   << " + " ".join(fl)) if fl else ""))


def motor_tracks(root, report):
    path = root / "motor_tracks.csv"
    if not path.exists():
        return
    rows = list(csv.DictReader(open(path)))
    print("\nmotor pitch tracking (model pitch scale against the strongest spectral line of the rendered run-up)")
    for kind in ["hub", "mid", "hv"]:
        wav = root / ("motor_%s.wav" % kind)
        if not wav.exists():
            continue
        x, rate = read(wav)
        mine = [r for r in rows if r["kind"] == kind and r["phase"] == "runup"]
        n = int(rate * 0.25)
        pts = []
        for r in mine:
            t = float(r["t"])
            i = int(t * rate)
            seg = x[i:i + n]
            if len(seg) < n or np.sqrt(np.mean(seg ** 2)) < 1e-3:
                continue
            mag = np.abs(np.fft.rfft(seg * np.hanning(n)))
            freq = np.fft.rfftfreq(n, 1.0 / rate)
            mag[freq > 4500.0] = 0.0               # not the PWM carrier
            pts.append((float(r["kmh"]), float(r["rpm"]), float(r["pitch"]), float(freq[int(np.argmax(mag[1:])) + 1])))
        if len(pts) < 3:
            continue
        pitch = np.array([p[2] for p in pts])
        dom = np.array([p[3] for p in pts])
        mono_model = bool(np.all(np.diff(pitch) > 0))
        # the strongest line may hop between partials: compare each line with pitch x the loop's partials instead
        ratio = dom / pitch
        base = np.median(ratio)
        hops = int((np.abs(ratio / base - 1.0) > 0.08).sum())
        mono_dom = bool(np.all(np.diff(dom[np.abs(ratio / base - 1.0) <= 0.08]) >= -1.0 / 0.25))
        print("  %-3s  %5.1f -> %5.1f km/h, rpm %5.0f -> %5.0f, pitch %.2f -> %.2f (monotonic: %s), strongest line %4.0f -> %4.0f Hz (line / pitch = %.0f Hz, %d of %d windows on another partial, monotonic on the main one: %s)" % (
            kind, pts[0][0], pts[-1][0], pts[0][1], pts[-1][1], pitch[0], pitch[-1], mono_model, dom[0], dom[-1], base, hops, len(pts), mono_dom))
        report["motor"][kind] = {"pitch_from": float(pitch[0]), "pitch_to": float(pitch[-1]), "monotonic": mono_model and mono_dom,
                                 "line_from_hz": float(dom[0]), "line_to_hz": float(dom[-1])}
    print("\nmotor load steps at a steady speed (2 s each): level and brightness per segment")
    for kind in ["hub", "mid", "hv"]:
        wav = root / ("motor_%s_load.wav" % kind)
        if not wav.exists():
            continue
        x, rate = read(wav)
        seg = len(x) // 4
        line = []
        res = {}
        for k, label in enumerate(["coast", "half throttle", "full throttle", "regen"]):
            part = x[k * seg + seg // 4:(k + 1) * seg]        # skip the slew
            m = describe(part, rate)
            line.append("%s %.1f dB / %.1f dB(A) / %4.0f Hz" % (label, m["rms_db"], m["dba"], m["centroid"]))
            res[label] = {"rms_db": m["rms_db"], "dba": m["dba"], "centroid": m["centroid"]}
        print("  %-3s  %s" % (kind, "  |  ".join(line)))
        report["motor_load"][kind] = res


def long_renders(root, report):
    for name in ["motor_hub", "motor_mid", "motor_hv", "siren_pass", "ride_mix", "ride_mix_music"]:
        path = root / (name + ".wav")
        if not path.exists():
            continue
        x, rate = read(path)
        print("\n%s: per 0.5 s  (time, rms, centroid Hz, strongest line Hz)" % name)
        row = []
        for t, rms, c, d in frames(x, rate, 0.5):
            row.append("%4.1f s %.3f %5.0f %5.0f" % (t, rms, c, d))
        for i in range(0, len(row), 4):
            print("   " + "   |   ".join(row[i:i + 4]))
        m = describe(x, rate)
        print("  peak %.3f  rms %.1f dB  %.1f dB(A)  crest %.1f dB  dc %+.5f  samples at full scale: %d  2-5 kHz share %.0f %%" % (
            m["peak"], m["rms_db"], m["dba"], m["crest_db"], m["dc"], m["full_scale"], 100 * m["harsh"]))
        report["renders"][name] = {k: m[k] for k in ["peak", "rms_db", "dba", "crest_db", "dc", "full_scale", "harsh", "centroid"]}


def ride_layers(root, report):
    """Which layer carries the ride: per-stem level of the 20 s mix."""
    stems = sorted((root / "stems").glob("*.wav")) if (root / "stems").exists() else []
    if not stems:
        return
    print("\nride mix stems (the same 20 s, one layer each): rms dB, dB(A), share of the summed stem power, seconds it is the loudest stem")
    data = {}
    rate = 0
    for p in stems:
        data[p.stem], rate = read(p)
    names = list(data)
    n = min(len(v) for v in data.values())
    win = int(rate * 0.25)
    pw = np.array([[np.mean(data[k][i:i + win] ** 2) for i in range(0, n - win + 1, win)] for k in names])
    lead = np.argmax(pw, axis=0)
    total = sum(np.mean(v[:n] ** 2) for v in data.values()) + 1e-20
    for k, name in enumerate(names):
        m = describe(data[name][:n], rate)
        share = float(np.mean(data[name][:n] ** 2) / total)
        secs = float((lead == k).sum() * 0.25)
        print("  %-10s %6.1f dB %6.1f dB(A)  %5.1f %% of the power  loudest for %4.1f s" % (name, m["rms_db"], m["dba"], 100 * share, secs))
        report["stems"][name] = {"rms_db": m["rms_db"], "dba": m["dba"], "share": share, "lead_s": secs}


def balance(root, manifest, report):
    path = root / "balance.csv"
    if not path.exists():
        return
    cache = {}

    def level(sound, gain, pitch):
        if sound not in cache:
            x, rate = read(root / "sounds" / (sound + ".wav"))
            x = x[:int(manifest[sound]["samples"])]
            cache[sound] = line_spectrum(x, rate)
        freq, power = cache[sound]
        lin = float(power[1:].sum())
        aw = float((power[1:] * a_weight(freq[1:] * pitch) ** 2).sum())
        return 10 * np.log10(lin * gain * gain + 1e-18), 10 * np.log10(aw * gain * gain + 1e-18)

    print("\nloudness table (every source at the gain the game gives it; dBFS RMS / dB(A)-weighted; 'sum' = power sum of the scenario)")
    scen = {}
    for r in csv.DictReader(open(path)):
        scen.setdefault(r["scenario"], []).append(r)
    for name, rows in scen.items():
        parts = []
        tot = 0.0
        tot_a = 0.0
        res = {}
        for r in rows:
            g = float(r["gain"])
            if g <= 0.0 or r["sound"] not in manifest:
                continue
            lin, aw = level(r["sound"], g, float(r["pitch"]))
            tot += 10 ** (lin / 10)
            tot_a += 10 ** (aw / 10)
            parts.append("%s %.1f/%.1f" % (r["source"], lin, aw))
            res[r["source"]] = {"db": lin, "dba": aw}
        res["sum"] = {"db": 10 * np.log10(tot + 1e-18), "dba": 10 * np.log10(tot_a + 1e-18)}
        report["balance"][name] = res
        print("  %-26s sum %6.1f/%6.1f   %s" % (name, res["sum"]["db"], res["sum"]["dba"], "  ".join(parts)))


def main():
    argv = sys.argv[1:]
    out_json = None
    if "--json" in argv:
        i = argv.index("--json")
        out_json = argv[i + 1]
        del argv[i:i + 2]
    root = Path(argv[0] if argv else "build/audio_preview")
    report = {"sounds": {}, "motor": {}, "motor_load": {}, "renders": {}, "stems": {}, "balance": {}}
    mpath = root / "sounds" / "manifest.json"
    manifest = json.load(open(mpath)) if mpath.exists() else {}
    if not manifest:
        print("no sounds/manifest.json: run render_audio_preview.gd first")
    sounds(root, manifest, report)
    motor_tracks(root, report)
    long_renders(root, report)
    ride_layers(root, report)
    balance(root, manifest, report)
    flagged = {k: v["flags"] for k, v in report["sounds"].items() if v["flags"]}
    print("\nflagged sounds: %s" % (flagged if flagged else "none"))
    if out_json:
        json.dump(report, open(out_json, "w"), indent=1)


if __name__ == "__main__":
    main()
