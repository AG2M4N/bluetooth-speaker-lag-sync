"use strict";
/* Live sound: plays numbered chunks of someone else's audio at "captured time + delay". */

class Live {
  constructor(player, clock) {
    this.player = player;
    this.clock = clock;
    this.info = null;
    this.drift = null;
    this.gaps = 0;                                  // times the sound ran out
    this.late = 0;                                  // longest time sound took to get here since last asked, ms
  }

  begin(info) {
    const same = this.info && this.info.id === info.id && this.info.epoch === info.epoch;
    this.end();
    this.info = info;
    this.out = this.player.ctx.createGain();
    this.out.connect(this.player.gain);
    this.restart();
    if (same) {                                     // only the timing changed: keep the sound we already have
      if (this.stamp) this.schedule();
      return;
    }
    this.size = info.rate * 8;                      // keep 8 seconds
    this.left = new Float32Array(this.size);
    this.right = new Float32Array(this.size);
    this.last = null;                               // one past the newest sample number
    this.first = 0;
    this.stamp = null;                              // sample n was captured at server time t
  }

  restart() {
    this.frame = null;                              // next output frame on the audio clock
    this.errors = [];
    this.blocks = [];
    this.drift = null;
  }

  end() {
    if (!this.info) return;
    const t = this.player.ctx.currentTime;
    this.out.gain.setTargetAtTime(0, t, 0.01);
    for (const b of this.blocks) { try { b.source.stop(t + 0.06); } catch { /* finished */ } }
    this.info = null;
    this.drift = null;
  }

  push(bytes) {
    if (!this.info) return;
    const head = new DataView(bytes), n = head.getFloat64(0, true), t = head.getFloat64(8, true);
    const pcm = new Int16Array(bytes, 16), count = pcm.length >> 1;
    if (this.last === null || n < this.last || n > this.last + this.size / 2) {
      this.first = this.last = n;
      this.restart();
    }
    while (this.last < n) {                         // a dropped chunk becomes silence
      const i = this.last++ % this.size;
      this.left[i] = this.right[i] = 0;
    }
    for (let k = 0; k < count; k++) {
      const i = this.last++ % this.size;
      this.left[i] = pcm[2 * k] / 32768;
      this.right[i] = pcm[2 * k + 1] / 32768;
    }
    this.stamp = { n, t };
    // The room keeps enough sound in reserve for the slowest arrival. A page that was frozen isn't slow Wi-Fi.
    if (this.clock.ready && this.player.usable && performance.now() - this.player.lastTick < 1500) {
      this.late = Math.max(this.late, this.clock.now() - t + this.player.output * 1000);
    }
    this.schedule();
  }

  /** Which (fractional) sample should be heard when the audio clock shows this frame. */
  wanted(frame) {
    const serverMs = this.player.serverAt(frame / this.player.ctx.sampleRate);
    return this.stamp.n + (serverMs - this.info.delay - this.stamp.t) * this.info.rate / 1000;
  }

  /* Runs whenever sound arrives rather than on a timer, because browsers slow timers down in background tabs. */
  schedule() {
    const { ctx, usable } = this.player;
    if (!usable || !this.clock.ready) return;
    const block = Math.round(ctx.sampleRate / 20);
    if (this.frame === null || this.frame / ctx.sampleRate < ctx.currentTime + 0.02) {
      if (this.blocks.length) this.gaps++;
      this.restart();
      this.frame = Math.ceil((ctx.currentTime + 0.08) * ctx.sampleRate);
    }
    for (let guard = 0; guard < 100; guard++) {
      const target = this.wanted(this.frame);
      let fadeIn = false;
      if (!this.blocks.length) { this.position = Math.round(target); fadeIn = true; }
      this.errors.push((this.position - target) / this.info.rate);
      if (this.errors.length > 12) this.errors.shift();
      const sorted = [...this.errors].sort((a, b) => a - b), error = sorted[sorted.length >> 1];
      if (Math.abs(error) > 0.025 && this.errors.length > 5) {
        this.position = Math.round(target);
        this.errors = [];
        fadeIn = true;
      }
      const nudge = Math.abs(error) < 0.002 ? 0 : Math.min(0.005, Math.max(-0.005, error / 2));
      const step = this.info.rate / ctx.sampleRate * (1 - nudge);
      if (this.position + step * block + 3 > this.last) return;     // wait for more sound
      if (this.errors.length > 5) this.drift = error * 1000;
      this.emit(block, step, fadeIn);
    }
  }

  emit(block, step, fadeIn) {
    const { ctx } = this.player, buffer = ctx.createBuffer(2, block, ctx.sampleRate), oldest = Math.max(this.first, this.last - this.size);
    [this.left, this.right].forEach((ring, c) => {
      const out = buffer.getChannelData(c);
      const at = i => i < oldest ? 0 : ring[i % this.size];
      for (let k = 0; k < block; k++) {
        const p = this.position + k * step, i = Math.floor(p), f = p - i;
        if (f === 0) out[k] = at(i);
        else {                                       // cubic, so small speed changes stay clean
          const a = at(i - 1), b = at(i), d = at(i + 1), e = at(i + 2);
          out[k] = b + f / 2 * (d - a + f * (2 * a - 5 * b + 4 * d - e + f * (3 * (b - d) + e - a)));
        }
        if (fadeIn && k < 480) out[k] *= k / 480;
      }
    });
    const source = ctx.createBufferSource();
    source.buffer = buffer;
    source.connect(this.out);
    source.start(this.frame / ctx.sampleRate);
    this.blocks.push({ source, frame: this.frame, position: this.position, step });
    if (this.blocks.length > 60) this.blocks.shift();
    this.frame += block;
    this.position += step * block;
  }

  takeLate() {
    const late = this.late;
    this.late = 0;
    return Math.min(late, 5000);
  }

  /** Capture time (server ms) of the sample playing at this audio-clock time. Used by tests. */
  heardAt(time) {
    const frame = time * this.player.ctx.sampleRate;
    const b = [...this.blocks].reverse().find(x => x.frame <= frame);
    return b && this.stamp.t + (b.position + (frame - b.frame) * b.step - this.stamp.n) * 1000 / this.info.rate;
  }
}
