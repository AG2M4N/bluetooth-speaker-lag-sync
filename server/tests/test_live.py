#!/usr/bin/env python3
"""
Live sound and Auto-sync in real browsers, silently, with a pretend Mac and a pretend microphone.
  pip install playwright numpy && playwright install chromium-headless-shell webkit
  python server/tests/test_live.py
"""
import asyncio
import contextlib
import json
import struct
import sys
import threading
import time
from pathlib import Path

import aiohttp
import numpy as np
from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_sync import start_server  # noqa: E402

PORT, RATE = 8797, 48_000
URL = f"http://127.0.0.1:{PORT}"
failures = []

# When was the sound being heard right now captured, against the computer's own clock?
PROBE = """async () => {
  const seen = [];
  for (let i = 0; i < 40; i++) {
    const wall = performance.timeOrigin + performance.now();
    const heard = live.heardAt(player.ctx.currentTime - player.output);
    if (heard !== undefined) seen.push(heard - player.lag - wall);
    await new Promise(r => setTimeout(r, 10));
  }
  return seen.length ? Math.max(...seen) : null;
}"""

# Records what the page really plays for two seconds.
RECORD = """async () => {
  await player.ctx.audioWorklet.addModule("/static/recorder.js");
  const node = new AudioWorkletNode(player.ctx, "recorder", { numberOfOutputs: 0 }), parts = [];
  node.port.onmessage = e => parts.push(...e.data.data);
  live.out.connect(node);
  await new Promise(r => setTimeout(r, 2000));
  live.out.disconnect(node);
  return { rate: player.ctx.sampleRate, samples: parts };
}"""

# A room with a microphone in it: each device's chirp arrives late by its own amount, with an echo and noise.
FAKE_MIC = """extra => {
  const ctx = player.ctx, room = ctx.createMediaStreamDestination(), hiss = ctx.createBufferSource();
  const noise = ctx.createBuffer(1, ctx.sampleRate, ctx.sampleRate), d = noise.getChannelData(0);
  for (let i = 0; i < d.length; i++) d[i] = (Math.random() - 0.5) * 0.01;
  hiss.buffer = noise; hiss.loop = true; hiss.connect(room); hiss.start();
  Object.defineProperty(navigator, "mediaDevices", { configurable: true, value: { getUserMedia: async () => {
    // Safari's real rule
    if (navigator.audioSession && !["auto", "play-and-record"].includes(navigator.audioSession.type)) {
      throw new DOMException("AudioSession category is not compatible with audio capture.", "InvalidStateError");
    }
    return room.stream;
  } } });
  ws.addEventListener("message", e => {
    if (typeof e.data !== "string") return;
    const m = JSON.parse(e.data);
    if (m.t !== "chirp") return;
    const ms = extra[state.devices.find(x => x.id === m.id).name];
    if (ms === undefined) return;
    const s = chirpSamples(ctx.sampleRate), b = ctx.createBuffer(1, s.length, ctx.sampleRate);
    b.copyToChannel(s, 0);
    for (const [late, level] of [[0, 0.2], [14, 0.09]]) {
      const src = ctx.createBufferSource(), g = ctx.createGain();
      src.buffer = b; g.gain.value = level; src.connect(g).connect(room);
      src.start((m.at + ms + late - clock.offset) / 1000 + player.audioMinusPerf);
    }
  });
}"""


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + (f"  ({detail})" if detail != "" else ""), flush=True)
    if not cond:
        failures.append(name)


class FakeMac(threading.Thread):
    """Sends a 440 Hz tone the way EchoSync does, from a clock that runs 80 ppm fast."""

    def __init__(self):
        super().__init__(daemon=True)
        self.stopping, self.drop, self.stopped = False, 0, False
        self.chirps = []

    def run(self):
        with contextlib.suppress(aiohttp.ClientError):   # the test server went away
            asyncio.run(self.share())

    async def share(self):
        async with aiohttp.ClientSession() as http, http.ws_connect(URL + "/share") as ws:
            await ws.send_str(json.dumps(dict(t="hello", name="Test Mac", rate=RATE)))
            await ws.send_str(json.dumps(dict(t="ping", c=time.monotonic() * 1000)))
            offset = None

            async def listen():
                nonlocal offset
                async for msg in ws:
                    m = json.loads(msg.data)
                    if m["t"] == "pong":
                        offset = m["s"] - time.monotonic() * 1000
                    elif m["t"] == "stopped":
                        self.stopped = True
                    elif m["t"] == "chirp":
                        self.chirps.append(m)
            task = asyncio.create_task(listen())
            while offset is None:
                await asyncio.sleep(0.01)
            n, real = 0, RATE * 1.00008
            began = time.monotonic()
            while not self.stopping and not self.stopped:
                await asyncio.sleep(max(0, began + (n + 4800) / real - time.monotonic()))
                wave = (np.sin(2 * np.pi * 440 * np.arange(n, n + 4800) / RATE) * 12000).astype("<i2")
                if self.drop:
                    self.drop -= 1
                else:
                    stamp = (began + n / real) * 1000 + offset
                    await ws.send_bytes(struct.pack("<dd", n, stamp) + np.column_stack([wave, wave]).tobytes())
                n += 4800
            task.cancel()


def spread(pages):
    at = {k: p.evaluate(PROBE) for k, p in pages.items()}
    if None in at.values():
        return float("inf"), at
    first = next(iter(at.values()))
    return max(at.values()) - min(at.values()), {k: round(v - first, 1) for k, v in at.items()}


