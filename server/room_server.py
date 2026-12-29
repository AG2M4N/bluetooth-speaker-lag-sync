#!/usr/bin/env python3
"""
Speaker Room: a local server that turns every PC, tablet and phone on your
network into one synchronized speaker system. Devices only need a browser.

  python room_server.py              start on port 8765 and open the page
  python room_server.py --port 9000  use another port
  python room_server.py --no-open    don't open a browser

How it stays in sync:
  * Every device measures its offset to this server's clock (NTP style).
  * "Play" means "position 0 is heard at server time T". Each device schedules
    its audio for T, minus its own output latency.
  * Devices keep comparing where they are with where they should be, and speed
    up or slow down by a fraction of a percent to stay there.
  * Live sound works the same way: EchoSync (the Mac app) sends what the Mac is
    playing, stamped with the time it was captured, and every device plays it a
    fixed delay later.

Songs live in a temporary folder and are deleted when the server stops.
"""
from __future__ import annotations

import argparse
import asyncio
import contextlib
import ipaddress
import json
import math
import os
import secrets
import shutil
import signal
import socket
import struct
import sys
import tempfile
import threading
import time
import webbrowser
from pathlib import Path
from urllib.parse import urlsplit

try:
    import segno
    from aiohttp import WSMsgType, web
except ImportError:
    sys.exit("Speaker Room needs two small packages. Install them with:\n"
             "  python3 -m pip install -r requirements.txt\n"
             "or use the start script (start.command, start.sh or start.bat), which does it for you.")

STATIC = Path(__file__).resolve().parent / "static"
MAX_TRACK_BYTES = 400 * 1024 * 1024
MAX_TOTAL_BYTES = 4 * 1024 * 1024 * 1024
MAX_TRACK_SECONDS = 15 * 60
MAX_LAG_MS = 1500
READY_TIMEOUT = 12.0     # how long "play" waits for slow devices before starting without them
START_LEAD_MS = 500      # time for the start message to reach everyone
LIVE_DELAY_MS = 900      # how far live sound runs behind at first, so Wi-Fi hiccups aren't heard
MAX_LIVE_DELAY_MS = 5000 # how far it may grow for a device whose Wi-Fi pauses for longer
MAX_LIVE_CHUNK = 16 + 192_000 * 4 // 2


def now_ms() -> float:
    return time.perf_counter() * 1000   # monotonic() only ticks every 16 ms on older Windows Pythons


def num(value, lo: float, hi: float, default: float) -> float:
    """A finite number clamped to [lo, hi], or the default for anything else."""
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value):
        return default
    return min(hi, max(lo, float(value)))


def text(value, limit: int, default: str) -> str:
    if not isinstance(value, str):
        return default
    return "".join(c for c in value if c.isprintable()).strip()[:limit] or default


class Profile:
    """One physical device: its name and settings, kept whichever browser it uses."""

    def __init__(self, kind: str, name: str, volume: float = 1.0, lag: float = 0.0, id: str = "", address: str = "",
                 keys=(), seen: float = 0.0, reserve: float = 0.0):
        self.id = id or secrets.token_hex(4)
        self.kind, self.name, self.volume, self.lag = kind, name, volume, lag
        self.address = address                 # where it was last seen
        self.keys = list(keys)[-20:]           # one per browser it has used
        self.seen = seen
        self.reserve = reserve                 # ms of live sound its connection has needed in reserve


