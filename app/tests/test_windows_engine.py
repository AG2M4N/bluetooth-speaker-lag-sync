#!/usr/bin/env python3
"""
Tests for the Windows audio path using simulated sound devices, so they run on
any OS (and in CI, where Windows runners have no audio hardware).

  python app/tests/test_windows_engine.py
"""
import sys
import threading
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import bluetooth_lag_sync as b  # noqa: E402

RATE, BLOCK = b.RATE, b.BLOCK
HEAD_MS = b.HEADROOM / RATE * 1000  # fixed safety margin added to every delay
failures = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + (f"  ({detail})" if detail else ""))
    if not cond:
        failures.append(name)


def measured_delay(out):
    """Input is a ramp (sample value = input frame index); delay = output index - value."""
    v = out[:, 0]
    idx = np.nonzero(v > 0)[0]
    if len(idx) < 100:
        return None
    tail = idx[-2000:]
    return float(np.median(tail - v[tail]))


def run_line(target_ms, seconds, in_rate=RATE, jitter=True, change_at=None, new_ms=None):
    """Drive a DelayLine like the engine does: producer at in_rate, consumer at RATE."""
    rng = np.random.default_rng(3)
    line = b.DelayLine()
    line.set_delay_ms(target_ms)
    produced, consumed, outs = 0.0, 0, []
    counter = 1
    steps = int(seconds * RATE / BLOCK)
    for step in range(steps):
        if change_at is not None and step == int(change_at * RATE / BLOCK):
            line.set_delay_ms(new_ms)
        # Producer: in_rate frames per second, delivered in uneven bursts.
        produced += BLOCK * in_rate / RATE
        while produced >= BLOCK:
            burst = BLOCK
            if jitter and rng.random() < 0.15:  # thread scheduling hiccup: two blocks at once
                burst = 2 * BLOCK if produced >= 2 * BLOCK else BLOCK
            vals = np.arange(counter, counter + burst, dtype=np.float32)
            line.push(np.column_stack([vals, vals]))
            counter += burst
            produced -= burst
        outs.append(line.pull(BLOCK))
        consumed += BLOCK
    return np.concatenate(outs)


# ── DelayLine
for ms in (0, 59, 212, 376):
    out = run_line(ms, 8)
    d = measured_delay(out)
    got = None if d is None else d / RATE * 1000 - HEAD_MS
    check(f"delay line holds {ms} ms", got is not None and abs(got - ms) < 15, f"{got and round(got, 1)} ms")

for ppm in (+300, -300):  # clocks far worse than real hardware (typically < 100 ppm)
    out = run_line(150, 30, in_rate=RATE * (1 + ppm / 1e6))
    got = measured_delay(out) / RATE * 1000 - HEAD_MS
    check(f"absorbs {ppm:+} ppm clock drift", abs(got - 150) < 15, f"{round(got, 1)} ms after 30 s")

out = run_line(100, 12, change_at=4, new_ms=250)
got = measured_delay(out) / RATE * 1000 - HEAD_MS
check("follows a delay increase", abs(got - 250) < 15, f"{round(got, 1)} ms")
out = run_line(300, 12, change_at=4, new_ms=80)
got = measured_delay(out) / RATE * 1000 - HEAD_MS
check("follows a delay decrease", abs(got - 80) < 15, f"{round(got, 1)} ms")

