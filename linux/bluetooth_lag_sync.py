#!/usr/bin/env python3
"""
Bluetooth Lag Sync for Linux: play your computer's sound on several speakers at
once (built-in, Bluetooth, USB, HDMI) and keep them in sync.

How it works (PipeWire):
  * A virtual sink "Bluetooth-Lag-Sync" becomes the default output, so apps play into it.
  * For every selected speaker, a pw-loopback copies the virtual sink's audio to
    that speaker with its own delay. PipeWire handles clock drift between devices.
  * Faster speakers get a longer delay so they line up with the slowest one.
  * Auto-match plays a chirp through pairs of speakers and listens with the mic to
    measure how far apart they are.

Requirements: PipeWire with pipewire-pulse, pactl/parec/paplay (pulseaudio-utils),
pw-loopback (pipewire-bin), python3-numpy, and python3-tk for the window.

Usage:
  bluetooth_lag_sync.py              open the window
  bluetooth_lag_sync.py --list       list speakers and microphones
  bluetooth_lag_sync.py --match      auto-match the enabled speakers (or --speakers a,b)
  bluetooth_lag_sync.py --headless   run with saved settings until Ctrl+C
  bluetooth_lag_sync.py --selftest   check the signal processing (no audio needed)
"""
from __future__ import annotations

import argparse
import atexit
import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import wave
from dataclasses import dataclass
from pathlib import Path

try:
    import numpy as np
except ImportError:  # reported nicely in main()
    np = None

APP = "bluetooth-lag-sync"
VERSION = "1.0.0"
VSINK = "bt_lag_sync"
VSINK_DESC = "Bluetooth-Lag-Sync"
RATE = 48_000
SHIFTS_MS = (0, 300, 600)   # reference-speaker delays used while measuring
REPEATS = 2                 # chirps per shift
MAX_DELAY_MS = 1000


class SyncError(Exception):
    pass


# ───────────────────────────── signal processing ─────────────────────────────

def chirp(rate: int = RATE, duration: float = 0.05):
    """1→8 kHz linear sweep with a Hann window: gives a sharp correlation peak."""
    n = int(duration * rate)
    t = np.arange(n) / rate
    f0, f1 = 1_000.0, 8_000.0
    phase = 2 * np.pi * (f0 * t + (f1 - f0) / (2 * duration) * t * t)
    window = 0.5 - 0.5 * np.cos(2 * np.pi * np.arange(n) / (n - 1))
    return (np.sin(phase) * window).astype(np.float32)


def envelope(rec, rate: int = RATE):
    """Matched-filter output (via FFT), smoothed over 1 ms."""
    tpl = chirp(rate)
    p = len(tpl)
    if len(rec) < 4 * p:
        return None
    n = len(rec) - p + 1
    nfft = 1 << int(np.ceil(np.log2(len(rec) + p)))
    corr = np.fft.irfft(np.fft.rfft(rec, nfft) * np.conj(np.fft.rfft(tpl, nfft)), nfft)[:n]
    w = max(1, rate // 1000)
    return np.convolve(np.abs(corr), np.ones(w) / w)[:n]


def measure_gap(rec, rate: int = RATE, min_ms: float = 60, max_ms: float = 1300):
    """Gap in ms between the two loudest arrivals of the chirp, or None."""
    env = envelope(np.asarray(rec, dtype=np.float32), rate)
    if env is None:
        return None
    mean = float(env.mean())
    first = int(env.argmax())
    p1 = float(env[first])
    if p1 <= mean * 8:
        return None
    guard = int(0.06 * rate)  # ignore room reflections right after the first arrival
    masked = env.copy()
    masked[max(0, first - guard):first + guard] = 0
    second = int(masked.argmax())
    p2 = float(masked[second])
    if p2 <= p1 * 0.12 or p2 <= mean * 6:
        return None
    gap = abs(second - first) / rate * 1000
    return gap if min_ms <= gap <= max_ms else None


def heard(rec, rate: int = RATE) -> bool:
    env = envelope(np.asarray(rec, dtype=np.float32), rate)
    return env is not None and float(env.max()) > float(env.mean()) * 8


def solve_offset(trials, tol: float = 10, min_shifts: int = 2):
    """
    Each trial is (shift_ms, gap_ms|None): the reference speaker was delayed by
    shift_ms and the mic heard the two speakers gap_ms apart. The target speaker's
    lag relative to the reference, d, satisfies |d - shift| = gap, so d = shift ± gap.
    The right d is the one that agrees across different shifts.
    """
    cands = []
    for i, (shift, gap) in enumerate(trials):
        if gap is not None:
            cands += [(shift + gap, shift, i), (shift - gap, shift, i)]
    best = None
    for c, _, _ in cands:
        near = {}
        for v, s, i in cands:
            if abs(v - c) <= tol and (i not in near or abs(v - c) < abs(near[i][0] - c)):
                near[i] = (v, s)
        shifts = {s for _, s in near.values()}
        score = (len(shifts), len(near))
        if len(shifts) >= min_shifts and (best is None or score > best[0]):
            best = (score, sum(v for v, _ in near.values()) / len(near))
    return None if best is None else best[1]


def align(lags: dict) -> dict:
    """Delay each speaker needs so all of them line up with the slowest one."""
    slowest = max(lags.values())
    return {k: float(round(slowest - v)) for k, v in lags.items()}


def write_chirp_wav(path, rate: int = RATE, lead: float = 0.6, tail: float = 1.6):
    """Lead-in + chirp + tail. Faint noise keeps Bluetooth links from idling."""
    rng = np.random.default_rng(1)
    pcm = np.concatenate([
        rng.uniform(-5e-4, 5e-4, int(lead * rate)),
        chirp(rate) * 0.9,
        rng.uniform(-5e-4, 5e-4, int(tail * rate)),
    ])
    data = (np.clip(pcm, -1, 1) * 32767).astype("<i2").tobytes()
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(data)


# ───────────────────────────── PipeWire / Pulse helpers ─────────────────────────────

def run(*args, check: bool = True) -> str:
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=15)
    except FileNotFoundError:
        raise SyncError(f"'{args[0]}' is not installed")
    except subprocess.TimeoutExpired:
        raise SyncError(f"'{' '.join(args)}' timed out")
    if check and r.returncode != 0:
        raise SyncError(f"{' '.join(args)}: {(r.stderr or r.stdout).strip()}")
    return r.stdout


INSTALL_HINT = ("Install them with:\n"
                "  Debian/Ubuntu: sudo apt install pipewire-pulse pulseaudio-utils pipewire-bin python3-numpy python3-tk\n"
                "  Fedora:        sudo dnf install pipewire-pulseaudio pulseaudio-utils pipewire-utils python3-numpy python3-tkinter\n"
                "  Arch:          sudo pacman -S pipewire-pulse libpulse pipewire python-numpy tk")


def check_requirements():
    missing = [c for c in ("pactl", "pw-loopback", "parec", "paplay") if not shutil.which(c)]
    if missing:
        raise SyncError(f"Missing tools: {', '.join(missing)}.\n{INSTALL_HINT}")
    if "PipeWire" not in run("pactl", "info", check=False):
        raise SyncError("Bluetooth Lag Sync needs PipeWire (with pipewire-pulse). "
                        "This system seems to be running plain PulseAudio.")
    h = subprocess.run(["pw-loopback", "--help"], capture_output=True, text=True)
    if "--delay" not in (h.stdout + h.stderr):
        raise SyncError("Your PipeWire is too old: pw-loopback has no --delay option. Update to PipeWire 0.3.70 or newer.")


