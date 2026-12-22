#!/usr/bin/env python3
"""
Opens real browsers in one room and measures how far apart they play, silently.
  pip install playwright && playwright install chromium-headless-shell webkit
  python server/tests/test_sync.py [screenshot-folder]
"""
import math
import struct
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

from playwright.sync_api import sync_playwright

PORT = 8799
URL = f"http://127.0.0.1:{PORT}"
failures = []

# What position is leaving the speakers right now, against the computer's own clock (not the app's).
PROBE = """async () => {
  const seen = [];
  for (let i = 0; i < 40; i++) {
    const wall = performance.timeOrigin + performance.now(), t = player.ctx.currentTime;
    seen.push(player.anchorPosition + (t - player.anchorTime) * player.rate
      - (player.ctx.outputLatency || player.ctx.baseLatency || 0) - player.lag / 1000 - wall / 1000);
    await new Promise(r => setTimeout(r, 10));
  }
  return player.source ? Math.max(...seen) : null;
}"""


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + (f"  ({detail})" if detail != "" else ""), flush=True)
    if not cond:
        failures.append(name)


def start_server(port, separate=True):
    """The real server. All test browsers share one address, so optionally pretend each connection is another computer."""
    code = ("import sys, itertools, tempfile; sys.path.insert(0, %r); import room_server as r; n = itertools.count();"
            "sys.argv = ['x', '--port', '%d', '--host', '127.0.0.1', '--no-open', '--devices', tempfile.mktemp()];"
            % (str(Path(__file__).resolve().parents[1]), port))
    if separate:
        code += "r.address_of = lambda q: 'here' if q.path == '/share' else f'device-{next(n)}';"
    return subprocess.Popen([sys.executable, "-c", code + "r.main()"], stdout=subprocess.DEVNULL)


def tone(path, seconds):
    with wave.open(str(path), "wb") as w:
        w.setnchannels(2); w.setsampwidth(2); w.setframerate(44100)
        w.writeframes(b"".join(struct.pack("<hh", v, v) for v in
                               (int(9000 * math.sin(i / 16)) for i in range(int(44100 * seconds)))))


def spread(pages):
    at = {name: p.evaluate(PROBE) for name, p in pages.items()}
    if None in at.values():
        return float("inf"), at
    first = next(iter(at.values()))
    return (max(at.values()) - min(at.values())) * 1000, {k: round((v - first) * 1000, 1) for k, v in at.items()}


def main():
    shots = Path(sys.argv[1]) if len(sys.argv) > 1 else None
    server = start_server(PORT)
    try:
        time.sleep(1.5)
        with sync_playwright() as p, tempfile.TemporaryDirectory() as tmp:
            song, second = Path(tmp) / "Test song.wav", Path(tmp) / "Second song.wav"
            tone(song, 45)
            tone(second, 20)
            chromium, webkit = p.chromium.launch(args=["--mute-audio"]), p.webkit.launch()
            contexts = {"Living room PC": chromium.new_context(viewport=dict(width=1100, height=900)),
                        "Office PC": chromium.new_context(viewport=dict(width=1100, height=900)),
                        "iPad": webkit.new_context(**p.devices["iPad (gen 7) landscape"])}
            pages, errors = {}, []
            for name, c in contexts.items():
                page = pages[name] = c.new_page()
                page.on("pageerror", lambda e, n=name: errors.append(f"{n}: {e}"))
                page.goto(URL)
                if shots and name == "iPad":
                    page.screenshot(path=shots / "join.png")
                page.fill("#join-name", name)
                page.click("#join-form button")
                page.wait_for_selector("#join", state="hidden")
            pc, ipad = pages["Living room PC"], pages["iPad"]
            pc.evaluate("send({t: 'room', master: 0})")    # silent, but everything else is real
            pc.set_input_files("#files", [str(song), str(second)])
            pc.wait_for_function("state.queue.length === 2", timeout=20000)
            pc.click("#play")
            for page in pages.values():
                page.wait_for_function("state.status === 'playing' && player.source && player.drift !== null", timeout=20000)
            time.sleep(4)
            ms, at = spread(pages)
            check("three browsers play within 15 ms", ms < 15, f"{ms:.1f} ms apart: {at}")

            ipad.reload()                                   # an iPad that drops out and comes back mid-song
            ipad.click("#join-form button")
            ipad.wait_for_function("player.source && player.drift !== null", timeout=20000)
            time.sleep(4)
            ms, at = spread(pages)
            check("a device joining mid-song catches up", ms < 15, f"{ms:.1f} ms apart: {at}")

            pc.evaluate("player.anchorPosition += 0.015; 0")   # pretend it slipped by 15 ms
            before = pc.evaluate("player.rate")
            pc.wait_for_function("player.rate !== 1", timeout=5000)
            check("a slip is corrected by speed, not by jumping", abs(pc.evaluate("player.rate") - 1) <= 0.0051, f"rate was {before}")

            pc.evaluate("send({t: 'device', id: myId, lag: 200})")
            pc.wait_for_function("player.lag === 200 && player.source && player.drift !== null")
            time.sleep(2)
            ms, at = spread(pages)
            check("speaker lag is made up for", ms < 15, f"{ms:.1f} ms apart: {at}")
            if shots:
                ipad.screenshot(path=shots / "ipad.png")
                phone = webkit.new_context(**p.devices["iPhone 13"]).new_page()
                phone.goto(URL)
                phone.click("#join-form button")
                phone.wait_for_function("player.source", timeout=20000)
                phone.wait_for_timeout(3000)
                phone.screenshot(path=shots / "phone.png", full_page=True)
                check("no sideways scrolling on a phone", phone.evaluate("document.documentElement.scrollWidth <= innerWidth"))
                phone.context.close()

            ipad.click("#next")
            for page in pages.values():
                page.wait_for_function("state.status === 'playing' && state.current === state.queue[1].id && player.drift !== null",
                                       timeout=20000)
            time.sleep(2)
            ms, at = spread(pages)
            check("still together on the next song", ms < 15, f"{ms:.1f} ms apart: {at}")
            ipad.click("#play")
            pc.wait_for_function("state.status === 'paused' && !player.source")
            check("pausing on one device pauses all", True)

            tab = contexts["iPad"].new_page()               # a second tab on the iPad takes over from the first
            tab.goto(URL)
            tab.wait_for_function("myId")
            check("a second tab is the same device", tab.evaluate("myId") == ipad.evaluate("myId")
                  and tab.input_value("#join-name") == "iPad")
            tab.click("#join-form button")
            ipad.wait_for_selector("#join", state="visible")
            check("and the first one goes quiet", "another browser" in ipad.inner_text("#join-hint")
                  and tab.evaluate("state.devices.length") == 3)
            ipad.click("#join-form button")
            tab.wait_for_selector("#join", state="visible")
            check("and can take over again", ipad.evaluate("joined && player.ctx.state === 'running'"))
            check("no page errors", not errors, errors or "")
    finally:
        server.terminate()
        server.wait(5)


if __name__ == "__main__":
    main()
    print("\nALL PASS" if not failures else f"\n{len(failures)} FAILED")
    sys.exit(1 if failures else 0)
