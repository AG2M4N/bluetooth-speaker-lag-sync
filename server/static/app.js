"use strict";
/* Speaker Room client: clock sync, scheduled playback and the page itself. */

const $ = id => document.getElementById(id);
const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
const median = a => a.length ? [...a].sort((x, y) => x - y)[a.length >> 1] : 0;
const wait = ms => new Promise(r => setTimeout(r, ms));
const MAX_SECONDS = 15 * 60;
const TOUCH_APPLE = /iPad|iPhone/.test(navigator.userAgent) ||
  (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1);

const saved = {
  get(key, fallback) { try { return JSON.parse(localStorage.getItem("room." + key)) ?? fallback; } catch { return fallback; } },
  set(key, value) { try { localStorage.setItem("room." + key, JSON.stringify(value)); } catch { /* private mode */ } },
};

// ───────────── clock: this device's performance.now() → server time

const clock = {
  samples: [],
  offset: 0,
  rtt: null,
  reset() { this.samples = []; this.rtt = null; },
  get ready() { return this.samples.length >= 8; },
  add(sent, server, received) {
    const rtt = received - sent;
    this.samples.push({ rtt, offset: server - (sent + received) / 2 });
    if (this.samples.length > 40) this.samples.shift();
    // Replies that came back fastest were delayed least, so they are the most accurate.
    const best = [...this.samples].sort((a, b) => a.rtt - b.rtt).slice(0, Math.max(3, this.samples.length >> 2));
    this.offset = median(best.map(s => s.offset));
    this.rtt = best[0].rtt;
  },
  now() { return performance.now() + this.offset; },
};

// ───────────── audio

/** Safari refuses the microphone, without asking, while a page says it only plays sound. */
function audioSession(recording) {
  if (!navigator.audioSession) return;
  // "playback" makes iPads and iPhones ignore the silent switch.
  navigator.audioSession.type = recording ? "play-and-record" : TOUCH_APPLE ? "playback" : "auto";
}

class Player {
  constructor() {
    this.ctx = null;
    this.buffers = new Map();   // track id → AudioBuffer
    this.loading = new Set();
    this.runningSince = null;
    this.map = [];              // recent (audio clock − performance clock) samples, seconds
    this.lag = 0;               // extra speaker lag in ms, set by the user
    this.source = null;
    this.errors = [];
    this.drift = null;
  }

  async unlock() {
    if (this.ctx) return this.ctx.resume();     // back after another browser on this device took over
    audioSession(false);
    this.ctx = new (window.AudioContext || window.webkitAudioContext)({ latencyHint: "playback" });
    this.gain = this.ctx.createGain();
    this.gain.connect(this.ctx.destination);
    await this.ctx.resume();
    setInterval(() => this.sampleClock(), 40);
    for (let i = 0; i < 12; i++) { this.sampleClock(); await wait(20); }
  }

  sampleClock() {
    this.lastTick = performance.now();
    if (this.ctx.state !== "running") { this.map = []; this.runningSince = null; return; }
    // The audio clock runs ahead for a moment while the sound hardware starts, so let it settle first.
    this.runningSince ??= performance.now();
    if (performance.now() - this.runningSince < 700) return;
    this.map.push(this.ctx.currentTime - performance.now() / 1000);
    if (this.map.length > 50) this.map.shift();
  }

  /** Audio-clock time at which to play something so it is heard at the given server time. */
  timeFor(serverMs, lag = this.lag) {
    return (serverMs - clock.offset) / 1000 + this.audioMinusPerf - this.output - lag / 1000;
  }

  /** The other way round: server time at which something played at this audio-clock time is heard. */
  serverAt(time) {
    return (time - this.audioMinusPerf + this.output + this.lag / 1000) * 1000 + clock.offset;
  }

  // currentTime advances in steps, so the largest recent difference is the true one.
  get audioMinusPerf() { return Math.max(...this.map); }
  get output() { return this.ctx.outputLatency || this.ctx.baseLatency || 0; }

  get usable() { return !!this.ctx && this.ctx.state === "running" && this.map.length > 5; }

  setVolume(v) {
    if (this.gain) this.gain.gain.setTargetAtTime(v * v, this.ctx.currentTime, 0.02);
  }