@dataclass
class Speaker:
    name: str
    description: str
    bus: str = ""

    @property
    def is_bluetooth(self) -> bool:
        return self.bus == "bluetooth" or self.name.startswith("bluez_")

    @property
    def is_builtin(self) -> bool:
        return self.bus == "pci"

    @property
    def kind(self) -> str:
        return "Bluetooth" if self.is_bluetooth else "Built-in" if self.is_builtin else (self.bus.upper() or "Speaker")


def list_sinks() -> list:
    try:
        data = json.loads(run("pactl", "-f", "json", "list", "sinks"))
        out = [Speaker(d["name"], d.get("description") or d["name"],
                       (d.get("properties") or {}).get("device.bus", "")) for d in data]
    except (SyncError, ValueError, KeyError, TypeError):
        out = []
        for block in re.split(r"\n(?=Sink #)", run("pactl", "list", "sinks")):
            name = re.search(r"^\s*Name: (.+)$", block, re.M)
            if not name:
                continue
            desc = re.search(r"^\s*Description: (.+)$", block, re.M)
            bus = re.search(r'device\.bus = "([^"]*)"', block)
            out.append(Speaker(name.group(1).strip(), desc.group(1).strip() if desc else name.group(1).strip(),
                               bus.group(1) if bus else ""))
    return [s for s in out if s.name != VSINK]


def list_sources() -> list:
    names = [l.split("\t")[1] for l in run("pactl", "list", "short", "sources").splitlines() if "\t" in l]
    return [n for n in names if not n.endswith(".monitor")] + [n for n in names if n.endswith(".monitor")]


def _info_field(field: str):
    m = re.search(rf"^{field}: (.+)$", run("pactl", "info", check=False), re.M)
    return m.group(1).strip() if m else None


def default_sink():
    out = run("pactl", "get-default-sink", check=False).strip()
    return out or _info_field("Default Sink")


def default_source():
    out = run("pactl", "get-default-source", check=False).strip()
    return out or _info_field("Default Source")


def set_volume(sink: str, percent: float):
    run("pactl", "set-sink-volume", sink, f"{int(round(percent))}%", check=False)


# ───────────────────────────── sync engine ─────────────────────────────

class Engine:
    """Owns the virtual sink and one delayed pw-loopback per speaker."""

    def __init__(self):
        self.module = None
        self.prev_default = None
        self.loops = {}          # sink -> (delay_ms, Popen)
        self.lock = threading.RLock()
        atexit.register(self.stop)

    @property
    def running(self) -> bool:
        return self.module is not None

    def _ensure_vsink(self):
        if self.module is not None:
            return
        # Clean up after a crashed run.
        for line in run("pactl", "list", "short", "modules", check=False).splitlines():
            parts = line.split("\t")
            if len(parts) >= 3 and f"sink_name={VSINK}" in parts[2]:
                run("pactl", "unload-module", parts[0], check=False)
        prev = default_sink()
        self.prev_default = prev if prev and prev != VSINK else None
        self.module = run("pactl", "load-module", "module-null-sink", f"sink_name={VSINK}",
                          f"sink_properties=device.description={VSINK_DESC}").strip()
        for _ in range(20):  # wait until the sink exists
            if VSINK in run("pactl", "list", "short", "sinks", check=False):
                break
            time.sleep(0.1)
        run("pactl", "set-default-sink", VSINK, check=False)

    def _spawn(self, sink: str, delay_ms: float):
        safe = re.sub(r"[^A-Za-z0-9_.-]", "_", sink)
        args = ["pw-loopback", "-n", f"{APP}-{safe}",
                "-C", VSINK, "--capture-props", "{ stream.capture.sink=true node.dont-reconnect=true }",
                "-P", sink, "--playback-props", "{ node.dont-reconnect=true }",
                "-d", f"{max(0.0, delay_ms) / 1000:.4f}"]
        return subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)

    @staticmethod
    def _kill(p):
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(1.5)
            except subprocess.TimeoutExpired:
                p.kill()

    def set_routes(self, routes: dict):
        """routes: {sink_name: delay_ms}. Starts, restarts or stops loopbacks as needed."""
        with self.lock:
            self._ensure_vsink()
            for sink in list(self.loops):
                if sink not in routes:
                    self._kill(self.loops.pop(sink)[1])
            started = []
            for sink, d in routes.items():
                d = min(MAX_DELAY_MS, max(0.0, float(d)))
                cur = self.loops.get(sink)
                if cur and abs(cur[0] - d) < 0.5 and cur[1].poll() is None:
                    continue
                if cur:
                    self._kill(cur[1])
                self.loops[sink] = (d, self._spawn(sink, d))
                started.append(sink)
            if started:
                time.sleep(0.4)
                for sink in started:
                    p = self.loops[sink][1]
                    if p.poll() is not None:
                        err = (p.stderr.read() if p.stderr else "").strip()
                        self.loops.pop(sink)
                        raise SyncError(f"Couldn't route audio to {sink}: {err or 'pw-loopback exited'}")

    def stop(self):
        with self.lock:
            for _, p in self.loops.values():
                self._kill(p)
            self.loops.clear()
            if self.module is not None:
                if self.prev_default and self.prev_default in run("pactl", "list", "short", "sinks", check=False):
                    run("pactl", "set-default-sink", self.prev_default, check=False)
                run("pactl", "unload-module", self.module, check=False)
                self.module = None


class DemoEngine(Engine):
    """Does nothing; used by --demo to try the window without touching audio."""

    def __init__(self):
        super().__init__()
        self._on = False

    @property
    def running(self) -> bool:
        return self._on

    def set_routes(self, routes):
        self._on = True

    def stop(self):
        self._on = False