class Profiles:
    """Recognises devices. A browser that has been here before is known by its key. A new browser is matched
    by network address and kind of device, so another browser on the same iPad is still that iPad."""

    def __init__(self, path: Path | None = None):
        self.path, self.all, self.pending = path, [], None
        with contextlib.suppress(OSError, ValueError, TypeError, AttributeError):
            if path:
                for p in json.loads(path.read_text("utf-8"))[:200]:
                    self.all.append(Profile(text(p.get("kind"), 40, "Device"), text(p.get("name"), 40, "Device"),
                                            num(p.get("volume"), 0, 1, 1), num(p.get("lag"), 0, MAX_LAG_MS, 0),
                                            str(p["id"]), str(p["address"]), map(str, p["keys"]), num(p.get("seen"), 0, 1e12, 0),
                                            num(p.get("reserve"), 0, MAX_LIVE_DELAY_MS, 0)))

    def find(self, key: str, address: str, kind: str, hello: dict) -> Profile:
        found = next((p for p in self.all if key and key in p.keys), None)
        if not found:
            here = [p for p in self.all if p.address == address and p.kind == kind]
            found = max(here, key=lambda p: p.seen, default=None)
        if not found:
            found = Profile(kind, text(hello.get("name"), 40, kind), num(hello.get("volume"), 0, 1, 1),
                            num(hello.get("lag"), 0, MAX_LAG_MS, 0))
            self.all.append(found)
        if key and key not in found.keys:
            found.keys = [*found.keys[-19:], key]
        found.address, found.seen = address, time.time()
        self.all = sorted(self.all, key=lambda p: p.seen)[-200:]
        self.save_soon()
        return found

    def save_soon(self):
        if self.path and not self.pending:
            self.pending = asyncio.get_running_loop().call_later(1, self.save)

    def save(self):
        self.pending = None
        if self.path:
            with contextlib.suppress(OSError):
                self.path.parent.mkdir(parents=True, exist_ok=True)
                temporary = self.path.with_suffix(".tmp")
                temporary.write_text(json.dumps([vars(p) for p in self.all], indent=1), "utf-8")
                temporary.replace(self.path)


class Device:
    """One open connection. Several can belong to the same physical device, but only one of them plays."""

    def __init__(self, cid: str, ws: web.WebSocketResponse, address: str = "", sharing: bool = False):
        self.cid, self.ws, self.address, self.sharing = cid, ws, address, sharing
        self.outbox: asyncio.Queue[bytes] = asyncio.Queue(maxsize=80)   # live audio, about 8 s
        self.profile: Profile | None = None    # known once it has said hello
        self.joined = False       # True once the person tapped Join (browsers need a tap to allow sound)
        self.ready: set[str] = set()   # tracks this device has downloaded and decoded
        self.failed: set[str] = set()
        self.drift = None         # reported sync error in ms
        self.rtt = None

    @property
    def id(self) -> str:
        return self.profile.id if self.profile else ""

    @property
    def lag(self) -> float:
        return self.profile.lag if self.profile else 0.0

    async def pump(self):
        """Sends live audio at this device's own pace, so a slow one can't hold up the rest."""
        with contextlib.suppress(ConnectionError, RuntimeError):
            while True:
                await self.ws.send_bytes(await self.outbox.get())

    def public(self, current, sharer) -> dict:
        # A page on the sharing computer must stay quiet: its sound would be captured and sent round again.
        muted = bool(sharer) and not self.sharing and self.address == sharer.address
        p = self.profile
        return dict(id=p.id, name=p.name, joined=self.joined, volume=p.volume, lag=p.lag,
                    sharing=self.sharing, muted=muted,
                    ready=current in self.ready, failed=current in self.failed, drift=self.drift, rtt=self.rtt)


