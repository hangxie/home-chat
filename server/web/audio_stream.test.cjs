const test = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const vm = require('node:vm');

function load(api = {}) {
  const context = vm.createContext(api);
  vm.runInContext(fs.readFileSync(__dirname + '/audio_stream.js', 'utf8'), context);
  return context;
}

test('Opus TOC counts frames and durations in microseconds', () => {
  const { opusDuration } = load();
  const durations = [10, 20, 40, 60, 10, 20, 40, 60, 10, 20, 40, 60, 10, 20, 10, 20,
    2.5, 5, 10, 20, 2.5, 5, 10, 20, 2.5, 5, 10, 20, 2.5, 5, 10, 20];
  durations.forEach((ms, config) => {
    assert.equal(opusDuration([config << 3]), ms * 1000);
  });
  for (const [code, count] of [1, 2, 2, 3].entries()) {
    assert.equal(opusDuration([0x80 | code, 0xc3]), count * 2500);
  }
});

test('Ogg lacing joins continued packets and rejects truncated pages', () => {
  const { oggPackets } = load();
  const page = (sizes, data) => Buffer.concat([
    Buffer.from('OggS'), Buffer.alloc(22), Buffer.from([sizes.length, ...sizes]), data,
  ]);
  const carry = [];
  const first = page([255], Buffer.alloc(255, 1));
  const second = page([1, 2], Buffer.from([2, 3, 4]));
  assert.equal(oggPackets(first, carry).length, 0);
  const packets = oggPackets(second, carry);
  assert.equal(carry.length, 0);
  assert.equal(packets.length, 2);
  assert.equal(packets[0].length, 256);
  assert.equal(packets[0][255], 2);
  assert.deepEqual([...packets[1]], [3, 4]);
  for (const size of [4, 27, second.length - 1]) {
    assert.throws(() => oggPackets(second.subarray(0, size), []), /Ogg/);
  }
});

test('FFmpeg Ogg stream configures WebCodecs, schedules audio and flushes', async t => {
  const { error, status, stdout, stderr } = spawnSync('ffmpeg', [
    '-loglevel', 'error', '-f', 's16le', '-ar', '24000', '-ac', '1', '-i', 'pipe:0',
    '-c:a', 'libopus', '-frame_duration', '20', '-page_duration', '50000', '-f', 'ogg', 'pipe:1',
  ], { input: Buffer.alloc(24000) });
  if (error?.code === 'ENOENT') return t.skip('FFmpeg unavailable');
  assert.equal(status, 0, stderr?.toString());
  let frames = 0, released = 0, scheduled = 0, flushed = false, closed = false;
  const { createOpusPlayer } = load({
    EncodedAudioChunk: class { constructor(init) { Object.assign(this, init); } },
    AudioDecoder: class {
      constructor({ output }) { this.output = output; }
      configure(config) {
        assert.equal(Buffer.from(config.description).toString('ascii', 0, 8), 'OpusHead');
        assert.equal(config.codec, 'opus');
        assert.equal(config.sampleRate, 48000);
        this.state = 'configured';
      }
      decode(chunk) {
        assert.equal(this.state, 'configured');
        assert.equal(chunk.duration, 20000);
        assert.equal(chunk.timestamp, frames++ * 20000);
        this.output({
          numberOfFrames: 960, sampleRate: 48000,
          copyTo(dest) { dest[0] = 1; },
          close() { released++; },
        });
      }
      async flush() { flushed = true; }
      close() { assert.ok(flushed); closed = true; }
    },
  });
  const player = createOpusPlayer({
    createBuffer(channels, length, rate) {
      assert.deepEqual([channels, length, rate], [1, 960, 48000]);
      const samples = new Float32Array(length);
      return { getChannelData: () => samples };
    },
  }, audio => {
    assert.equal(audio.getChannelData(0)[0], 1);
    scheduled++;
  }, () => false);
  player.feed(stdout);
  await player.finish();
  assert.ok(frames >= 25);
  assert.equal(scheduled, frames);
  assert.equal(released, frames);
  assert.ok(closed);
});
