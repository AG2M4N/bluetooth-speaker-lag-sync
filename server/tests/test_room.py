#!/usr/bin/env python3
"""Server tests (no browser or sound needed):  python server/tests/test_room.py"""
import asyncio
import json
import struct
import sys
import tempfile
from pathlib import Path

import aiohttp
from aiohttp import web

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import room_server as rs  # noqa: E402

failures = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + (f"  ({detail})" if detail and not cond else ""))
    if not cond:
        failures.append(name)


def wav(seconds, rate=8000):
    data = b"\0\0" * int(seconds * rate)
    return (b"RIFF" + struct.pack("<I", 36 + len(data)) + b"WAVEfmt " +
            struct.pack("<IHHIIHH", 16, 1, 1, rate, rate * 2, 2, 16) + b"data" + struct.pack("<I", len(data)) + data)


class Client:
    """A pretend device: loads songs instantly unless told not to."""

    def __init__(self, session, base, name, lag=0, loads=True, key=None, kind=None, joined=True):
        self.session, self.base, self.name, self.lag, self.loads = session, base, name, lag, loads
        self.key, self.kind, self.joined, self.replaced = key or f"key-{name}", kind or name, joined, False
        self.state, self.ticks, self.pongs, self.id = None, [], [], None

    async def __aenter__(self):
        self.ws = await self.session.ws_connect(self.base + "/ws")
        self.task = asyncio.create_task(self.read())
        await self.send(t="hello", key=self.key, kind=self.kind, name=self.name, lag=self.lag, volume=1, joined=self.joined)
        return self

    async def __aexit__(self, *_):
        await self.ws.close()
        self.task.cancel()

    async def send(self, **m):
        await self.ws.send_str(json.dumps(m))

    async def read(self):
        sent = set()
        async for msg in self.ws:
            m = json.loads(msg.data)
            if m["t"] == "welcome":
                self.id = m["id"]
            elif m["t"] == "state":
                self.state = m
                for tid in (m["current"], m["next"]):
                    if self.loads and tid and tid not in sent:
                        sent.add(tid)
                        await self.send(t="ready", id=tid)
            elif m["t"] == "replaced":
                self.replaced = True
            elif m["t"] == "tick":
                self.ticks.append(m)
            elif m["t"] == "pong":
                self.pongs.append(m)

    async def until(self, cond, timeout=4):
        for _ in range(int(timeout / 0.02)):
            if self.state and cond(self.state):
                return True
            await asyncio.sleep(0.02)
        return False