  /** Start (or restart) a track so that its position 0 lines up with server time startAt. */
  start(buffer, startAt) {
    this.halt();
    const zero = this.timeFor(startAt), soonest = this.ctx.currentTime + 0.08;
    const when = Math.max(zero, soonest), position = when - zero;
    if (position >= buffer.duration) return;
    const source = this.ctx.createBufferSource(), fade = this.ctx.createGain();
    source.buffer = buffer;
    source.connect(fade).connect(this.gain);
    if (position > 0) {                      // joining mid-song: fade in to avoid a click
      fade.gain.setValueAtTime(0, when);
      fade.gain.linearRampToValueAtTime(1, when + 0.03);
    }
    source.start(when, position);
    Object.assign(this, { source, fade, startAt, buffer, rate: 1, anchorTime: when, anchorPosition: position, errors: [], drift: null });
  }

  halt() {
    if (!this.source) return;
    const t = this.ctx.currentTime;
    this.fade.gain.cancelScheduledValues(t);
    this.fade.gain.setTargetAtTime(0, t, 0.008);
    try { this.source.stop(t + 0.05); } catch { /* already stopped */ }
    this.source = null;
    this.drift = null;
  }

  /** Compare where we are with where the room is, and gently close the gap. */
  correct() {
    if (!this.source || !this.usable || !clock.ready) return;
    const t = this.ctx.currentTime;
    if (t < this.anchorTime + 0.2) return;
    const position = this.anchorPosition + (t - this.anchorTime) * this.rate;
    if (position >= this.buffer.duration) return;
    this.errors.push(position - (t - this.timeFor(this.startAt)));   // + ahead, − behind (seconds)
    if (this.errors.length > 5) this.errors.shift();
    if (this.errors.length < 3) return;
    const error = median(this.errors);
    this.drift = error * 1000;
    if (Math.abs(error) > 0.025) return this.start(this.buffer, this.startAt);   // too far off: jump
    // Otherwise change speed by at most 0.5%, which is very hard to hear.
    const rate = Math.abs(error) < 0.002 ? 1 : 1 - clamp(error / 2, -0.005, 0.005);
    if (rate !== this.rate) {
      this.anchorPosition = position;
      this.anchorTime = t;
      this.rate = rate;
      this.source.playbackRate.setValueAtTime(rate, t);
    }
  }

  /** Auto-sync chirp. Ignores the speaker lag setting, because that is what's being measured. */
  chirp(at) {
    if (!this.usable) return;
    const samples = chirpSamples(this.ctx.sampleRate), buffer = this.ctx.createBuffer(1, samples.length, this.ctx.sampleRate);
    buffer.copyToChannel(samples, 0);
    const source = this.ctx.createBufferSource();
    source.buffer = buffer;
    source.connect(this.ctx.destination);
    source.start(Math.max(this.ctx.currentTime, this.timeFor(at, 0)));
  }

  /** A moment of hiss too quiet to hear. EchoSync only starts listening to a Mac once something plays on it. */
  wakeEchoSync() {
    const n = this.ctx.sampleRate, buffer = this.ctx.createBuffer(1, n, n), data = buffer.getChannelData(0);
    for (let i = 0; i < n; i++) data[i] = (Math.random() - 0.5) / 1500;
    const source = this.ctx.createBufferSource();
    source.buffer = buffer;
    source.connect(this.ctx.destination);
    source.start();
  }

  ticks({ at, count, every }) {
    if (!this.usable) return;
    for (let i = 0; i < count; i++) {
      const t = this.timeFor(at + i * every);
      if (t < this.ctx.currentTime + 0.01) continue;
      const osc = this.ctx.createOscillator(), env = this.ctx.createGain();
      osc.frequency.value = i % 4 ? 1100 : 1700;
      env.gain.setValueAtTime(0, t);
      env.gain.linearRampToValueAtTime(0.6, t + 0.001);
      env.gain.exponentialRampToValueAtTime(0.001, t + 0.05);
      osc.connect(env).connect(this.gain);
      osc.start(t);
      osc.stop(t + 0.06);
    }
  }
}

// ───────────── connection

const player = new Player(), live = new Live(player, clock);
let nameEdited = false;
let ws = null, myId = null, joined = false, state = null, applied = "", retry = 500;

const send = message => { if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(message)); };
const ping = () => send({ t: "ping", c: performance.now() });
const me = () => state?.devices.find(d => d.id === myId);