class Recorder:
    def __init__(self, source: str):
        self.proc = subprocess.Popen(
            ["parec", "-d", source, "--raw", "--format=float32le", f"--rate={RATE}", "--channels=1",
             "--latency-msec=20"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.buf = bytearray()
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _read(self):
        while True:
            chunk = self.proc.stdout.read1(16384) if hasattr(self.proc.stdout, "read1") else self.proc.stdout.read(16384)
            if not chunk:
                break
            self.buf += chunk

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(2)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        self.thread.join(2)
        n = len(self.buf) // 4 * 4
        return np.frombuffer(bytes(self.buf[:n]), dtype="<f4")


def record_chirp(mic: str, wav: Path):
    """Plays the chirp into the virtual sink and returns what the mic heard."""
    rec = Recorder(mic)
    time.sleep(0.3)
    run("paplay", "-d", VSINK, str(wav))
    time.sleep(0.3)
    return rec.stop()


def auto_match(engine: Engine, speakers: list, mic: str, progress=print) -> dict:
    """
    Measures every speaker's lag relative to the first one. Each other speaker is
    paired with the reference; the reference is delayed by several known shifts so
    the two arrivals never overlap and we can tell which is which.
    Returns lags in ms with the fastest speaker at 0.
    """
    if len(speakers) < 2:
        raise SyncError("Pick at least two speakers to match")
    ref = speakers[0]
    lags = {ref: 0.0}
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / "chirp.wav"
        write_chirp_wav(wav)
        total = len(SHIFTS_MS) * REPEATS
        for target in speakers[1:]:
            trials = []
            for shift in SHIFTS_MS:
                engine.set_routes({ref: shift, target: 0.0})
                time.sleep(0.8)  # let the links settle and Bluetooth wake up
                for _ in range(REPEATS):
                    progress(f"Listening to {target}… ({len(trials) + 1}/{total})")
                    trials.append((shift, measure_gap(record_chirp(mic, wav))))
            d = solve_offset(trials)
            if d is None:
                raise SyncError(f"Couldn't clearly hear both {ref} and {target}. Pause music, turn the "
                                f"speakers up, keep the room quiet, and try again.")
            lags[target] = d
    fastest = min(lags.values())
    return {k: float(round(v - fastest)) for k, v in lags.items()}


# ───────────────────────────── settings ─────────────────────────────

def default_config_path() -> Path:
    base = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return base / APP / "config.json"


def load_config(path):
    try:
        cfg = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        cfg = {}
    cfg.setdefault("speakers", {})
    cfg.setdefault("master", 80)
    return cfg


def save_config(cfg, path):
    if path is None:
        return
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(cfg, indent=2))


def speaker_settings(cfg, sp: Speaker) -> dict:
    s = cfg["speakers"].setdefault(sp.name, {})
    s.setdefault("enabled", sp.is_bluetooth or sp.is_builtin)
    s.setdefault("delay_ms", 0.0)
    s.setdefault("volume", 100)
    s.setdefault("lag_ms", None)
    return s


def ordered(speakers):
    """Built-in speakers first: they're the steadiest reference."""
    return sorted(speakers, key=lambda s: (not s.is_builtin, s.is_bluetooth))


# ───────────────────────────── window (Tk) ─────────────────────────────

DEMO_SPEAKERS = [Speaker("alsa_output.pci-0000_00_1f.3.analog-stereo", "Built-in Audio", "pci"),
                 Speaker("bluez_output.08_6A_E5_0A_4C_81.1", "Echo Dot-2HA", "bluetooth")]

# Black background with soft, muted colours (same palette as the Mac app).
THEMES = {
    "dark": dict(bg="#000000", card="#0f0f10", card_hi="#161618", border="#1e1e22", border_hi="#2c2c31",
                 text="#ededef", muted="#8b8b92", track="#26262b", knob="#f5f5f6",
                 accent="#b4a7ff", accent_hi="#c8bfff", on_accent="#0c0c0d",
                 ok="#7ee0b5", warn="#f5c07a", danger="#f28b82", danger_hi="#f6a59e",
                 button="#141416", button_hi="#1d1d21", soft="#151517", lagbar="#525258"),
    "light": dict(bg="#f6f6f8", card="#ffffff", card_hi="#fbfbfc", border="#e6e6ea", border_hi="#d3d3da",
                  text="#17171a", muted="#6e6e76", track="#e1e1e6", knob="#ffffff",
                  accent="#8b7cf6", accent_hi="#7a6af0", on_accent="#ffffff",
                  ok="#1f9d6b", warn="#c27a12", danger="#e0675f", danger_hi="#d2554d",
                  button="#f1f1f4", button_hi="#e8e8ed", soft="#f3f3f6", lagbar="#b9b9c2"),
}


def system_prefers_dark():
    """True/False from the desktop's colour-scheme setting, or None if unknown."""
    gtk = os.environ.get("GTK_THEME", "").lower()
    if gtk:
        return "dark" in gtk
    for key in ("color-scheme", "gtk-theme"):
        try:
            out = subprocess.run(["gsettings", "get", "org.gnome.desktop.interface", key],
                                 capture_output=True, text=True, timeout=2).stdout.lower()
        except (OSError, subprocess.SubprocessError):
            return None
        if "dark" in out:
            return True
        if key == "color-scheme" and "light" in out:
            return False
    return None


def resolve_theme(mode: str) -> str:
    """'dark' (default), 'light', or 'auto' to follow the desktop."""
    if mode in THEMES:
        return mode
    return "light" if system_prefers_dark() is False else "dark"


def mix(c1: str, c2: str, t: float) -> str:
    a = [int(c1[i:i + 2], 16) for i in (1, 3, 5)]
    b = [int(c2[i:i + 2], 16) for i in (1, 3, 5)]
    return "#%02x%02x%02x" % tuple(round(x + (y - x) * t) for x, y in zip(a, b))


def ease_out(t: float) -> float:
    return 1 - (1 - t) ** 3


def gui(cfg, path, demo=False):
    try:
        import tkinter as tk
        import tkinter.font as tkfont
    except ImportError:
        raise SyncError("The window needs Tk: install python3-tk (or use --headless / --match).")

    root = tk.Tk()
    root.withdraw()
    families = set(tkfont.families(root))
    FAM = next((f for f in ("Inter", "SF Pro Text", "Cantarell", "Ubuntu", "Noto Sans", "DejaVu Sans",
                            "Helvetica Neue", "Helvetica") if f in families), "TkDefaultFont")
    F = {"title": (FAM, 14, "bold"), "name": (FAM, 11, "bold"), "body": (FAM, 10), "small": (FAM, 9),
         "tiny": (FAM, 8, "bold"), "value": (FAM, 10, "bold"), "button": (FAM, 10, "bold")}
    W = 380  # content width

    def rrect(cv, x1, y1, x2, y2, r, **kw):
        r = max(0, min(r, (x2 - x1) / 2, (y2 - y1) / 2))
        pts = [x1 + r, y1, x2 - r, y1, x2, y1, x2, y1 + r, x2, y2 - r, x2, y2,
               x2 - r, y2, x1 + r, y2, x1, y2, x1, y2 - r, x1, y1 + r, x1, y1]
        return cv.create_polygon(pts, smooth=True, **kw)

    class Animated:
        """Mixin: run one tween at a time on a widget (~60 fps, ease-out)."""
        _token = 0

        def tween(self, ms, step, done=None):
            self._token += 1
            token, start = self._token, time.monotonic()

            def tick():
                if token != self._token:
                    return
                try:
                    t = min(1.0, (time.monotonic() - start) * 1000 / ms)
                    step(ease_out(t))
                    if t < 1:
                        self.after(16, tick)
                    elif done:
                        done()
                except tk.TclError:  # widget was destroyed
                    pass
            tick()

    # ── custom widgets, drawn on canvases so they look the same on every desktop

    class Slider(tk.Canvas, Animated):
        PAD = 10

        def __init__(self, master, P, lo, hi, value, command, bg, width=200):
            super().__init__(master, width=width, height=24, bg=bg, highlightthickness=0, bd=0, cursor="hand2")
            self.P, self.lo, self.hi, self.value, self.command = P, lo, hi, value, command
            self.r = 6.5          # knob radius, grows on hover / drag
            self.glow = 0.0
            self.dragging = False
            self.bind("<Configure>", lambda e: self.draw())
            self.bind("<ButtonPress-1>", self._press)
            self.bind("<B1-Motion>", self._drag)
            self.bind("<ButtonRelease-1>", self._release)
            self.bind("<Enter>", lambda e: self._size(8))
            self.bind("<Leave>", lambda e: None if self.dragging else self._size(6.5))

        def _size(self, r, glow=None):
            r0, g0 = self.r, self.glow
            g1 = self.glow if glow is None else glow

            def step(t):
                self.r = r0 + (r - r0) * t
                self.glow = g0 + (g1 - g0) * t
                self.draw()
            self.tween(140, step)

        def _width(self):
            return self.winfo_width() if self.winfo_width() > 1 else int(self["width"])

        def draw(self):
            self.delete("all")
            P, w, y, p = self.P, self._width(), 12, self.PAD
            x = p + (w - 2 * p) * (self.value - self.lo) / (self.hi - self.lo)
            self.create_line(p, y, w - p, y, fill=P["track"], width=4, capstyle="round")
            if x > p + 0.5:
                self.create_line(p, y, x, y, fill=P["accent"], width=4, capstyle="round")
            if self.glow > 0.01:
                g = self.r + 6 * self.glow
                self.create_oval(x - g, y - g, x + g, y + g, outline="",
                                 fill=mix(self["bg"], P["accent"], 0.35 * self.glow))
            r = self.r
            self.create_oval(x - r, y - r + 1, x + r, y + r + 1, fill=mix(self["bg"], "#000000", 0.5), outline="")
            self.create_oval(x - r, y - r, x + r, y + r, fill=P["knob"], outline=mix(P["knob"], P["border_hi"], 0.9))

        def _press(self, e):
            self.dragging = True
            self._size(9, glow=1.0)
            self._drag(e)

        def _release(self, _):
            self.dragging = False
            self._size(8, glow=0.0)

        def _drag(self, e):
            w, p = self._width(), self.PAD
            frac = min(1.0, max(0.0, (e.x - p) / max(1, w - 2 * p)))
            self.value = self.lo + frac * (self.hi - self.lo)
            self.draw()
            self.command(self.value)

        def set(self, v, animate=False):
            v = min(self.hi, max(self.lo, v))
            if not animate:
                self.value = v
                self.draw()
                return
            v0 = self.value

            def step(t):
                self.value = v0 + (v - v0) * t
                self.draw()
            self.tween(350, step)

    class Switch(tk.Canvas, Animated):
        def __init__(self, master, P, on, command, bg):
            super().__init__(master, width=38, height=22, bg=bg, highlightthickness=0, bd=0, cursor="hand2")
            self.P, self.on, self.command = P, on, command
            self.pos = 1.0 if on else 0.0
            self.enabled = True
            self.bind("<Button-1>", self._click)
            self.draw()

        def draw(self):
            self.delete("all")
            P = self.P
            rrect(self, 1, 1, 37, 21, 10, fill=mix(P["track"], P["accent"], self.pos), outline="")
            x = 11 + 16 * self.pos
            self.create_oval(x - 8, 4, x + 8, 20, fill=mix(self["bg"], "#000000", 0.4), outline="")
            self.create_oval(x - 8, 3, x + 8, 19, fill=P["knob"], outline=mix(P["knob"], P["border_hi"], 0.5))

        def _click(self, _):
            if not self.enabled:
                return
            self.on = not self.on
            p0, p1 = self.pos, 1.0 if self.on else 0.0

            def step(t):
                self.pos = p0 + (p1 - p0) * t
                self.draw()
            # Animate first, then tell the app (which may rebuild the window).
            self.tween(180, step, done=lambda: self.command(self.on))

    class Button(tk.Canvas, Animated):
        """Rounded button with a hover fade. kind: primary | danger | secondary | icon."""

        def __init__(self, master, P, text, command, bg, kind="secondary", height=36, width=None, font=None):
            self.P, self.text, self.command, self.kind = P, text, command, kind
            self.font = font or F["button"]
            self.enabled, self.h, self.pressed = True, 0.0, False
            if width is None:
                width = tkfont.Font(root, font=self.font).measure(text) + (16 if kind == "icon" else 32)
            super().__init__(master, width=width, height=height, bg=bg, highlightthickness=0, bd=0, cursor="hand2")
            self.bind("<Configure>", lambda e: self.draw())
            self.bind("<Enter>", lambda e: self._hover(1.0))
            self.bind("<Leave>", lambda e: self._hover(0.0))
            self.bind("<ButtonPress-1>", self._press)
            self.bind("<ButtonRelease-1>", self._click)
            self.draw()

        def _hover(self, target):
            h0 = self.h

            def step(t):
                self.h = h0 + (target - h0) * t
                self.draw()
            self.tween(160, step)

        def _press(self, _):
            self.pressed = True
            self.draw()

        def _click(self, e):
            self.pressed = False
            self.draw()
            if self.enabled and 0 <= e.x <= self.winfo_width() and 0 <= e.y <= self.winfo_height():
                self.command()

        def update_button(self, text=None, kind=None, enabled=None):
            if text is not None:
                self.text = text
            if kind is not None:
                self.kind = kind
            if enabled is not None:
                self.enabled = enabled
                self.configure(cursor="hand2" if enabled else "arrow")
            self.draw()

        def draw(self):
            self.delete("all")
            P, bg = self.P, self["bg"]
            h = self.h if self.enabled else 0.0
            w = self.winfo_width() if self.winfo_width() > 1 else int(self["width"])
            hh = int(self["height"])
            base, hover, fg, outline = {
                "primary": (P["accent"], P["accent_hi"], P["on_accent"], ""),
                "danger": (P["danger"], P["danger_hi"], P["on_accent"], ""),
                "secondary": (P["button"], P["button_hi"], P["text"], P["border"]),
                "icon": (bg, P["button_hi"], mix(P["muted"], P["text"], h), ""),
            }[self.kind]
            fill = mix(base, hover, h)
            if self.pressed and self.enabled:
                fill = mix(fill, bg, 0.25)
            if not self.enabled:
                fg = P["muted"]
                if self.kind in ("primary", "danger"):
                    fill = mix(base, bg, 0.6)
            inset = 1.5 if self.pressed and self.enabled else 1
            rrect(self, inset, inset, w - inset, hh - inset, hh / 2 if self.kind == "icon" else 12,
                  fill=fill, outline=outline)
            self.create_text(w / 2, hh / 2, text=self.text, fill=fg, font=self.font)

    class Pill(tk.Canvas):
        """Status badge; its dot pulses while playing or matching."""

        def __init__(self, master, P, bg):
            super().__init__(master, width=90, height=24, bg=bg, highlightthickness=0, bd=0)
            self.P, self.text, self.color, self.pulsing, self.phase = P, "", P["muted"], False, 0.0
            self._loop = None

        def show(self, text, color, pulsing):
            self.text, self.color = text, color
            self.configure(width=tkfont.Font(root, font=F["tiny"]).measure(text) + 34)
            if pulsing and not self.pulsing:
                self.pulsing = True
                self._tick()
            self.pulsing = pulsing
            self.draw()

        def _tick(self):
            if not self.pulsing:
                return
            self.phase = (self.phase + 0.025) % 1.0
            try:
                self.draw()
                self.after(33, self._tick)
            except tk.TclError:
                pass

        def draw(self):
            self.delete("all")
            P, w = self.P, int(self["width"])
            fill = mix(self["bg"], self.color, 0.12)
            rrect(self, 1, 1, w - 1, 23, 11, fill=fill, outline=mix(self["bg"], self.color, 0.25))
            cx, cy = 14, 12
            if self.pulsing:
                r = 3 + 6 * self.phase
                self.create_oval(cx - r, cy - r, cx + r, cy + r, outline="",
                                 fill=mix(fill, self.color, 0.55 * (1 - self.phase)))
            self.create_oval(cx - 3, cy - 3, cx + 3, cy + 3, fill=self.color, outline="")
            self.create_text(23, 12, text=self.text, anchor="w", fill=self.color, font=F["tiny"])

    class Card(tk.Canvas, Animated):
        """Rounded card. Put widgets in .inner; the border brightens on hover."""

        def __init__(self, master, P, pad=12, radius=16):
            super().__init__(master, bg=P["bg"], highlightthickness=0, bd=0, height=40)
            self.P, self.pad, self.radius, self.h = P, pad, radius, 0.0
            self.inner = tk.Frame(self, bg=P["card"])
            self.win = self.create_window(pad, pad, window=self.inner, anchor="nw")
            self.inner.bind("<Configure>", self._fit)
            self.bind("<Configure>", lambda e: self._redraw())
            self.bind("<Enter>", lambda e: self._hover(1.0))
            self.bind("<Leave>", self._leave)

        def _fit(self, e):
            h = e.height + 2 * self.pad
            if int(self["height"]) != h:
                self.configure(height=h)
            self._redraw()

        def _redraw(self):
            w, h = self.winfo_width(), int(self["height"])
            if w < 4:
                return
            self.itemconfigure(self.win, width=w - 2 * self.pad)
            self.delete("shape")
            P = self.P
            rrect(self, 1, 1, w - 1, h - 1, self.radius, fill=P["card"],
                  outline=mix(P["border"], P["border_hi"], self.h), tags="shape")
            self.tag_lower("shape")

        def _leave(self, _):
            under = self.winfo_containing(*self.winfo_pointerxy())
            if under is None or not str(under).startswith(str(self)):
                self._hover(0.0)

        def _hover(self, target):
            h0 = self.h
            if abs(h0 - target) < 0.01:
                return

            def step(t):
                self.h = h0 + (target - h0) * t
                self.itemconfigure("shape", outline=mix(self.P["border"], self.P["border_hi"], self.h))
            self.tween(200, step)

    def badge(master, P, text, bg):
        w = tkfont.Font(root, font=F["tiny"]).measure(text) + 16
        cv = tk.Canvas(master, width=w, height=20, bg=bg, highlightthickness=0, bd=0)
        rrect(cv, 1, 1, w - 1, 19, 9, fill=mix(bg, P["accent"], 0.14), outline="")
        cv.create_text(w / 2, 10, text=text, fill=P["accent"], font=F["tiny"])
        return cv

    def icon_tile(master, P, kind, bg, on=True, size=32):
        """Rounded tile with a little line-drawn speaker / laptop icon."""
        cv = tk.Canvas(master, width=size, height=size, bg=bg, highlightthickness=0, bd=0)
        col = P["accent"] if on else P["muted"]
        rrect(cv, 0, 0, size, size, 10, fill=mix(bg, col, 0.14 if on else 0.08), outline="")
        c = size / 2
        if kind == "laptop":
            rrect(cv, c - 7, c - 6, c + 7, c + 3, 2, fill="", outline=col, width=1.6)
            cv.create_line(c - 9, c + 6, c + 9, c + 6, fill=col, width=2, capstyle="round")
        elif kind == "speaker":
            rrect(cv, c - 6, c - 9, c + 6, c + 9, 3, fill="", outline=col, width=1.6)
            cv.create_oval(c - 3.5, c - 0.5, c + 3.5, c + 6.5, outline=col, width=1.6)
            cv.create_oval(c - 1.2, c - 6, c + 1.2, c - 3.6, fill=col, outline="")
        else:  # logo
            cv.create_polygon(c - 8, c - 3, c - 4, c - 3, c + 1, c - 8, c + 1, c + 8, c - 4, c + 3, c - 8, c + 3,
                              fill=col, outline="")
            cv.create_arc(c - 3, c - 6, c + 7, c + 6, start=-50, extent=100, style="arc", outline=col, width=2)
            cv.create_arc(c - 3, c - 10, c + 11, c + 10, start=-50, extent=100, style="arc", outline=col, width=2)
        return cv

    # ── the app

    class App:
        def __init__(self):
            self.engine = DemoEngine() if demo else Engine()
            self.events = queue.Queue()
            self.pending = None
            self.matching = False
            self.status_text = "Not running"
            self.speakers = []
            self.rows = {}
            self.main = None
            self.timing_progress = 0.0
            root.title("Bluetooth Lag Sync")
            root.resizable(False, False)
            if demo:
                root.geometry("+0+0")
                self.engine.set_routes({})
                self.status_text = "Playing on 2 speakers"
            root.protocol("WM_DELETE_WINDOW", self.quit)
            self.load_speakers()
            self.build()
            root.deiconify()
            root.after(100, self.poll)

        @property
        def P(self):
            return THEMES[resolve_theme(cfg.get("theme", "dark"))]

        # ── layout

        def build(self):
            P = self.P
            if self.main is not None:
                self.main.destroy()
            root.configure(bg=P["bg"])
            self.main = m = tk.Frame(root, bg=P["bg"], padx=16, pady=16)
            m.pack(fill="both", expand=True)

            head = tk.Frame(m, bg=P["bg"])
            head.pack(fill="x", pady=(0, 12))
            icon_tile(head, P, "logo", P["bg"], size=32).pack(side="left")
            tk.Label(head, text="Bluetooth Lag Sync", font=F["title"], bg=P["bg"], fg=P["text"]).pack(
                side="left", padx=(10, 8))
            self.pill = Pill(head, P, P["bg"])
            self.pill.pack(side="left")
            Button(head, P, "↻", self.refresh, P["bg"], kind="icon", height=30, width=30, font=(FAM, 13)).pack(
                side="right")
            dark = resolve_theme(cfg.get("theme", "dark")) == "dark"
            Button(head, P, "☀" if dark else "☾", self.toggle_theme, P["bg"], kind="icon", height=30, width=30,
                   font=(FAM, 12)).pack(side="right", padx=(0, 2))

            self.rows.clear()
            for sp in self.speakers:
                self.card(m, sp, speaker_settings(cfg, sp))
            if not any(sp.is_bluetooth for sp in self.speakers):
                tk.Label(m, text="⚠  No Bluetooth speaker connected. Connect it in your Bluetooth settings, "
                                 "then press ↻.", font=F["small"], bg=P["bg"], fg=P["warn"], wraplength=W,
                         justify="left").pack(fill="x", pady=4)

            self.timing_card = Card(m, P)
            self.timing = tk.Canvas(self.timing_card.inner, width=W - 26, height=10, bg=P["card"],
                                    highlightthickness=0)
            self.timing.pack()
            self.timing_progress = 0.0

            self.vol_row = vol = tk.Frame(m, bg=P["bg"])
            vol.pack(fill="x", pady=(12, 8))
            tk.Label(vol, text="🔈", font=F["small"], bg=P["bg"], fg=P["muted"]).pack(side="left")
            self.master_slider = Slider(vol, P, 0, 100, cfg.get("master", 80), self.on_master, P["bg"], width=280)
            self.master_slider.pack(side="left", fill="x", expand=True, padx=8)
            self.master_val = tk.Label(vol, text=f"{int(cfg.get('master', 80))}%", font=F["small"], bg=P["bg"],
                                       fg=P["muted"], width=4, anchor="e")
            self.master_val.pack(side="left")

            btns = tk.Frame(m, bg=P["bg"])
            btns.pack(fill="x", pady=(4, 2))
            btns.columnconfigure((0, 1), weight=1, uniform="b")
            self.start_btn = Button(btns, P, "▶  Start", self.toggle, P["bg"], kind="primary", height=42, width=10)
            self.start_btn.grid(row=0, column=0, sticky="ew", padx=(0, 5))
            self.match_btn = Button(btns, P, "Auto-match", self.auto_match, P["bg"], kind="secondary", height=42,
                                    width=10)
            self.match_btn.grid(row=0, column=1, sticky="ew", padx=(5, 0))

            self.status = tk.Label(m, text=self.status_text, font=F["small"], bg=P["bg"], fg=P["muted"],
                                   wraplength=W, justify="left", anchor="w")
            self.status.pack(fill="x", pady=(10, 0))
            tk.Frame(m, bg=P["border"], height=1).pack(fill="x", pady=(12, 8))
            foot = tk.Frame(m, bg=P["bg"])
            foot.pack(fill="x")
            tk.Label(foot, text=f"v{VERSION}", font=F["small"], bg=P["bg"], fg=mix(P["muted"], P["bg"], 0.4)).pack(
                side="left")
            tk.Label(foot, text="Pause music before Auto-match", font=F["small"], bg=P["bg"], fg=P["muted"]).pack(
                side="right")
            self.update_state()

        def card(self, parent, sp, s):
            P = self.P
            card = Card(parent, P)
            card.pack(fill="x", pady=5)
            c = card.inner
            top = tk.Frame(c, bg=P["card"])
            top.pack(fill="x")
            icon_tile(top, P, "laptop" if sp.is_builtin else "speaker", P["card"], on=s["enabled"]).pack(side="left")
            names = tk.Frame(top, bg=P["card"])
            names.pack(side="left", padx=(10, 0), fill="x", expand=True)
            tk.Label(names, text=sp.description, font=F["name"], bg=P["card"],
                     fg=P["text"] if s["enabled"] else P["muted"], anchor="w").pack(fill="x")
            lag = tk.Label(names, text="", font=F["small"], bg=P["card"], fg=P["muted"], anchor="w")
            lag.pack(fill="x")
            sw = Switch(top, P, s["enabled"], lambda on: self.on_enable(sp, on), P["card"])
            sw.pack(side="right")
            slow = badge(top, P, "SLOWEST", P["card"])

            body = tk.Frame(c, bg=P["card"])
            delay_row = tk.Frame(body, bg=P["card"])
            delay_row.pack(fill="x", pady=(12, 0))
            tk.Label(delay_row, text="Delay", font=F["body"], bg=P["card"], fg=P["muted"], width=7, anchor="w").pack(
                side="left")
            delay = Slider(delay_row, P, 0, MAX_DELAY_MS, s["delay_ms"], lambda v: self.on_delay(sp, v), P["card"],
                           width=150)
            delay.pack(side="left", fill="x", expand=True, padx=(2, 6))
            Button(delay_row, P, "−", lambda: self.nudge(sp, -1), P["card"], kind="icon", height=26, width=26,
                   font=(FAM, 12, "bold")).pack(side="left")
            dval = tk.Label(delay_row, text="", font=F["value"], bg=P["card"], fg=P["text"], width=7)
            dval.pack(side="left")
            Button(delay_row, P, "+", lambda: self.nudge(sp, 1), P["card"], kind="icon", height=26, width=26,
                   font=(FAM, 12, "bold")).pack(side="left")

            vol_row = tk.Frame(body, bg=P["card"])
            vol_row.pack(fill="x", pady=(6, 0))
            tk.Label(vol_row, text="Volume", font=F["body"], bg=P["card"], fg=P["muted"], width=7, anchor="w").pack(
                side="left")
            vol = Slider(vol_row, P, 0, 100, s["volume"], lambda v: self.on_volume(sp, v), P["card"], width=150)
            vol.pack(side="left", fill="x", expand=True, padx=(2, 6))
            vval = tk.Label(vol_row, text="", font=F["small"], bg=P["card"], fg=P["muted"], width=5, anchor="e")
            vval.pack(side="left")
            if s["enabled"]:
                body.pack(fill="x")
            self.rows[sp.name] = dict(lag=lag, delay=delay, dval=dval, vval=vval, slow=slow, switch=sw)

        # ── helpers

        def bg(self, fn, done=None):
            def work():
                try:
                    res = fn()
                    if done:
                        self.events.put(("call", lambda: done(res)))
                except Exception as e:  # shown in the status line
                    self.events.put(("error", str(e)))
            threading.Thread(target=work, daemon=True).start()

        def set_status(self, text):
            self.status_text = text
            self.status.configure(text=text)

        def poll(self):
            try:
                while True:
                    kind, val = self.events.get_nowait()
                    if kind == "status":
                        self.set_status(val)
                    elif kind == "error":
                        self.matching = False
                        self.set_status(val)
                        self.update_state()
                    elif kind == "call":
                        val()
            except queue.Empty:
                pass
            root.after(100, self.poll)

        def routes(self):
            return {sp.name: cfg["speakers"][sp.name]["delay_ms"] for sp in self.speakers
                    if cfg["speakers"][sp.name]["enabled"]}

        def save(self):
            save_config(cfg, None if demo else path)

        def load_speakers(self):
            try:
                self.speakers = ordered(DEMO_SPEAKERS if demo else list_sinks())
            except SyncError as e:
                self.status_text = str(e)
                self.speakers = []
            for sp in self.speakers:
                speaker_settings(cfg, sp)
            self.save()

        def refresh(self):
            self.load_speakers()
            self.build()

        def toggle_theme(self):
            cfg["theme"] = "light" if resolve_theme(cfg.get("theme", "dark")) == "dark" else "dark"
            self.save()
            self.build()

        # ── speaker controls

        def on_enable(self, sp, on):
            cfg["speakers"][sp.name]["enabled"] = on
            self.save()
            self.build()
            if self.engine.running:
                self.schedule_routes()

        def on_delay(self, sp, v):
            cfg["speakers"][sp.name]["delay_ms"] = float(round(v))
            self.save()
            self.update_state()
            if self.engine.running:
                self.schedule_routes()

        def nudge(self, sp, ms):
            v = min(MAX_DELAY_MS, max(0, cfg["speakers"][sp.name]["delay_ms"] + ms))
            self.rows[sp.name]["delay"].set(v)
            self.on_delay(sp, v)

        def on_volume(self, sp, v):
            cfg["speakers"][sp.name]["volume"] = int(round(v))
            self.update_state()
            self.save()
            if not demo:
                set_volume(sp.name, v)

        def on_master(self, v):
            cfg["master"] = int(round(v))
            self.master_val.configure(text=f"{cfg['master']}%")
            self.save()
            if self.engine.running and not demo:
                set_volume(VSINK, cfg["master"])

        def schedule_routes(self):
            if self.pending:
                root.after_cancel(self.pending)
            r = self.routes()
            self.pending = root.after(350, lambda: self.bg(lambda: self.engine.set_routes(r)))

        # ── actions

        def toggle(self):
            if self.engine.running:
                self.bg(self.engine.stop, lambda _: (self.set_status("Not running"), self.update_state()))
                return
            r = self.routes()
            if not r:
                self.set_status("Turn on at least one speaker")
                return

            def start():
                self.engine.set_routes(r)
                if not demo:
                    set_volume(VSINK, cfg["master"])
                return len(r)
            self.bg(start, lambda n: (self.set_status(f"Playing on {n} speaker{'s' * (n != 1)}"), self.update_state()))

        def auto_match(self):
            names = [sp.name for sp in self.speakers if cfg["speakers"][sp.name]["enabled"]]
            if len(names) < 2:
                self.set_status("Turn on at least two speakers to match")
                return
            mic = None if demo else default_source()
            if not demo and not mic:
                self.set_status("No microphone found")
                return
            was_running = self.engine.running
            self.matching = True
            self.set_status("Listening…")
            self.update_state()

            def work():
                if demo:
                    time.sleep(1)
                    lags = {n: (0.0 if i == 0 else 212.0) for i, n in enumerate(names)}
                else:
                    lags = auto_match(self.engine, names, mic, progress=lambda msg: self.events.put(("status", msg)))
                for n, d in align(lags).items():
                    cfg["speakers"][n]["lag_ms"] = lags[n]
                    cfg["speakers"][n]["delay_ms"] = d
                if was_running:
                    self.engine.set_routes(self.routes())
                else:
                    self.engine.stop()
                return lags

            def done(lags):
                self.matching = False
                self.save()
                slowest = max(lags, key=lags.get)
                desc = next(sp.description for sp in self.speakers if sp.name == slowest)
                self.set_status(f"Matched {len(lags)} speakers. Everyone now waits for {desc}.")
                for sp in self.speakers:
                    self.rows[sp.name]["delay"].set(cfg["speakers"][sp.name]["delay_ms"], animate=True)
                self.timing_progress = 0.0   # let the bars grow in again
                self.update_state()
            self.bg(work, done)

        # ── state → widgets

        def update_state(self):
            P = self.P
            running = self.engine.running
            if self.matching:
                self.pill.show("MATCHING", P["warn"], True)
            elif running:
                self.pill.show("PLAYING", P["ok"], True)
            else:
                self.pill.show("OFF", P["muted"], False)
            self.start_btn.update_button(text="■  Stop" if running else "▶  Start",
                                         kind="danger" if running else "primary", enabled=not self.matching)
            self.match_btn.update_button(text="Listening…" if self.matching else "Auto-match",
                                         enabled=not self.matching)
            enabled = [sp for sp in self.speakers if cfg["speakers"][sp.name]["enabled"]]
            measured = len(enabled) > 1 and all(cfg["speakers"][sp.name]["lag_ms"] is not None for sp in enabled)
            slowest = max(enabled, key=lambda sp: cfg["speakers"][sp.name]["lag_ms"]).name if measured else None
            for sp in self.speakers:
                r, s = self.rows[sp.name], cfg["speakers"][sp.name]
                r["switch"].enabled = not self.matching
                r["dval"].configure(text=f"{int(s['delay_ms'])} ms")
                r["vval"].configure(text=f"{int(s['volume'])}%")
                r["lag"].configure(text=f"Lag +{int(s['lag_ms'])} ms" if s["enabled"] and s["lag_ms"] is not None
                                   else ("Off" if not s["enabled"] else sp.kind))
                if sp.name == slowest:
                    r["slow"].pack(side="right", padx=(0, 10))
                else:
                    r["slow"].pack_forget()
            self.timing_rows = enabled if measured else []
            if self.timing_rows and self.timing_progress < 1:
                start = self.timing_progress

                def step(t):
                    self.timing_progress = start + (1 - start) * t
                    self.draw_timing()
                self.timing_card.tween(600, step)
            else:
                self.draw_timing()

        def draw_timing(self):
            P, cv, enabled = self.P, self.timing, self.timing_rows
            cv.delete("all")
            if not enabled:
                self.timing_card.pack_forget()
                return
            if not self.timing_card.winfo_ismapped():
                self.timing_card.pack(fill="x", pady=5, before=self.vol_row)
            k = self.timing_progress
            rows = [(sp.description, cfg["speakers"][sp.name]["lag_ms"], cfg["speakers"][sp.name]["delay_ms"])
                    for sp in enabled]
            totals = [l + d for _, l, d in rows]
            total = max(max(totals), 1)
            in_sync = max(totals) - min(totals) < 3
            x0, w = 2, W - 34
            cv.configure(height=30 + 36 * len(rows) + 20)
            cv.create_text(x0, 9, text="TIMING", anchor="w", fill=P["muted"], font=F["tiny"])
            cv.create_text(x0 + w, 9, anchor="e", font=F["small"],
                           text=(f"✓  In sync at {int(total)} ms" if in_sync else "⚠  Out of sync"),
                           fill=P["ok"] if in_sync else P["warn"])
            y = 32
            for name, lag, d in rows:
                cv.create_text(x0, y, text=name, anchor="w", fill=P["muted"], font=F["small"])
                by = y + 15
                cv.create_line(x0 + 3, by, x0 + w - 3, by, fill=P["soft"], width=6, capstyle="round")
                lw = w * lag / total * k
                if lag > 0 and lw > 6:
                    cv.create_line(x0 + 3, by, x0 + lw - 3, by, fill=P["lagbar"], width=6, capstyle="round")
                dw = w * d / total * k
                if d > 0 and dw > 6:
                    cv.create_line(x0 + lw + 4, by, x0 + lw + dw - 3, by, fill=P["accent"], width=6, capstyle="round")
                y += 36
            y += 2
            cv.create_oval(x0, y - 3, x0 + 6, y + 3, fill=P["lagbar"], outline="")
            cv.create_text(x0 + 11, y, text="Speaker lag", anchor="w", fill=P["muted"], font=F["small"])
            cv.create_oval(x0 + 96, y - 3, x0 + 102, y + 3, fill=P["accent"], outline="")
            cv.create_text(x0 + 107, y, text="Added delay", anchor="w", fill=P["muted"], font=F["small"])

        def quit(self):
            self.engine.stop()
            self.save()
            root.destroy()

    App()
    root.mainloop()


# ───────────────────────────── command line ─────────────────────────────

def cmd_list():
    print("Speakers:")
    for sp in ordered(list_sinks()):
        print(f"  {sp.name}\n      {sp.description} [{sp.kind}]")
    print("Microphones:")
    for src in list_sources():
        print(f"  {src}")


def pick_speakers(cfg, names_arg):
    available = {sp.name: sp for sp in list_sinks()}
    if names_arg:
        names = [n.strip() for n in names_arg.split(",") if n.strip()]
        unknown = [n for n in names if n not in available]
        if unknown:
            raise SyncError(f"Unknown speaker(s): {', '.join(unknown)} (see --list)")
        return [available[n] for n in names]
    return ordered([sp for sp in available.values() if speaker_settings(cfg, sp)["enabled"]])


def cmd_match(cfg, path, args):
    speakers = pick_speakers(cfg, args.speakers)
    mic = args.mic or default_source()
    if not mic:
        raise SyncError("No microphone found (pass --mic, see --list)")
    names = [sp.name for sp in speakers]
    print(f"Matching {len(names)} speakers using microphone {mic}. Pause music and keep quiet…")
    engine = Engine()
    try:
        lags = auto_match(engine, names, mic, progress=lambda m: print("  " + m))
    finally:
        engine.stop()
    delays = align(lags)
    for sp in speakers:
        s = speaker_settings(cfg, sp)
        s.update(enabled=True, lag_ms=lags[sp.name], delay_ms=delays[sp.name])
    save_config(cfg, path)
    print("\nResult:")
    for sp in speakers:
        print(f"  {sp.description:40s} lag +{lags[sp.name]:4.0f} ms   delay {delays[sp.name]:4.0f} ms")
    print(f"Saved to {path}")


def cmd_headless(cfg, path, args):
    speakers = pick_speakers(cfg, args.speakers)
    for item in args.delay or []:
        name, _, ms = item.partition("=")
        cfg["speakers"].setdefault(name, {})["delay_ms"] = float(ms)
    routes = {sp.name: speaker_settings(cfg, sp)["delay_ms"] for sp in speakers}
    if not routes:
        raise SyncError("No speakers enabled (pass --speakers, see --list)")
    engine = Engine()
    stop = threading.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.set())
    engine.set_routes(routes)
    set_volume(VSINK, cfg.get("master", 80))
    for sp in speakers:
        set_volume(sp.name, speaker_settings(cfg, sp)["volume"])
    print("Playing on:")
    for sp in speakers:
        print(f"  {sp.description:40s} delay {routes[sp.name]:4.0f} ms")
    print("Press Ctrl+C to stop.", flush=True)
    while not stop.wait(1):
        for sink, (_, p) in list(engine.loops.items()):
            if p.poll() is not None:
                print(f"Lost {sink}; stopping.")
                stop.set()
    engine.stop()
    print("Stopped.")