class Room:
    def __init__(self, folder: Path, data: Path | None = None):
        self.folder = folder
        self.profiles = Profiles(data)
        self.devices: dict[str, Device] = {}
        self.queue: list[dict] = []
        self.current: str | None = None
        self.status = "stopped"       # stopped | loading | playing | paused
        self.position = 0.0           # seconds, while not playing
        self.start_at = 0.0           # server ms at which position 0 is heard, while playing
        self.master, self.repeat = 1.0, False
        self.sharer: Device | None = None     # the computer sending live sound
        self.live_rate, self.live_epoch = 48_000, 0
        self.reserve = LIVE_DELAY_MS
        self.changed = asyncio.Event()
        self.task: asyncio.Task | None = None

    # ── state

    def listed(self) -> list[Device]:
        """One connection per physical device: the one that plays, or else the newest."""
        best: dict[str, Device] = {}
        for d in self.devices.values():
            if d.profile and (d.id not in best or d.joined or not best[d.id].joined):
                best[d.id] = d
        return list(best.values())

    def device(self, pid) -> Device | None:
        return next((d for d in self.listed() if d.id == pid), None) if pid else None

    def track(self, tid):
        return next((t for t in self.queue if t["id"] == tid), None)

    def index(self) -> int:
        return next((i for i, t in enumerate(self.queue) if t["id"] == self.current), -1)

    def current_position(self) -> float:
        if self.status != "playing":
            return self.position
        t = self.track(self.current)
        return min(t["duration"] if t else 0.0, max(0.0, (now_ms() - self.start_at) / 1000))

    def upcoming(self) -> str | None:
        """The track to preload next."""
        i = self.index()
        if i + 1 < len(self.queue):
            return self.queue[i + 1]["id"]
        return self.queue[0]["id"] if self.repeat and self.queue else None

    def live(self) -> dict | None:
        if not self.sharer:
            return None
        slowest = max([d.lag for d in self.devices.values() if d.joined and not d.sharing], default=0.0)
        return dict(id=self.sharer.id, name=self.sharer.profile.name, rate=self.live_rate, epoch=self.live_epoch,
                    delay=self.reserve + slowest)

    def snapshot(self) -> dict:
        return dict(live=self.live(), t="state", queue=self.queue, current=self.current, next=self.upcoming(), status=self.status,
                    position=self.position, startAt=self.start_at, master=self.master, repeat=self.repeat,
                    devices=[d.public(self.current, self.sharer) for d in self.listed()])

    async def send(self, device: Device, message: dict):
        with contextlib.suppress(ConnectionError, RuntimeError, asyncio.TimeoutError):
            await asyncio.wait_for(device.ws.send_str(json.dumps(message)), 5)

    async def broadcast(self, message: dict | None = None):
        message = message or self.snapshot()
        await asyncio.gather(*(self.send(d, message) for d in list(self.devices.values())))

    # ── playback

    def _cancel(self):
        if self.task and self.task is not asyncio.current_task():
            self.task.cancel()
        self.task = None

    async def play(self, tid: str | None = None, position: float | None = None):
        track = self.track(tid or self.current) or (self.queue[0] if self.queue else None)
        if not track:
            return
        if position is None:
            position = self.current_position() if track["id"] == self.current else 0.0
        if position >= track["duration"] - 0.05:
            position = 0.0
        self._cancel()
        await self.end_live()
        self.current, self.position, self.status = track["id"], max(0.0, position), "loading"
        self.task = asyncio.create_task(self._run(track))
        await self.broadcast()

    async def _run(self, track: dict):
        """Wait until every joined device has the song, start it together, then move on at the end."""
        deadline = time.monotonic() + READY_TIMEOUT
        while True:
            self.changed.clear()
            waiting = [d for d in self.devices.values()
                       if d.joined and not d.sharing and track["id"] not in d.ready and track["id"] not in d.failed]
            left = deadline - time.monotonic()
            if not waiting or left <= 0:
                break
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.changed.wait(), left)
        # Devices with slow speakers must start early, so leave room for the slowest.
        lead = START_LEAD_MS + max([d.lag for d in self.devices.values() if d.joined], default=0.0)
        self.start_at = now_ms() + lead - self.position * 1000
        self.status = "playing"
        await self.broadcast()
        await asyncio.sleep(max(0.0, (self.start_at - now_ms()) / 1000 + track["duration"]) + 0.15)
        await self.skip(1, automatic=True)

    async def pause(self):
        if self.status in ("playing", "loading"):
            self.position = self.current_position()
            self._cancel()
            self.status = "paused"
            await self.broadcast()

    async def stop(self):
        self._cancel()
        self.status, self.position = "stopped", 0.0
        await self.broadcast()

    async def skip(self, step: int, automatic: bool = False):
        if not self.queue:
            return await self.stop()
        i = self.index() + step
        if 0 <= i < len(self.queue):
            await self.play(self.queue[i]["id"], 0.0)
        elif self.repeat or not automatic:
            await self.play(self.queue[i % len(self.queue)]["id"], 0.0)
        else:
            await self.stop()

    async def remove(self, tid):
        track = self.track(tid)
        if not track:
            return
        was_current, i = tid == self.current, self.index()
        self.queue.remove(track)
        (self.folder / f"{tid}.wav").unlink(missing_ok=True)
        for d in self.devices.values():
            d.ready.discard(tid)
            d.failed.discard(tid)
        if was_current:
            active = self.status in ("playing", "loading")
            self._cancel()
            self.current, self.status, self.position = None, "stopped", 0.0
            if self.queue:
                nxt = self.queue[min(i, len(self.queue) - 1)]["id"]
                if active:
                    return await self.play(nxt, 0.0)
                self.current = nxt
        await self.broadcast()

    async def move(self, tid, step: int):
        track = self.track(tid)
        if track:
            i = self.queue.index(track)
            self.queue.insert(max(0, min(len(self.queue) - 1, i + step)), self.queue.pop(i))
            await self.broadcast()

    # ── live sound

    async def begin_live(self, device: Device, rate: int):
        if self.sharer is not device:
            await self.end_live()
        await self.pause()
        if self.sharer is not device:
            # Start with what the devices here needed before, a little less each time in case it has got better.
            self.reserve = LIVE_DELAY_MS
            for d in self.listed():
                d.profile.reserve = d.profile.reserve * 0.9 if d.profile.reserve > LIVE_DELAY_MS else 0.0
                if d.joined:
                    self.reserve = max(self.reserve, d.profile.reserve)
        self.sharer, self.live_rate = device, rate
        self.live_epoch += 1
        await self.broadcast()

    async def end_live(self):
        """The last thing someone asked for wins: playing a song ends live sound and the other way round."""
        sharer, self.sharer = self.sharer, None
        for d in self.devices.values():
            while not d.outbox.empty():
                d.outbox.get_nowait()
        if sharer:
            await self.send(sharer, dict(t="stopped"))
            await self.broadcast()

    def make_room_for(self, device: Device, late: float) -> bool:
        """Sound reached a device `late` ms after it was captured. Keep more in reserve if that was too close."""
        need = min(MAX_LIVE_DELAY_MS, math.ceil((late * 1.25 + 250) / 250) * 250)
        if not self.sharer or need <= LIVE_DELAY_MS:
            return False
        device.profile.reserve = max(device.profile.reserve, need)
        self.profiles.save_soon()
        if need <= self.reserve:
            return False
        self.reserve = need
        return True

    def relay(self, device: Device, chunk: bytes):
        """One chunk of live sound: f64 first sample number, f64 server time in ms, then 16-bit stereo."""
        if device is not self.sharer or not 16 < len(chunk) <= MAX_LIVE_CHUNK or len(chunk) % 4:
            return
        if not all(math.isfinite(v) and 0 <= v < 1e15 for v in struct.unpack_from("<dd", chunk)):
            return
        for d in self.devices.values():
            if d.joined and d.address != device.address:
                if d.outbox.full():
                    d.outbox.get_nowait()
                d.outbox.put_nowait(chunk)

    # ── messages from devices

    async def hello(self, device: Device, m: dict):
        kind = "Shared Mac" if device.sharing else text(m.get("kind"), 40, "Device")
        key = "" if device.sharing else text(m.get("key"), 64, "")
        if not device.profile:
            device.profile = self.profiles.find(key, device.address, kind, m)
        device.joined = m.get("joined") is True or device.sharing
        await self.send(device, dict(t="welcome", id=device.id, name=device.profile.name))
        if device.joined:
            # Someone moved to another browser or tab on the same device: that one plays now, not both.
            for other in list(self.devices.values()):
                if other is not device and other.id == device.id and other.joined:
                    other.joined = False
                    await self.send(other, dict(t="replaced"))
            if self.sharer:
                self.reserve = max(self.reserve, device.profile.reserve)
        self.changed.set()
        if device.sharing:
            return await self.begin_live(device, int(num(m.get("rate"), 8000, 192_000, 48_000)))
        await self.broadcast()

    async def handle(self, device: Device, m: dict):
        kind = m.get("t")
        tid = m.get("id") if isinstance(m.get("id"), str) else None
        if kind == "ping":
            return await self.send(device, dict(t="pong", c=num(m.get("c"), 0, 1e15, 0), s=now_ms()))
        if kind == "report":
            if not device.joined:
                return
            device.drift = round(num(m.get("drift"), -9999, 9999, 0), 1) if m.get("drift") is not None else None
            device.rtt = round(num(m.get("rtt"), 0, 99999, 0), 1)
            if self.make_room_for(device, num(m.get("late"), 0, MAX_LIVE_DELAY_MS, 0)):
                await self.broadcast()
            return await self.broadcast(dict(t="sync", id=device.id, drift=device.drift, rtt=device.rtt))
        if kind in ("ready", "failed", "dropped"):
            if self.track(tid):
                device.ready.discard(tid)
                device.failed.discard(tid)
                if kind != "dropped":
                    getattr(device, kind).add(tid)
                self.changed.set()
                await self.broadcast()
        elif kind == "hello":
            await self.hello(device, m)
        elif kind == "device":
            target = self.device(tid)
            if target:
                p = target.profile
                p.name = text(m.get("name"), 40, p.name)
                p.volume = num(m.get("volume"), 0, 1, p.volume)
                p.lag = num(m.get("lag"), 0, MAX_LAG_MS, p.lag)
                self.profiles.save_soon()
                await self.broadcast()
        elif kind == "play":
            position = m.get("position")
            await self.play(tid, None if position is None else num(position, 0, MAX_TRACK_SECONDS, 0))
        elif kind == "seek":
            position = num(m.get("position"), 0, MAX_TRACK_SECONDS, 0)
            if self.status in ("playing", "loading"):
                await self.play(None, position)
            elif self.track(self.current):
                self.position, self.status = min(position, self.track(self.current)["duration"]), "paused"
                await self.broadcast()
        elif kind == "pause":
            await self.pause()
        elif kind in ("next", "prev"):
            if kind == "prev" and self.current_position() > 3:
                await self.play(None, 0.0)
            else:
                await self.skip(1 if kind == "next" else -1)
        elif kind == "remove":
            await self.remove(tid)
        elif kind == "move":
            await self.move(tid, 1 if num(m.get("step"), -1, 1, 0) > 0 else -1)
        elif kind == "room":
            self.master = num(m.get("master"), 0, 1, self.master)
            if isinstance(m.get("repeat"), bool):
                self.repeat = m["repeat"]
            await self.broadcast()
        elif kind == "unshare":
            await self.end_live()
        elif kind == "chirp" and self.device(tid):   # Auto-sync: one device chirps, a microphone listens
            await self.broadcast(dict(t="chirp", id=tid, at=now_ms() + 1200))
        elif kind == "tick":   # sync test: everyone clicks at the same moments
            lead = START_LEAD_MS + max([d.lag for d in self.listed()], default=0.0)
            await self.broadcast(dict(t="tick", at=now_ms() + lead, count=12, every=500))


