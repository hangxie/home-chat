// Measure 10 ms of audio at a time, independent of the browser's render block size.
class MicLevels extends AudioWorkletProcessor {
  windowSize = Math.round(sampleRate / 100);
  energy = 0;
  count = 0;
  // Keep 40 ms at roughly 8 kHz for pitch detection, without allocating per frame.
  stride = Math.max(1, Math.round(sampleRate / 8000));
  history = new Float32Array(Math.ceil(4 * this.windowSize / this.stride));
  index = 0;
  partial = 0;
  samples = 0;

  // Voiced syllables repeat over short intervals, unlike broadband wind.
  // Compare the latest 20 ms with earlier samples at pitches of 75–400 Hz.
  periodic() {
    const rate = sampleRate / this.stride;
    const n = Math.round(rate / 50);
    const h = this.history;
    const start = this.index + h.length - n;
    for (let lag = Math.ceil(rate / 400); lag <= rate / 75; lag++) {
      let product = 0, power = 0;
      for (let i = start; i < start + n; i++) {
        const a = h[i % h.length], b = h[(i - lag) % h.length];
        product += a * b;
        power += a * a + b * b;
      }
      if (2 * product > 0.65 * power) return true;
    }
    return false;
  }

  process(inputs) {
    const frame = inputs[0][0];
    if (!frame) return true;
    for (const sample of frame) {
      this.energy += sample * sample;
      this.partial += sample;
      if (++this.samples === this.stride) {
        this.history[this.index] = this.partial / this.stride;
        this.index = (this.index + 1) % this.history.length;
        this.partial = this.samples = 0;
      }
      if (++this.count === this.windowSize) {
        const rms = Math.sqrt(this.energy / this.count);
        this.port.postMessage({
          rms, periodic: rms >= 0.006 && this.periodic(), dt: this.count / sampleRate,
        });
        this.energy = this.count = 0;
      }
    }
    return true;
  }
}

registerProcessor('mic-levels', MicLevels);