/** Marks this browser. The server recognises the device behind it, even when the browser is new. */
function browserKey() {
  let key = saved.get("key", null);
  if (!key) saved.set("key", key = [...crypto.getRandomValues(new Uint8Array(16))].map(b => b.toString(16).padStart(2, "0")).join(""));
  return key;
}
const key = browserKey();

function hello() {
  // The settings only matter if the server has never seen this device.
  send({ t: "hello", key, kind: guessName(), name: saved.get("name", guessName()),
    volume: saved.get("volume", 1), lag: saved.get("lag", 0), joined });
}

/** Another browser or tab on this device joined, so this one goes quiet. */
function stepAside() {
  joined = false;
  applied = "";
  player.halt();
  live.end();
  setText($("join-hint"), "Now playing in another browser or tab on this device.");
  setText($("join-button"), "Play here instead");
  $("join").hidden = false;
}

function connect() {
  ws = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws`);
  ws.binaryType = "arraybuffer";
  ws.onopen = async () => {
    retry = 500;
    clock.reset();
    applied = "";
    hello();
    for (let i = 0; i < 16; i++) { ping(); await wait(60); }
  };
  ws.onmessage = event => {
    if (typeof event.data !== "string") return live.push(event.data);
    const received = performance.now(), m = JSON.parse(event.data);
    if (m.t === "pong") {
      clock.add(m.c, m.s, received);
      if (clock.samples.length === 8) apply();
    } else if (m.t === "welcome") {
      myId = m.id;
      if (!nameEdited && m.name) $("join-name").value = m.name;
    } else if (m.t === "replaced") {
      stepAside();
    } else if (m.t === "state") {
      state = m;
      render();
      apply();
    } else if (m.t === "sync") {
      const d = state?.devices.find(x => x.id === m.id);
      if (d) { Object.assign(d, { drift: m.drift, rtt: m.rtt }); renderDevices(); }
    } else if (m.t === "tick") {
      player.ticks(m);
    } else if (m.t === "chirp") {
      if (m.id === myId) player.chirp(m.at);
      autoSync.chirped?.(m);
    }
  };
  ws.onclose = () => {
    renderPill();
    setTimeout(connect, retry);
    retry = Math.min(5000, retry * 1.6);
  };
}

/** Make this device's audio match the room. */
function apply() {
  if (!state) return;
  const mine = me();
  if (mine) {
    if (mine.lag !== player.lag) { player.lag = mine.lag; applied = ""; }
    player.setVolume(mine.volume * state.master);
    for (const key of ["name", "volume", "lag"]) saved.set(key, mine[key]);
  }
  if (!joined) return;
  if (state.live && !mine?.muted) {
    if (player.source) player.halt();
    const key = [state.live.id, state.live.epoch, state.live.delay, player.lag].join();
    if (key !== applied) { applied = key; live.begin(state.live); }
    return;
  }
  live.end();
  preload();
  const buffer = player.buffers.get(state.current);
  const wanted = state.status === "playing" && buffer ? `${state.current}@${state.startAt}` : "";
  if (wanted && (!player.usable || !clock.ready)) return;   // tried again by the timer below
  if (wanted === applied && (wanted || !player.source)) return;
  applied = wanted;
  if (wanted) player.start(buffer, state.startAt); else player.halt();
}

/** Keep the current and next songs decoded, and drop the rest to save memory. */
async function preload() {
  const wanted = [state.current, state.next].filter(Boolean);
  for (const id of player.buffers.keys()) {
    if (!wanted.includes(id)) { player.buffers.delete(id); send({ t: "dropped", id }); }
  }
  for (const id of wanted) {
    if (player.buffers.has(id) || player.loading.has(id) || player.loading.size) continue;   // one at a time
    player.loading.add(id);
    try {
      const response = await fetch(`/audio/${id}.wav`);
      if (!response.ok) throw new Error(response.status);
      player.buffers.set(id, await player.ctx.decodeAudioData(await response.arrayBuffer()));
      send({ t: "ready", id });
    } catch (error) {
      console.warn("Couldn't load", id, error);
      if (state.queue.some(t => t.id === id)) { send({ t: "failed", id }); await wait(3000); }
    }
    player.loading.delete(id);
    return apply();
  }
}

// ───────────── adding songs

/** 16-bit WAV. Every device then plays the same samples; browsers trim MP3 and AAC differently. */
function toWav(audio) {
  const channels = Math.min(2, audio.numberOfChannels), n = audio.length;
  const out = new DataView(new ArrayBuffer(44 + n * channels * 2));
  const ascii = (at, s) => { for (let i = 0; i < s.length; i++) out.setUint8(at + i, s.charCodeAt(i)); };
  ascii(0, "RIFF"); out.setUint32(4, 36 + n * channels * 2, true); ascii(8, "WAVEfmt ");
  out.setUint32(16, 16, true); out.setUint16(20, 1, true); out.setUint16(22, channels, true);
  out.setUint32(24, audio.sampleRate, true); out.setUint32(28, audio.sampleRate * channels * 2, true);
  out.setUint16(32, channels * 2, true); out.setUint16(34, 16, true);
  ascii(36, "data"); out.setUint32(40, n * channels * 2, true);
  const pcm = new Int16Array(out.buffer, 44);   // every browser platform is little-endian
  for (let c = 0; c < channels; c++) {
    const data = audio.getChannelData(c);
    for (let i = 0, j = c; i < n; i++, j += channels) pcm[j] = clamp(data[i], -1, 1) * 32767;
  }
  return new Blob([out.buffer], { type: "audio/wav" });
}

/** Length from the file header, so an hour-long mix is refused before it fills the memory. */
function probe(file) {
  return new Promise(resolve => {
    const a = new Audio(), url = URL.createObjectURL(file);
    const done = value => { clearTimeout(timer); URL.revokeObjectURL(url); resolve(value); };
    const timer = setTimeout(done, 4000, null);
    a.preload = "metadata";
    a.onloadedmetadata = () => done(Number.isFinite(a.duration) ? a.duration : null);
    a.onerror = () => done(null);
    a.src = url;
  });
}

function post(blob, title, duration, progress) {
  return new Promise((resolve, reject) => {
    const request = new XMLHttpRequest();
    request.open("POST", `/upload?${new URLSearchParams({ title, duration })}`);
    request.upload.onprogress = e => progress(e.loaded / e.total);
    request.onload = () => request.status === 200 ? resolve() : reject(new Error(request.responseText || "Upload failed"));
    request.onerror = () => reject(new Error("Connection lost"));
    request.send(blob);
  });
}

async function addFile(file) {
  const row = document.createElement("li"), name = document.createElement("span"), status = document.createElement("span");
  const title = file.name.replace(/\.[^.]+$/, "");
  row.className = "upload";
  name.textContent = title;
  row.append(name, status);
  $("uploads").append(row);
  try {
    status.textContent = "Reading…";
    if ((await probe(file) ?? 0) > MAX_SECONDS) throw new Error("Longer than 15 minutes");
    const bytes = await file.arrayBuffer();
    let audio;
    try { audio = await new OfflineAudioContext(2, 1, 48000).decodeAudioData(bytes); }
    catch { throw new Error("This browser can't play that file"); }
    if (audio.duration > MAX_SECONDS) throw new Error("Longer than 15 minutes");
    await post(toWav(audio), title, audio.duration, f => { status.textContent = `${Math.round(f * 100)}%`; });
    row.remove();
  } catch (error) {
    row.classList.add("error");
    status.textContent = error.message;
    setTimeout(() => row.remove(), 8000);
  }
}

let adding = Promise.resolve();
const addFiles = files => { for (const file of files) adding = adding.then(() => addFile(file)); };

// ───────────── Auto-sync: chirp one device at a time and listen with this computer's microphone

/** 1→8 kHz sweep: a sharp, unmistakable peak when matched. */
function chirpSamples(rate) {
  const n = Math.round(rate * 0.05), out = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    const t = i / rate;
    out[i] = 0.8 * Math.sin(2 * Math.PI * (1000 * t + 70000 * t * t)) * (0.5 - 0.5 * Math.cos(2 * Math.PI * i / (n - 1)));
  }
  return out;
}

/** Index where the chirp starts in a recording, or null if it wasn't clearly heard. */
function findChirp(recording, rate) {
  const chirp = chirpSamples(rate), n = recording.length - chirp.length, width = Math.round(rate / 1000);
  if (n < rate / 4) return null;
  const strength = new Float32Array(n);
  let sum = 0, running = 0, total = 0, peak = 0;
  const raw = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    sum = 0;
    for (let k = 0; k < chirp.length; k++) sum += recording[i + k] * chirp[k];
    raw[i] = Math.abs(sum);
    running += raw[i] - (i >= width ? raw[i - width] : 0);
    strength[i] = running / width;
    total += strength[i];
    if (strength[i] > strength[peak]) peak = i;
  }
  if (!(strength[peak] > total / n * 10)) return null;
  // If a strong arrival came shortly before the loudest, that one is the direct sound and the loudest an echo.
  let first = Math.max(0, peak - Math.round(rate * 0.03));
  while (strength[first] < strength[peak] * 0.6) first++;
  for (let i = first; i < Math.min(n, first + 2 * width); i++) if (strength[i] > strength[first]) first = i;
  return first - width / 2;
}

function microphoneProblem(error) {
  switch (error.name) {
    case "NotAllowedError": return "The microphone isn't allowed. " + (/Chrome|Firefox/.test(navigator.userAgent)
      ? "Click the icon next to the address, allow the microphone and try again."
      : "In Safari's Settings, under Websites > Microphone, choose Ask or Allow for localhost, then reload this page.");
    case "NotFoundError": return "No microphone found on this computer.";
    case "NotReadableError": return "The microphone couldn't be started. Close other apps using it and try again.";
    default: return `The microphone couldn't be used: ${error.message}`;
  }
}