# ── network helpers

def local_addresses() -> list[str]:
    """This computer's addresses, the one used for the home network first."""
    found = []
    with contextlib.suppress(OSError):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 9))   # picks a route; sends nothing
            found.append(s.getsockname()[0])
    with contextlib.suppress(OSError):
        found += [a[4][0] for a in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)]
    return [a for a in dict.fromkeys(found) if not a.startswith(("127.", "169.254."))]


def host_allowed(host: str) -> bool:
    """Only answer to local names, so a website can't reach the server by pointing its own name here."""
    name = (urlsplit("//" + host).hostname or "").lower().rstrip(".")
    with contextlib.suppress(ValueError):
        ipaddress.ip_address(name)
        return True
    return bool(name) and ("." not in name or name.endswith((".local", ".lan", ".home", ".home.arpa", ".internal")))


@web.middleware
async def guard(request: web.Request, handler):
    if not host_allowed(request.host):
        raise web.HTTPForbidden(text="Open this server by its IP address.")
    origin = request.headers.get("Origin")
    if origin and urlsplit(origin).netloc.lower() != request.host.lower():
        raise web.HTTPForbidden(text="Requests from other websites are not allowed.")
    response = await handler(request)
    if not response.prepared:
        response.headers.setdefault("Cache-Control", "no-cache")
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
    return response