async def main():
    data = Path(tempfile.mkdtemp()) / "devices.json"
    app = rs.make_app(0, data)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    port = site._server.sockets[0].getsockname()[1]
    base, room = f"http://127.0.0.1:{port}", app[rs.ROOM]

    async with aiohttp.ClientSession() as http:
        async def add(title, seconds, body=None, **headers):
            async with http.post(base + "/upload", params=dict(title=title, duration=str(seconds)),
                                 data=wav(seconds) if body is None else body, headers=headers) as r:
                return r.status, (await r.json() if r.status == 200 else await r.text())

        # ── pages and safety
        for path in ("/", "/static/app.js", "/static/style.css", "/qr.svg", "/api/info"):
            async with http.get(base + path) as r:
                check(f"serves {path}", r.status == 200)
        async with http.get(base + "/", headers={"Host": "evil.example.com"}) as r:
            check("refuses foreign host names", r.status == 403)
        check("refuses uploads from other websites", (await add("x", 1, Origin="http://evil.example.com"))[0] == 403)
        try:
            await http.ws_connect(base + "/ws", headers={"Origin": "http://evil.example.com"})
            check("refuses sockets from other websites", False)
        except aiohttp.WSServerHandshakeError as e:
            check("refuses sockets from other websites", e.status == 403)
        check("refuses files that aren't WAV", (await add("x", 1, b"<html>not audio</html>"))[0] == 400)
        check("refuses very long songs", (await add("x", 3600, wav(1)))[0] == 400)
        check("refuses nonsense lengths", (await add("x", "nan", wav(1)))[0] == 400)
        check("leaves no files after refusals", not list(room.folder.iterdir()))
        async with http.get(base + "/audio/../room_server.py") as r:
            check("no path tricks", r.status == 404)

        # ── playing together
        async with Client(http, base, "Mac", lag=300) as a, Client(http, base, "iPad") as b:
            _, one = await add("One", 1.2)
            _, two = await add("Two <b>", 30)
            await a.until(lambda s: len(s["queue"]) == 2 and len(s["devices"]) == 2)
            async with http.get(f"{base}/audio/{one['id']}.wav") as r:
                check("songs download intact", await r.read() == wav(1.2))
            await b.send(t="play")
            check("both devices start", await a.until(lambda s: s["status"] == "playing")
                  and await b.until(lambda s: s["status"] == "playing"))
            check("with the same start time", a.state["startAt"] == b.state["startAt"])
            check("leaving time for the slowest speaker", a.state["startAt"] - rs.now_ms() > 600)
            check("moves to the next song by itself", await a.until(
                lambda s: s["current"] == two["id"] and s["status"] == "playing"))
            await a.send(t="seek", position=10)
            await a.until(lambda s: s["status"] == "playing" and rs.now_ms() - s["startAt"] > 8000)
            await asyncio.sleep(1)
            await a.send(t="pause")
            check("pauses where it was", await a.until(lambda s: s["status"] == "paused")
                  and 10 <= a.state["position"] < 11.5, a.state["position"])
            await a.send(t="play")
            check("resumes from there", await a.until(lambda s: s["status"] == "playing")
                  and abs(a.state["position"] - room.position) < 0.01 and room.position >= 10)

            # ── controls
            await a.send(t="device", id=b.id, volume=0.4, lag=250, name="Kitchen")
            check("one device can adjust another", await b.until(
                lambda s: any(d["name"] == "Kitchen" and d["lag"] == 250 and d["volume"] == 0.4 for d in s["devices"])))
            await a.send(t="tick")
            await asyncio.sleep(0.2)
            check("sync test reaches everyone at one time", a.ticks and b.ticks and a.ticks[0]["at"] == b.ticks[0]["at"])
            await a.ws.send_str('{"t":"device","id":"%s","volume":NaN,"lag":1e999}' % b.id)
            for junk in ("[]", "nope", '{"t":5}', '{"t":"play","id":{"a":1}}', '{"t":"room","master":"loud"}'):
                await a.ws.send_str(junk)
            await a.send(t="ping", c=5)
            await asyncio.sleep(0.2)
            check("ignores broken messages", a.pongs and room.device(b.id).profile.volume == 0.4 and room.master == 1)
            await a.send(t="move", id=two["id"], step=-1)
            check("reorders", await a.until(lambda s: s["queue"][0]["id"] == two["id"]))
            await a.send(t="remove", id=two["id"])
            check("removing the current song plays the next", await a.until(
                lambda s: s["current"] == one["id"] and s["status"] == "playing" and len(s["queue"]) == 1))
            check("and deletes its file", len(list(room.folder.iterdir())) == 1)
            check("stops at the end of the queue", await a.until(lambda s: s["status"] == "stopped", 5))

            # ── a device that never finishes loading must not block the room
            rs.READY_TIMEOUT = 0.8
            async with Client(http, base, "Slow", loads=False):
                await a.until(lambda s: len(s["devices"]) == 3)
                await a.send(t="play", id=one["id"], position=0)
                check("waits for a slow device", await a.until(lambda s: s["status"] == "loading"))
                check("then starts without it", await a.until(lambda s: s["status"] == "playing", 2))
            check("forgets devices that leave", await a.until(lambda s: len(s["devices"]) == 2))

        # ── one entry per physical device
        async with Client(http, base, "Den iPad", lag=120, key="safari", kind="Tablet") as safari:
            await safari.until(lambda s: len(s["devices"]) == 1)
            async with Client(http, base, "iPad", key="chrome", kind="Tablet", joined=False) as chrome:
                await chrome.until(lambda s: s["devices"])
                check("another browser is the same device", chrome.id == safari.id and len(chrome.state["devices"]) == 1)
                check("with the same name and lag", (d := chrome.state["devices"][0])["name"] == "Den iPad" and d["lag"] == 120)
                check("just opening the page takes nothing over", d["joined"] and not safari.replaced)
                await chrome.send(t="hello", key="chrome", kind="Tablet", name="iPad", joined=True)
                await asyncio.sleep(0.2)
                check("joining there makes the first one step aside", safari.replaced and not chrome.replaced
                      and sum(d.joined for d in room.devices.values()) == 1)
                async with Client(http, base, "Mac", key="other", kind="Mac") as mac:
                    await mac.until(lambda s: len(s["devices"]) == 2)
                    check("a different kind of device stays separate", mac.id != safari.id)
        rs.address_of = lambda request: "10.0.0.9"
        async with Client(http, base, "x", key="chrome", kind="Tablet") as moved:
            await moved.until(lambda s: s["devices"])
            check("a known browser is recognised at a new address", moved.id == safari.id)
        rs.address_of = lambda request: "10.0.0.10"
        async with Client(http, base, "Guest iPad", key="guest", kind="Tablet") as guest:
            await guest.until(lambda s: s["devices"])
            check("a second iPad is its own device", guest.id != safari.id)

    folder = room.folder
    await runner.cleanup()
    check("deletes songs on exit", not folder.exists())
    again = rs.Profiles(data)
    check("remembers devices after a restart", {p.name for p in again.all} >= {"Den iPad", "Guest iPad", "Kitchen"}
          and next(p for p in again.all if p.name == "Den iPad").lag == 120)
    data.write_text('[{"id": 3}, "junk"')
    check("survives a damaged settings file", rs.Profiles(data).all == [])
    data.unlink()


asyncio.run(asyncio.wait_for(main(), 50))
print("\nALL PASS" if not failures else f"\n{len(failures)} FAILED")
sys.exit(1 if failures else 0)