const autoSync = {
  running: false,
  chirped: null,

  async run() {
    if (this.running) return;
    const note = text => setText($("auto-status"), text);
    if (!navigator.mediaDevices?.getUserMedia) {
      return note("Auto-sync needs a microphone, and browsers only allow that on the computer running the room. " +
        "Open http://localhost:" + location.port + " there and press Auto-sync.");
    }
    if (!joined) return;
    this.running = true;
    $("auto").disabled = true;
    let stream, node, source;
    try {
      note("Allow the microphone to continue.");
      const plain = { echoCancellation: false, noiseSuppression: false, autoGainControl: false };
      audioSession(true);
      try { stream = await navigator.mediaDevices.getUserMedia({ audio: plain }); }
      catch (error) { throw new Error(microphoneProblem(error)); }
      send({ t: "pause" });
      if (state.live) player.wakeEchoSync();
      const ctx = player.ctx, kept = [];
      await ctx.audioWorklet.addModule("/static/recorder.js");
      source = ctx.createMediaStreamSource(stream);
      node = new AudioWorkletNode(ctx, "recorder", { numberOfOutputs: 0 });
      node.port.onmessage = ({ data }) => { kept.push(data); if (kept.length > 1500) kept.shift(); };
      source.connect(node);
      await wait(600);

      // A page on the computer that is sharing stays quiet; EchoSync speaks for that computer.
      const targets = state.devices.filter(d => d.joined && !d.muted), heard = new Map(), missed = [];
      if (targets.length < 2) throw new Error("Join with at least two devices first.");
      for (const device of targets) {
        const trials = [];
        for (let i = 1; i <= 3; i++) {
          note(`Listening to ${device.name}, ${i} of 3. ${state.live ? "Keep the music paused" : "Keep the room quiet"}.`);
          const at = await new Promise((resolve, reject) => {
            this.chirped = m => { if (m.id === device.id) resolve(m.at); };
            send({ t: "chirp", id: device.id });
            setTimeout(reject, 3000, new Error("Lost the connection. Try again."));
          });
          await wait(at - clock.now() + 1350);
          // Microphone delay is the same for every device, so it cancels out when they are compared.
          const rate = ctx.sampleRate, start = Math.round(((at - 100 - clock.offset) / 1000 + player.audioMinusPerf) * rate);
          const recording = new Float32Array(Math.round(rate * 1.3));
          for (const { frame, data } of kept) {
            const offset = frame - start;
            if (offset >= 0 && offset + data.length <= recording.length) recording.set(data, offset);
          }
          const found = findChirp(recording, rate);
          if (found !== null) trials.push(found / rate * 1000 - 100);
        }
        const middle = median(trials), agree = trials.filter(x => Math.abs(x - middle) < 12);
        if (agree.length >= 2) heard.set(device, agree.reduce((a, b) => a + b) / agree.length); else missed.push(device.name);
      }
      if (heard.size < 2) throw new Error(`Couldn't clearly hear ${missed.join(", ")}. Turn it up, bring it closer and try again.`);
      const fastest = Math.min(...heard.values());
      for (const [device, ms] of heard) send({ t: "device", id: device.id, lag: Math.round(ms - fastest) });
      note(`Synced ${heard.size} devices.` + (missed.length ? ` Couldn't hear ${missed.join(", ")}, so its lag is unchanged.` : ""));
    } catch (error) {
      note(error.message);
    }
    this.chirped = null;
    source?.disconnect();
    node?.port.close();
    stream?.getTracks().forEach(t => t.stop());
    audioSession(false);
    this.running = false;
    $("auto").disabled = false;
  },
};