out = run_line(120, 6)
vals = out[:, 0][out[:, 0] > 0]
steps = np.diff(vals[len(vals) // 2:])
check("steady state plays samples in order", np.all(steps >= 0) and np.mean(steps == 1) > 0.97,
      f"{np.mean(steps == 1) * 100:.1f}% exact steps")


# ── WinEngine with simulated devices
class FakeRecorder:
    def __init__(self, src):
        self.src = src

    def __enter__(self):
        return self

    def __exit__(self, *a):
        pass

    def record(self, numframes):
        time.sleep(numframes / RATE)  # real-time pacing
        with self.src.lock:
            vals = np.arange(self.src.counter, self.src.counter + numframes, dtype=np.float32)
            self.src.counter += numframes
        return np.column_stack([vals, vals])


class FakePlayer:
    def __init__(self, spk):
        self.spk = spk

    def __enter__(self):
        return self

    def __exit__(self, *a):
        pass

    def play(self, data):
        time.sleep(len(data) / RATE)
        self.spk.played.append((time.monotonic(), np.array(data, copy=True)))


class FakeSpeaker:
    def __init__(self, sid, name):
        self.id, self.name, self.played = sid, name, []

    def player(self, samplerate, channels=2, blocksize=None):
        return FakePlayer(self)


class FakeLoopback:
    def __init__(self):
        self.lock = threading.Lock()
        self.counter = 1

    def recorder(self, samplerate, channels=2, blocksize=None):
        return FakeRecorder(self)


class FakeSoundcard:
    def __init__(self):
        self.speakers = [FakeSpeaker("bt", "Headphones (Echo Dot-2HA)"),
                         FakeSpeaker("rt", "Speakers (Realtek(R) Audio)"),
                         FakeSpeaker("hd", "LG TV (NVIDIA High Definition Audio)")]
        self.loop = FakeLoopback()

    def default_speaker(self):
        return self.speakers[0]

    def all_speakers(self):
        return self.speakers

    def get_microphone(self, id, include_loopback=False):
        assert include_loopback and id == "bt"
        return self.loop


sc = FakeSoundcard()
eng = b.WinEngine(sc=sc)
check("reference is the default speaker", eng.reference == "bt")
eng.set_routes({"bt": 0, "rt": 200, "hd": 0})
eng.set_speaker_volume("hd", 50)
time.sleep(1.5)
check("engine healthy", eng.healthy(), eng.error or "")
check("default speaker gets no copy (only the silent keep-alive)",
      all(not np.any(d) for _, d in sc.speakers[0].played))
rt = np.concatenate([d for _, d in sc.speakers[1].played])
hd = np.concatenate([d for _, d in sc.speakers[2].played])
d_rt = measured_delay(rt)
d_hd = measured_delay(hd * 2)
check("Realtek copy delayed ~200 ms", d_rt is not None and abs(d_rt / RATE * 1000 - HEAD_MS - 200) < 40,
      f"{d_rt and round(d_rt / RATE * 1000 - HEAD_MS)} ms")
check("TV copy close to 0 ms", d_hd is not None and abs(d_hd / RATE * 1000 - HEAD_MS) < 40,
      f"{d_hd and round(d_hd / RATE * 1000 - HEAD_MS)} ms")
nz = hd[hd[:, 0] > 0]
check("volume applied (50%)", len(nz) and abs(np.median(nz[-500:, 0] / np.round(nz[-500:, 0] * 2)) - 0.5) < 0.01)
eng.set_routes({"rt": 200})
time.sleep(0.4)
n_hd = len(sc.speakers[2].played)
time.sleep(0.4)
check("removing a speaker stops its copy", len(sc.speakers[2].played) == n_hd)
eng.stop()
time.sleep(0.2)
check("stop() ends every thread", not eng.running and all(not t.is_alive() for t in eng.threads))

# ── auto-match maths for Windows (target delayed by shifts; default speaker plays directly)
rng = np.random.default_rng(11)


def synth(arrivals, seconds=2.4):
    r = rng.uniform(-0.01, 0.01, int(seconds * RATE)).astype(np.float32)
    c = b.chirp()
    for t, a in arrivals:
        s = int(t * RATE)
        r[s:s + len(c)] += c[:len(r) - s] * a
    return r


for need in (40, 180, 310):  # default speaker is `need` ms slower than the copy path
    trials = []
    for shift in b.SHIFTS_MS:
        for _ in range(b.REPEATS):
            trials.append((shift, b.measure_gap(synth([(0.6 + need / 1000, .4), (0.6 + shift / 1000, .3)]))))
    est = b.solve_offset(trials)
    check(f"windows auto-match finds {need} ms", est is not None and abs(est - need) < 3, f"{est and round(est, 1)}")

check("speaker type guesses", [b._guess_bus(s.name) for s in sc.speakers] == ["bluetooth", "pci", "hdmi"])

print("\nALL PASS" if not failures else f"\n{len(failures)} FAILED")
sys.exit(1 if failures else 0)