def cmd_measure(args):
    """Plays one chirp into the running virtual sink and reports what the mic heard (used by tests)."""
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / "chirp.wav"
        write_chirp_wav(wav)
        rec = record_chirp(args.mic or default_source(), wav)
    print(json.dumps({"heard": heard(rec), "gap_ms": measure_gap(rec)}))


def selftest() -> bool:
    rng = np.random.default_rng(7)
    ok = True

    def check(name, cond):
        nonlocal ok
        ok &= bool(cond)
        print(("PASS " if cond else "FAIL ") + name)

    def synth(arrivals, noise=0.01, seconds=2.2):
        r = rng.uniform(-noise, noise, int(seconds * RATE)).astype(np.float32)
        c = chirp()
        for t, a in arrivals:
            s = int(t * RATE)
            r[s:s + len(c)] += c[:len(r) - s] * a
        return r

    for gap, a1, a2 in [(237, .5, .3), (180, .2, .6), (412, .4, .08), (95, .5, .5)]:
        g = measure_gap(synth([(0.6, a1), (0.6 + gap / 1000, a2), (0.611, a1 * .4)]))
        check(f"gap {gap} ms -> {g if g is None else round(g, 1)}", g is not None and abs(g - gap) < 2)
    check("one speaker only -> None", measure_gap(synth([(0.6, .5), (0.62, .2)])) is None)
    check("noise only -> None", measure_gap(rng.uniform(-.05, .05, RATE * 2).astype(np.float32)) is None)

    # Full auto-match maths: simulate the mic for many true offsets, including tricky ones.
    for d in [-180, -40, 0, 25, 150, 300, 376, 450, 600, 520]:
        trials = []
        for shift in SHIFTS_MS:
            for _ in range(REPEATS):
                # Reference plays at 0.6 s + shift, target at 0.6 s + d.
                trials.append((shift, measure_gap(synth([(0.6 + shift / 1000, .4), (0.6 + d / 1000, .3)]))))
        est = solve_offset(trials)
        check(f"auto-match offset {d:+} ms -> {est if est is None else round(est, 1)}",
              est is not None and abs(est - d) < 3)
    check("align", align({"a": 0, "b": 212, "c": 40}) == {"a": 212.0, "b": 0.0, "c": 172.0})
    print("ALL PASS" if ok else "SOME FAILED")
    return ok