// ───────────── sharing the Mac's sound

let shareTimer = null;

/** Web pages can't capture other apps, so this asks EchoSync to do it. */
function toggleSharing() {
  const note = text => setText($("share-status"), text);
  clearTimeout(shareTimer);
  if (state?.live) return send({ t: "unshare" });
  const onThisMac = ["localhost", "127.0.0.1"].includes(location.hostname) && /Macintosh/.test(navigator.userAgent) && !TOUCH_APPLE;
  if (!onThisMac) return note("On the Mac running this room, turn on Share Mac audio in EchoSync, or press this button there at http://localhost:" + location.port + ".");
  note("Opening EchoSync. Allow it if your browser asks.");
  shareTimer = setTimeout(() => note("Nothing yet. Click the EchoSync icon in the menu bar and turn on Share Mac audio."), 8000);
  location.href = "echosync://share";
}

// ───────────── page

const mmss = s => `${Math.floor(s / 60)}:${String(Math.floor(s % 60)).padStart(2, "0")}`;
const ICONS = { up: "M12 19V5M5 12l7-7 7 7", down: "M12 5v14M5 12l7 7 7-7", remove: "M6 6l12 12M18 6L6 18" };
const PLAY = "M8 5l12 7-12 7z", PAUSE = "M7 5h3v14H7zM14 5h3v14h-3z";
let seeking = false;