# ── routes

ROOM = web.AppKey("room", Room)
PORT = web.AppKey("port", int)


async def page(_):
    return web.FileResponse(STATIC / "index.html")


async def info(request):
    port = request.app[PORT]
    return web.json_response(dict(urls=[f"http://{a}:{port}" for a in local_addresses()]))


async def qr(request):
    addresses = local_addresses() or ["127.0.0.1"]
    code = segno.make(f"http://{addresses[0]}:{request.app[PORT]}", error="m")
    return web.Response(body=code.svg_inline(scale=8, border=2, dark="#0b0b0b", light="#ffffff").replace(
        "<svg ", '<svg xmlns="http://www.w3.org/2000/svg" ', 1).encode(), content_type="image/svg+xml")


async def upload(request):
    """Receives a song as WAV. The sender's browser has already decoded it, so every
    device plays exactly the same samples whatever format the original was."""
    room = request.app[ROOM]
    try:
        duration = float(request.query.get("duration", ""))
    except ValueError:
        duration = 0.0
    if not 0 < duration <= MAX_TRACK_SECONDS:
        raise web.HTTPBadRequest(text=f"Songs can be up to {MAX_TRACK_SECONDS // 60} minutes long.")
    used = sum(t["size"] for t in room.queue)
    tid = secrets.token_hex(8)
    path, size = room.folder / f"{tid}.wav", 0
    try:
        with path.open("wb") as f:
            async for chunk in request.content.iter_chunked(256 * 1024):
                size += len(chunk)
                if size > MAX_TRACK_BYTES or used + size > MAX_TOTAL_BYTES:
                    raise web.HTTPRequestEntityTooLarge(max_size=MAX_TRACK_BYTES, actual_size=size,
                                                        text="That's too big. Remove some songs first.")
                f.write(chunk)
        with path.open("rb") as f:
            head = f.read(12)
        if head[:4] != b"RIFF" or head[8:12] != b"WAVE":
            raise web.HTTPBadRequest(text="Expected WAV audio.")
    except BaseException:
        path.unlink(missing_ok=True)
        raise
    track = dict(id=tid, title=text(request.query.get("title"), 120, "Untitled"), duration=duration, size=size)
    room.queue.append(track)
    if room.current is None:
        room.current = tid
    await room.broadcast()
    return web.json_response(track)


