#!/usr/bin/env python3
"""
Live sound over bad Wi-Fi: a device whose connection pauses for 1.4 s every few seconds, like an iPad
saving power. The room must notice, keep more sound in reserve, and then play without stopping.
  pip install playwright numpy && playwright install webkit
  python server/tests/test_wifi.py
"""
import asyncio
import sys
import threading
import time
from pathlib import Path

from playwright.sync_api import sync_playwright

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_live as live  # noqa: E402
from test_sync import start_server  # noqa: E402

PORT, WIFI = 8795, 8794
PAUSE, EVERY = 1.4, 4.0
failures = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + (f"  ({detail})" if detail != "" else ""), flush=True)
    if not cond:
        failures.append(name)


class Wifi(threading.Thread):
    """Passes traffic on, except that everything towards the device waits out each pause."""

    def __init__(self):
        super().__init__(daemon=True)
        self.bad = False

    def run(self):
        asyncio.run(self.serve())

    async def serve(self):
        async def client(reader, writer):
            up_reader, up_writer = await asyncio.open_connection("127.0.0.1", PORT)

            async def pump(source, sink, pauses):
                try:
                    while data := await source.read(65536):
                        while pauses and self.bad and time.monotonic() % EVERY < PAUSE:
                            await asyncio.sleep(0.02)
                        sink.write(data)
                        await sink.drain()
                except OSError:
                    pass
                sink.close()
            await asyncio.gather(pump(reader, up_writer, False), pump(up_reader, writer, True))
        server = await asyncio.start_server(client, "127.0.0.1", WIFI)
        await server.serve_forever()


def main():
    server, wifi = start_server(PORT), Wifi()
    live.URL = f"http://127.0.0.1:{PORT}"
    try:
        time.sleep(1.5)
        wifi.start()
        with sync_playwright() as p:
            browser, pages = p.webkit.launch(), {}
            for name, port in (("PC", PORT), ("iPad", WIFI)):
                page = pages[name] = browser.new_context().new_page()
                page.goto(f"http://127.0.0.1:{port}")
                page.click("#join-form button")
                page.wait_for_selector("#join", state="hidden")
            pages["PC"].evaluate("send({t: 'room', master: 0})")
            mac = live.FakeMac()
            mac.start()
            for page in pages.values():
                page.wait_for_function("live.info && live.drift !== null", timeout=15000)
            time.sleep(2)
            check("good Wi-Fi keeps the delay short", pages["PC"].evaluate("state.live.delay") <= 1000)
            wifi.bad = True
            time.sleep(10)
            before = pages["iPad"].evaluate("live.gaps")
            check("the pauses are noticed", before >= 1, f"stopped {before} times")
            time.sleep(14)
            gaps = {n: page.evaluate("live.gaps") for n, page in pages.items()}
            delay = pages["PC"].evaluate("state.live.delay")
            check("then the sound never stops again", gaps["iPad"] == before, f"stopped {gaps['iPad'] - before} more times, delay {delay} ms")
            check("the other device was never affected", gaps["PC"] == 0, gaps["PC"])
            ms, at = live.spread(pages)
            check("and they are still together", ms < 15, f"{ms:.1f} ms apart")
            mac.stopping = True
    finally:
        server.terminate()
        server.wait(5)


if __name__ == "__main__":
    main()
    print("\nALL PASS" if not failures else f"\n{len(failures)} FAILED")
    sys.exit(1 if failures else 0)