function guessName() {
  const ua = navigator.userAgent;
  if (/iPhone/.test(ua)) return "iPhone";
  if (TOUCH_APPLE) return "iPad";
  if (/Android/.test(ua)) return /Mobile/.test(ua) ? "Android phone" : "Android tablet";
  return /Windows/.test(ua) ? "Windows PC" : /Macintosh/.test(ua) ? "Mac" : /CrOS/.test(ua) ? "Chromebook" : "Linux PC";
}

function setText(element, value) { if (element.textContent !== value) element.textContent = value; }

function iconButton(icon, label, action) {
  const b = document.createElement("button");
  b.className = "icon";
  b.title = label;
  b.setAttribute("aria-label", label);
  b.innerHTML = `<svg viewBox="0 0 24 24"><path d="${ICONS[icon]}"/></svg>`;   // constant markup only
  b.onclick = action;
  return b;
}

function renderPill() {
  const open = ws?.readyState === WebSocket.OPEN, playing = state?.status === "playing";
  const [label, look] = !open ? ["Reconnecting", "warn"] : state?.status === "loading" ? ["Loading", "warn"]
    : state?.live ? ["Live", "ok"] : playing ? ["Playing", "ok"] : ["Connected", "ok"];
  setText($("pill"), label);
  $("pill").className = `pill ${look}`;
  document.body.dataset.playing = open && (!!state?.live || playing);
}