async def audio(request):
    room, tid = request.app[ROOM], request.match_info["tid"]
    if not room.track(tid):
        raise web.HTTPNotFound()
    return web.FileResponse(room.folder / f"{tid}.wav",
                            headers={"Cache-Control": "private, max-age=86400", "Content-Type": "audio/wav"})


def address_of(request) -> str:
    """Who is calling; this computer counts as one address however it connects."""
    remote = (request.remote or "").removeprefix("::ffff:")
    return "here" if remote in ("127.0.0.1", "::1", *local_addresses()) else remote


async def socket_handler(request):
    """/ws is a page in a browser; /share is EchoSync sending live sound."""
    room = request.app[ROOM]
    sharing = request.path == "/share"
    ws = web.WebSocketResponse(heartbeat=25, max_msg_size=MAX_LIVE_CHUNK if sharing else 64 * 1024)
    await ws.prepare(request)
    device = Device(secrets.token_hex(4), ws, address_of(request), sharing)
    room.devices[device.cid] = device
    pump = asyncio.create_task(device.pump())
    try:
        async for msg in ws:
            if msg.type == WSMsgType.BINARY and sharing:
                room.relay(device, msg.data)
            if msg.type != WSMsgType.TEXT:
                continue
            try:
                data = json.loads(msg.data)
            except ValueError:
                continue
            if isinstance(data, dict):
                await room.handle(device, data)
    finally:
        pump.cancel()
        room.devices.pop(device.cid, None)
        if room.sharer is device:
            await room.end_live()
        room.changed.set()
        await room.broadcast()
    return ws