def clicks(page):
    """How far the recording strays from a pure tone. A click or gap stands out far above the rest."""
    r = page.evaluate(RECORD)
    x = np.array(r["samples"][2000:-2000])
    w = 2 * np.pi * 440 / r["rate"]
    return float(np.max(np.abs(x[2:] + x[:-2] - 2 * np.cos(w) * x[1:-1]))), float(np.max(np.abs(x))), len(x)


def main():
    server = start_server(PORT, separate=False)
    try:
        time.sleep(1.5)
        with sync_playwright() as p:
            chromium, webkit = p.chromium.launch(args=["--mute-audio"]), p.webkit.launch()
            pages, errors = {}, []
            for name, browser in (("PC", chromium), ("iPad", webkit)):
                page = pages[name] = browser.new_context(**(p.devices["iPad (gen 7)"] if name == "iPad" else {})).new_page()
                page.on("pageerror", lambda e, n=name: errors.append(f"{n}: {e}"))
                page.goto(URL)
                page.fill("#join-name", name)
                page.click("#join-form button")
                page.wait_for_selector("#join", state="hidden")
            pc, ipad = pages["PC"], pages["iPad"]
            pc.evaluate("send({t: 'room', master: 0})")

            # ── Auto-sync
            pc.evaluate(FAKE_MIC, {"PC": 40, "iPad": 265})
            pc.click("#auto")
            pc.wait_for_function("!autoSync.running", timeout=30000)
            lags = pc.evaluate("Object.fromEntries(state.devices.map(d => [d.name, d.lag]))")
            check("Auto-sync measures the difference", abs(lags["iPad"] - 225) <= 3 and lags["PC"] <= 3,
                  f"{lags}, {pc.inner_text('#auto-status')}")
            ipad.evaluate(FAKE_MIC, {"PC": 180, "iPad": 30})
            ipad.evaluate("if (navigator.audioSession) navigator.audioSession.type = 'playback'")
            ipad.click("#auto")
            pc.wait_for_timeout(500)
            ipad.wait_for_function("!autoSync.running", timeout=30000)
            lags = ipad.evaluate("Object.fromEntries(state.devices.map(d => [d.name, d.lag]))")
            check("and works in Safari's engine", abs(lags["PC"] - 150) <= 3 and lags["iPad"] <= 3,
                  f"{lags}, {ipad.inner_text('#auto-status')}")
            check("Auto-sync says so when there's no microphone", ipad.evaluate(
                "async () => { Object.defineProperty(navigator, 'mediaDevices', {value: undefined}); await autoSync.run();"
                "return document.getElementById('auto-status').textContent.includes('localhost') }"))

            # ── these pages are on the "Mac" itself, so they must stay quiet or its sound would go round in circles
            mac = FakeMac()
            mac.start()
            pc.wait_for_function("state.live")
            time.sleep(1)
            check("live sound shows up", "Live from Test Mac" in ipad.inner_text("#title"))
            check("pages on the sharing computer stay quiet", all(
                page.evaluate("live.info === null") for page in pages.values()), pc.inner_text(".device .sync"))
            mac.stopping = True
            check("no page errors", not errors, errors or "")
    finally:
        server.terminate()
        server.wait(5)
    run_remote()


def run_remote():
    """The same server, but told that every page is a different computer."""
    server = start_server(PORT)
    try:
        time.sleep(1.5)
        with sync_playwright() as p:
            chromium, webkit = p.chromium.launch(args=["--mute-audio"]), p.webkit.launch()
            pages, errors = {}, []
            for name, browser in (("PC", chromium), ("Laptop", chromium), ("iPad", webkit)):
                page = pages[name] = browser.new_context().new_page()
                page.on("pageerror", lambda e, n=name: errors.append(f"{n}: {e}"))
                page.goto(URL)
                page.click("#join-form button")
                page.wait_for_selector("#join", state="hidden")
            pc, ipad = pages["PC"], pages["iPad"]
            pc.evaluate("send({t: 'room', master: 0})")
            mac = FakeMac()
            mac.start()
            for page in pages.values():
                page.wait_for_function("live.info && live.drift !== null", timeout=15000)
            time.sleep(3)
            ms, at = spread(pages)
            check("live sound is together", ms < 15, f"{ms:.1f} ms apart: {at}")
            for name in ("PC", "iPad"):
                worst, level, count = clicks(pages[name])
                check(f"no clicks or gaps on the {name}", count > 40000 and level > 0.3 and worst < 0.004,
                      f"worst {worst:.4f}, level {level:.2f}")
            pc.evaluate("send({t: 'device', id: myId, lag: 200})")
            pc.wait_for_function("player.lag === 200 && live.drift !== null")
            time.sleep(1.5)
            ms, at = spread(pages)
            check("speaker lag is made up for", ms < 15, f"{ms:.1f} ms apart: {at}")
            mac.drop = 3
            time.sleep(3)
            ms, at = spread(pages)
            check("recovers from lost sound", ms < 15, f"{ms:.1f} ms apart: {at}")
            pc.evaluate("send({t: 'chirp', id: state.live.id})")
            time.sleep(0.3)
            check("the Mac is asked to chirp too", len(mac.chirps) == 1)
            ipad.click("#play")
            pc.wait_for_function("!state.live && !live.info")
            time.sleep(0.3)
            check("any device can stop live sound", mac.stopped)
            check("no page errors", not errors, errors or "")
    finally:
        server.terminate()
        server.wait(5)


if __name__ == "__main__":
    main()
    print("\nALL PASS" if not failures else f"\n{len(failures)} FAILED")
    sys.exit(1 if failures else 0)