function render() {
  renderPill();
  const sharing = state.live, track = sharing ? null : state.queue.find(t => t.id === state.current);
  const active = !!sharing || ["playing", "loading"].includes(state.status);
  setText($("title"), sharing ? `Live from ${sharing.name}` : track ? track.title : "Nothing yet");
  setText($("total"), sharing ? "" : mmss(track?.duration ?? 0));
  $("seek").max = track?.duration ?? 1;
  for (const id of ["seek", "prev", "next"]) $(id).disabled = !track;
  $("play").disabled = !track && !sharing;
  $("play").setAttribute("aria-label", sharing ? "Stop live sound" : active ? "Pause" : "Play");
  $("play-shape").setAttribute("d", active ? PAUSE : PLAY);
  $("repeat").setAttribute("aria-pressed", state.repeat);
  if (dragging !== $("master")) $("master").value = state.master;

  const joinedDevices = state.devices.filter(d => d.joined);
  setText($("message"), sharing ? `About ${(sharing.delay / 1000).toFixed(1)} s behind` : state.status === "loading"
    ? `Loading on devices: ${joinedDevices.filter(d => d.ready || d.failed).length} of ${joinedDevices.length}` : "");

  setText($("share"), sharing ? "Stop sharing" : "Share Mac audio");
  if (sharing) { clearTimeout(shareTimer); setText($("share-status"), ""); }
  $("empty").hidden = state.queue.length > 0;
  $("queue").replaceChildren(...state.queue.map((t, i) => {
    const row = document.createElement("li"), name = document.createElement("button"), time = document.createElement("span");
    row.className = "track" + (t.id === track?.id ? " current" : "");
    name.className = "name";
    name.textContent = t.title;
    name.onclick = () => send({ t: "play", id: t.id, position: 0 });
    time.className = "time";
    time.textContent = mmss(t.duration);
    const up = iconButton("up", `Move ${t.title} up`, () => send({ t: "move", id: t.id, step: -1 }));
    const down = iconButton("down", `Move ${t.title} down`, () => send({ t: "move", id: t.id, step: 1 }));
    up.disabled = i === 0;
    down.disabled = i === state.queue.length - 1;
    row.append(name, time, up, down, iconButton("remove", `Remove ${t.title}`, () => send({ t: "remove", id: t.id })));
    return row;
  }));
  renderDevices();
}

// Device rows are updated in place so a slider isn't replaced while someone drags it.
const rows = new Map();
let dragging = null;
addEventListener("pointerdown", e => { dragging = e.target; });
addEventListener("pointerup", () => { dragging = null; });
addEventListener("pointercancel", () => { dragging = null; });

function deviceRow(id) {
  const li = document.createElement("li");
  li.className = "device";
  li.innerHTML = `<div class="top"><span class="who"><button class="rename" title="Rename"></button><small hidden>this one</small></span><span class="sync"></span></div>
    <label class="row"><span>Volume</span><input type="range" min="0" max="1" step="0.01"></label>
    <div class="row"><span>Speaker lag</span><div class="lag">
      <button class="icon" aria-label="Less lag">−</button>
      <input type="range" min="0" max="800" step="1" aria-label="Speaker lag">
      <button class="icon" aria-label="More lag">+</button><output></output></div></div>`;
  const [volume, lag] = li.querySelectorAll("input"), [less, more] = li.querySelectorAll(".lag button");
  const row = { li, volume, lag, name: li.querySelector(".rename"), mine: li.querySelector("small"),
    sync: li.querySelector(".sync"), output: li.querySelector("output") };
  const setLag = v => {
    row.lag.value = v;
    setText(row.output, `${row.lag.value} ms`);
    send({ t: "device", id, lag: Number(row.lag.value) });
  };
  row.name.onclick = () => {
    const name = prompt("Name this device", row.name.textContent);
    if (name?.trim()) send({ t: "device", id, name });
  };
  volume.oninput = () => send({ t: "device", id, volume: Number(volume.value) });
  lag.oninput = () => setText(row.output, `${lag.value} ms`);
  lag.onchange = () => setLag(lag.value);
  less.onclick = () => setLag(Number(lag.value) - 5);
  more.onclick = () => setLag(Number(lag.value) + 5);
  return row;
}

function syncLabel(d) {
  if (d.sharing) return ["Sharing its sound", "ok"];
  if (!d.joined) return ["Hasn't tapped Join", ""];
  if (d.muted) return ["Plays through EchoSync", ""];
  if (state.live) return d.drift === null ? ["Syncing", "warn"] : driftLabel(d);
  if (d.failed) return ["Couldn't load the song", "warn"];
  if (state.current && !d.ready) return ["Loading song", "warn"];
  if (state.status !== "playing") return ["Ready", ""];
  return d.drift === null ? ["Syncing", "warn"] : driftLabel(d);
}

function driftLabel(d) {
  return Math.abs(d.drift) < 10 ? [`In sync, ±${Math.max(1, Math.ceil(Math.abs(d.drift)))} ms`, "ok"]
    : [`${Math.round(Math.abs(d.drift))} ms off, adjusting`, "warn"];
}