def make_app(port: int = 8765, data: Path | None = None) -> web.Application:
    app = web.Application(middlewares=[guard], client_max_size=MAX_TRACK_BYTES)
    folder = Path(tempfile.mkdtemp(prefix="speaker-room-"))
    app[ROOM], app[PORT] = Room(folder, data), port

    async def close(app):
        for d in list(app[ROOM].devices.values()):
            with contextlib.suppress(Exception):
                await d.ws.close(code=1001)
        app[ROOM]._cancel()
        app[ROOM].profiles.save()

    async def cleanup(_):
        shutil.rmtree(folder, ignore_errors=True)

    async def ready(app):
        app[ROOM].changed = asyncio.Event()   # Python 3.9 ties it to the loop that is running now

    app.on_startup.append(ready)
    app.on_shutdown.append(close)
    app.on_cleanup.append(cleanup)
    app.add_routes([web.get("/", page), web.get("/ws", socket_handler), web.get("/share", socket_handler), web.get("/api/info", info),
                    web.get("/qr.svg", qr), web.post("/upload", upload),
                    web.get("/audio/{tid:[0-9a-f]{16}}.wav", audio), web.static("/static", STATIC)])
    return app


def main():
    ap = argparse.ArgumentParser(description="Play music in sync on every device on your network.")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--host", default="0.0.0.0", help="address to listen on (default: whole local network)")
    ap.add_argument("--no-open", action="store_true", help="don't open the page in a browser")
    ap.add_argument("--devices", type=Path, default=Path.home() / ".speaker-room" / "devices.json",
                    help="where device names and settings are remembered")
    ap.add_argument("--stop-with-stdin", action="store_true", help=argparse.SUPPRESS)   # used by EchoSync
    args = ap.parse_args()

    with contextlib.suppress(OSError):
        with socket.create_connection(("127.0.0.1", args.port), 0.3):
            sys.exit(f"Port {args.port} is already in use. Is Speaker Room already running? "
                     f"Otherwise try --port {args.port + 1}")

    print("\nSpeaker Room is running.\n")
    print(f"  On this computer:  http://localhost:{args.port}")
    for a in local_addresses():
        print(f"  On other devices:  http://{a}:{args.port}")
    print("\nAll devices must be on the same network. Press Ctrl+C to stop.\n", flush=True)

    def stop_with_stdin():
        sys.stdin.buffer.read()          # returns once EchoSync closes it or is gone
        os.kill(os.getpid(), signal.SIGTERM)

    if args.stop_with_stdin:
        threading.Thread(target=stop_with_stdin, daemon=True).start()

    async def opened(_):
        if not args.no_open:
            asyncio.get_running_loop().call_later(0.7, webbrowser.open, f"http://localhost:{args.port}")

    app = make_app(args.port, args.devices)
    app.on_startup.append(opened)
    web.run_app(app, host=args.host, port=args.port, print=None, access_log=None)


if __name__ == "__main__":
    main()