def main(argv=None):
    ap = argparse.ArgumentParser(description="Keep built-in and Bluetooth speakers in sync (PipeWire).")
    ap.add_argument("--version", action="version", version=f"%(prog)s {VERSION}")
    ap.add_argument("--list", action="store_true", help="list speakers and microphones")
    ap.add_argument("--match", action="store_true", help="auto-match speaker delays with the microphone")
    ap.add_argument("--headless", action="store_true", help="play with saved settings until Ctrl+C")
    ap.add_argument("--speakers", help="comma-separated speaker names (default: the enabled ones)")
    ap.add_argument("--mic", help="microphone to use for --match (default: system default)")
    ap.add_argument("--delay", action="append", metavar="SPEAKER=MS", help="override a delay for --headless")
    ap.add_argument("--config", default=str(default_config_path()), help="settings file")
    ap.add_argument("--demo", action="store_true", help="open the window with sample speakers, no audio changes")
    ap.add_argument("--theme", choices=["auto", "dark", "light"], help="window colours (default: dark)")
    ap.add_argument("--selftest", action="store_true", help="test the signal processing and exit")
    ap.add_argument("--measure", action="store_true", help=argparse.SUPPRESS)
    args = ap.parse_args(argv)

    if np is None:
        print("Bluetooth Lag Sync needs numpy.\n" + INSTALL_HINT, file=sys.stderr)
        return 2
    if args.selftest:
        return 0 if selftest() else 1

    cfg = load_config(args.config)
    try:
        if args.demo:
            demo_cfg = {"master": 80, "theme": args.theme or "dark", "speakers": {
                DEMO_SPEAKERS[0].name: {"enabled": True, "delay_ms": 212.0, "volume": 100, "lag_ms": 0.0},
                DEMO_SPEAKERS[1].name: {"enabled": True, "delay_ms": 0.0, "volume": 85, "lag_ms": 212.0}}}
            gui(demo_cfg, None, demo=True)
            return 0
        if args.theme:
            cfg["theme"] = args.theme
        check_requirements()
        if args.list:
            cmd_list()
        elif args.match:
            cmd_match(cfg, args.config, args)
        elif args.headless:
            cmd_headless(cfg, args.config, args)
        elif args.measure:
            cmd_measure(args)
        else:
            gui(cfg, args.config)
    except SyncError as e:
        print(f"Error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