function renderDevices() {
  const present = new Set(state.devices.map(d => d.id));
  for (const [id, row] of rows) if (!present.has(id)) { row.li.remove(); rows.delete(id); }
  for (const d of state.devices) {
    if (!rows.has(d.id)) { rows.set(d.id, deviceRow(d.id)); $("devices").append(rows.get(d.id).li); }
    const row = rows.get(d.id), [label, look] = syncLabel(d);
    setText(row.name, d.name);
    row.mine.hidden = d.id !== myId;
    row.li.classList.toggle("quiet", d.muted);
    setText(row.sync, label);
    row.sync.className = `sync ${look}`;
    if (dragging !== row.volume) row.volume.value = d.volume;
    if (dragging !== row.lag) { row.lag.value = d.lag; setText(row.output, `${Math.round(d.lag)} ms`); }
  }
}

/** Fill the part of a slider left of its knob. */
function paint(input) {
  const share = (input.value - input.min) / (input.max - input.min || 1);
  input.style.setProperty("--fill", `${share * 100}%`);
}
addEventListener("input", e => { if (e.target.type === "range") paint(e.target); });

function frame() {
  if (state && !seeking) {
    const track = state.queue.find(t => t.id === state.current);
    const s = state.live ? 0 : state.status === "playing" ? (clock.now() - state.startAt) / 1000 : state.position;
    const position = clamp(s, 0, track?.duration ?? 0);
    $("seek").value = position;
    setText($("elapsed"), state.live ? "" : mmss(position));
  }
  document.querySelectorAll("input[type=range]").forEach(paint);
}

// ───────────── wiring

$("join-name").value = saved.get("name", guessName());
$("join-name").oninput = () => { nameEdited = true; };
if (TOUCH_APPLE) $("join-hint").textContent = "Keep this page open and the screen on. Music stops if the screen locks.";

$("join-form").onsubmit = async event => {
  event.preventDefault();
  try { await player.unlock(); }
  catch (error) { $("join-hint").textContent = `Couldn't start audio: ${error.message}`; return; }
  joined = true;
  $("join").hidden = true;
  hello();
  if (nameEdited) send({ t: "device", id: myId, name: $("join-name").value });
  apply();
  keepAwake();
};

async function keepAwake() {
  // Browsers only offer this on secure pages, so it works on the server's own computer but not over the LAN.
  try { await navigator.wakeLock?.request("screen"); } catch { /* not available */ }
}

$("play").onclick = () => send({ t: state.live ? "unshare" : ["playing", "loading"].includes(state.status) ? "pause" : "play" });
$("next").onclick = () => send({ t: "next" });
$("prev").onclick = () => send({ t: "prev" });
$("repeat").onclick = () => send({ t: "room", repeat: !state.repeat });
$("master").oninput = () => send({ t: "room", master: Number($("master").value) });
$("share").onclick = toggleSharing;
$("auto").onclick = () => autoSync.run();
$("tick").onclick = () => send({ t: "tick" });
$("seek").oninput = () => { seeking = true; setText($("elapsed"), mmss(Number($("seek").value))); };
$("seek").onchange = () => { seeking = false; send({ t: "seek", position: Number($("seek").value) }); };
$("add").onclick = () => $("files").click();
$("files").onchange = () => { addFiles([...$("files").files]); $("files").value = ""; };
addEventListener("dragover", e => { e.preventDefault(); $("drop").classList.add("dragging"); });
addEventListener("dragleave", e => { if (!e.relatedTarget) $("drop").classList.remove("dragging"); });
addEventListener("drop", e => { e.preventDefault(); $("drop").classList.remove("dragging"); addFiles([...e.dataTransfer.files]); });

// Coming back from the background: the audio clock stopped, so line everything up again.
document.addEventListener("visibilitychange", async () => {
  if (document.hidden || !joined) return;
  keepAwake();
  await player.ctx.resume().catch(() => {});
});

setInterval(ping, 1000);
setInterval(() => {
  if (!joined) return;
  if (player.ctx.state !== "running") {
    player.ctx.resume().catch(() => {});
    if (player.source || live.info) { player.halt(); live.end(); applied = ""; }
    return;
  }
  apply();
  player.correct();
}, 400);
setInterval(() => { if (joined) send({ t: "report", drift: live.info ? live.drift : player.source ? player.drift : null, rtt: clock.rtt ?? 0,
  late: live.info ? live.takeLate() : 0 }); }, 2000);
setInterval(frame, 200);

fetch("/api/info").then(r => r.json()).then(({ urls }) => {
  $("urls").replaceChildren(...(urls.length ? urls : [location.origin]).map(u => {
    const li = document.createElement("li");
    li.textContent = u.replace("http://", "");
    return li;
  }));
});
connect();
