const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const tick = () => new Promise(resolve => setImmediate(resolve));

// Run the shipped scripts against a fake browser and feed 10 ms microphone frames.
async function client(options = {}) {
  const elements = {};
  const element = () => ({
    value: '', style: {}, classList: { add() {}, remove() {}, toggle() {} },
    replaceChildren(...children) { this.children = children; },
    add(option) { if (option.selected) this.value = option.value; },
    addEventListener(name, fn) { this[name] = fn; }, appendChild(child) { (this.children ??= []).push(child); },
  });
  const sent = [], sources = [], recordings = [];
  let socket, processor, levels, delay, reconnect, redirect;
  const decoders = [];
  const delayed = {}, mic = { getTracks: () => [] };
  const context = vm.createContext({
    ArrayBuffer, Blob, navigator: { mediaDevices: { getUserMedia: async () => mic } },
    document: {
      getElementById: id => elements[id] ??= element(),
      createElement: element, querySelectorAll: () => [], addEventListener() {},
    },
    location: { replace(url) { redirect = url; } }, AbortSignal,
    setTimeout(fn) { reconnect = fn; return 1; },
    localStorage: { getItem(key) { return options.saved?.[key]; }, setItem() {} },
    FileReader: class {
      readAsDataURL(file) { this.result = file.uri; this.onload(); }
    },
    Option: class {
      constructor(_, value, __, selected) { this.value = value; this.selected = selected; }
    },
    fetch: async url => ({
      ok: (!options.status || options.status === 200) && (url === '/api/me' || !!options[url]),
      status: options.status, json: async () => options[url] || { sub: 'local' },
    }),
    WebSocket: class {
      static OPEN = 1;
      readyState = 1;
      constructor() { socket = this; }
      send(data) { sent.push(typeof data === 'string' ? JSON.parse(data) : data); }
    },
    window: { AudioContext: class {
      currentTime = 0;
      audioWorklet = { addModule: async () => {} };
      createBuffer(_, n, rate) { return { duration: n / rate, getChannelData: () => new Float32Array(n) }; }
      createBufferSource() {
        const source = { connect() {}, start() {}, stop() { this.stopped = true; } };
        sources.push(source);
        return source;
      }
      createMediaStreamSource() { return { connect() {} }; }
      createBiquadFilter() { return { frequency: {}, Q: {}, connect() {} }; }
      createDelay() { return delay = { delayTime: {}, connect() {} }; }
      createMediaStreamDestination() { return { stream: delayed }; }
      close() { return Promise.resolve(); }
    } },
    AudioWorkletProcessor: class {}, sampleRate: 48000,
    registerProcessor(_, ctor) { processor = new ctor(); },
    AudioWorkletNode: class {
      constructor(ctx) { levels = this; this.ctx = ctx; this.port = processor.port = {
        postMessage: data => this.port.onmessage({ data }), close() {},
      }; }
    },
    MediaRecorder: class {
      static isTypeSupported() { return true; }
      constructor(stream) { recordings.push(stream); }
      start() {}
      stop() { this.ondataavailable({ data: new Blob(['voice']) }); this.onstop(); }
    },
    createOpusPlayer(_, schedule, cancelled) {
      const id = decoders.length;
      const emit = () => { if (!cancelled()) schedule({ duration: 2, id }); };
      let finish;
      decoders.push(() => { emit(); finish(); });
      return { feed: emit, finish: () => new Promise(resolve => { finish = resolve; }), close() {} };
    },
  });
  for (const file of ['mic_levels.js', 'app.js']) {
    vm.runInContext(fs.readFileSync(__dirname + '/' + file, 'utf8'), context);
  }
  await tick();
  await elements.handsFreeBtn.onclick();
  context.document.getElementById('textInput').value = 'Hello';
  elements.textForm.onsubmit({ preventDefault() {} });
  await tick();
  assert.equal(sent[0].type, 'turn.start');
  return {
    sources, sent, recordings, delayed, elements, mic, delay,
    frame(frame) {
      levels.ctx.currentTime += frame.length / 48000;
      processor.process([[frame]]);
    },
    voice(amplitude, ms) {
      const frame = new Float32Array(480).fill(amplitude);
      for (let i = 0; i < ms; i += 10) this.frame(frame);
    },
    event(data) { socket.onmessage({ data: JSON.stringify({ turn_id: 1, ...data }) }); },
    disconnect() { socket.readyState = 3; return socket.onclose(); },
    async reconnect() { await reconnect(); if (socket.readyState === 1) socket.onopen(); },
    get redirect() { return redirect; },
    async send() {
      elements.textInput.value = 'Next';
      elements.textForm.onsubmit({ preventDefault() {} });
      await tick();
    },
    audio(opus = false, index = 0) {
      const data = new ArrayBuffer(96008);
      new DataView(data).setUint32(0, 1);
      new DataView(data).setUint16(4, index);
      if (opus) new Uint8Array(data).set([1, 1], 6);
      socket.onmessage({ data });
    },
    done() { socket.onmessage({ data: '{"type":"done","turn_id":1}' }); },
    flush(index = 0) { decoders[index](); },
  };
}

test('speech interrupts playback, cancels once and sends the delayed recording', async () => {
  const c = await client();
  c.audio();
  c.audio();
  c.voice(0.02, 400); // Below the playback threshold.
  c.voice(0.1, 300);  // Too brief while playing.
  assert.equal(c.recordings.length, 0);
  c.voice(0.1, 60);
  assert.deepEqual(c.sent[1], { type: 'turn.cancel', turn_id: 1 });
  assert.ok(c.sources.every(s => s.stopped));
  assert.equal(c.delay.delayTime.value, 0.48);
  assert.equal(c.recordings[0], c.delayed);
  c.audio(); // Late packet from the cancelled turn.
  assert.equal(c.sources.length, 2);
  c.voice(0, 850);
  await tick();
  assert.deepEqual(c.sent.map(m => m.type), ['turn.start', 'turn.cancel', 'turn.start', undefined, 'turn.audio_end']);
  assert.equal(c.sent[2].expect_audio, true);
  assert.equal(c.sent[2].turn_id, 2);
});

test('thinking uses the normal onset and manual presses cannot replace automatic capture', async () => {
  const c = await client();
  c.voice(0.02, 160);
  assert.equal(c.sent[1].type, 'turn.cancel');
  c.elements.talkBtn.pointerdown({ preventDefault() {} });
  c.elements.talkBtn.pointerup();
  await tick();
  assert.equal(c.recordings.length, 1);
});

test('queued playback remains interruptible after server completion', async () => {
  const c = await client();
  c.audio();
  c.done();
  await tick();
  c.voice(0.1, 360);
  assert.equal(c.sources[0].stopped, true);
  assert.equal(c.sent.length, 1);
});

test('an Opus flush cannot restart interrupted speech', async () => {
  const c = await client();
  c.audio(true);
  c.done();
  c.voice(0.1, 360);
  c.flush();
  await tick();
  assert.equal(c.sources.length, 1);
  assert.equal(c.sources[0].stopped, true);
});

test('hold-to-talk interrupts immediately and records the direct mic', async () => {
  const c = await client();
  c.audio();
  c.elements.talkBtn.pointerdown({ preventDefault() {} });
  await tick();
  assert.equal(c.sources[0].stopped, true);
  assert.equal(c.recordings[0], c.mic);
});

test('short pauses between syllables do not erase a spoken interruption', async () => {
  const c = await client();
  c.audio();
  for (let i = 0; i < 3; i++) {
    c.voice(0.05, 120);
    c.voice(0.002, 50);
  }
  assert.equal(c.sources[0].stopped, true);
  assert.equal(c.recordings.length, 1);
  c.voice(0, 850);
  await tick();
  assert.equal(c.sent.at(-1).type, 'turn.audio_end');
});

test('quiet consonants between vowels still trigger hands-free capture while idle', async () => {
  const c = await client();
  c.done();
  await tick();
  for (let i = 0; i < 5; i++) {
    c.voice(0.025, 80);
    c.voice(0.003, 30);
  }
  c.voice(0, 850);
  await tick();
  assert.equal(c.recordings.length, 1);
  assert.equal(c.sent.at(-1).type, 'turn.audio_end');
});

test('sparse bursts and isolated noises cannot build up into a false interruption', async () => {
  const c = await client();
  c.audio();
  for (let i = 0; i < 15; i++) {
    c.voice(0.07, 30);
    c.voice(0.002, 40);
  }
  c.voice(0, 150);
  c.voice(0.08, 210);
  c.voice(0, 100);
  c.voice(0.08, 200);
  assert.equal(c.recordings.length, 0);
  assert.equal(c.sources[0].stopped, undefined);
});

test('brief energy dips in 128-sample render blocks do not hide a quiet voice', async () => {
  const c = await client();
  c.audio();
  const loud = new Float32Array(128).fill(0.04);
  const quiet = new Float32Array(128);
  // One quiet render block every 16 ms. Each 10 ms window still contains speech.
  for (let i = 0; i < 150; i++) c.frame(i % 6 ? loud : quiet);
  assert.equal(c.sources[0].stopped, true);
  assert.equal(c.recordings.length, 1);
});

test('steady noise cannot open the mic or keep it recording after speech', async () => {
  const c = await client();
  c.audio();
  let seed = 21;
  // Simulate broadband noise remaining after the microphone high-pass filter.
  function feed(ms, amplitude) {
    for (let n = 0; n < ms; n += 10) {
      const frame = Float32Array.from({ length: 480 }, (_, i) => {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        const noise = (seed / 2 ** 32 - 0.5) * 0.08;
        return noise + amplitude * Math.sin(2 * Math.PI * i / 240);
      });
      c.frame(frame);
    }
  }
  feed(3000, 0);
  assert.equal(c.recordings.length, 0);
  feed(100, 0.22);
  feed(400, 0.1);
  assert.equal(c.sources[0].stopped, true);
  feed(1500, 0);
  await tick();
  assert.equal(c.sent.at(-1).type, 'turn.audio_end');
  assert.equal(c.recordings.length, 1);
});

test('later Opus chunks wait for the earlier decoder to flush', async () => {
  const c = await client();
  c.audio(true, 0);
  c.audio(true, 1);
  c.flush(1);
  await tick();
  assert.equal(c.sources.length, 1);
  c.flush(0);
  await tick();
  assert.deepEqual(c.sources.map(s => s.buffer.id), [0, 0, 1, 1]);
});

test('terminal errors discard partial history and ignore a late done', async () => {
  for (const stage of ['stt', 'protocol', 'llm']) {
    const c = await client();
    c.event({ type: 'text', delta: 'partial' });
    c.event({ type: 'error', stage, message: 'failed' });
    c.event({ type: 'done', compact: true });
    await tick();
    assert.doesNotMatch(c.elements.statusText.textContent, /Thinking/);
    await c.send();
    assert.deepEqual(c.sent.map(m => m.type), ['turn.start', 'turn.start']);
    assert.deepEqual(c.sent[1].history, []);
  }
});

test('a TTS failure allows the complete text reply into history', async () => {
  const c = await client();
  c.event({ type: 'error', stage: 'tts', message: 'failed' });
  c.event({ type: 'text', delta: 'answer' });
  c.done();
  await tick();
  await c.send();
  assert.deepEqual(c.sent[1].history.map(m => m.content), ['Hello', 'answer']);
});

test('disconnect releases compaction and the active turn', async () => {
  const c = await client();
  c.event({ type: 'done', compact: true });
  await tick();
  await c.send();
  await c.disconnect();
  await c.reconnect();
  await c.send();
  c.event({ type: 'done', turn_id: 3, compact: true });
  await tick();
  assert.deepEqual(c.sent.map(m => m.type), ['turn.start', 'compact', 'turn.start', 'turn.start', 'compact']);
});

test('expired sessions keep history in the tab and require the same account', async () => {
  const options = { '/api/me': { sub: 'alice' } };
  const c = await client(options);
  c.event({ type: 'text', delta: 'partial' });
  options.status = 401;
  await c.disconnect();
  await c.reconnect();
  assert.equal(c.redirect, undefined);
  assert.equal(c.elements.sessionPrompt.hidden, false);
  options.status = 503;
  await c.elements.resumeBtn.onclick();
  assert.match(c.elements.statusText.textContent, /Select Resume to try again/);
  assert.equal(c.elements.sessionPrompt.hidden, false);
  options.status = 200;
  options['/api/me'].sub = 'bob';
  await c.elements.resumeBtn.onclick();
  assert.equal(c.elements.sessionPrompt.hidden, false);
  options['/api/me'].sub = 'alice';
  await c.elements.resumeBtn.onclick();
  assert.equal(c.elements.sessionPrompt.hidden, true);
  await c.send();
  assert.deepEqual(c.sent.at(-1).history.map(m => m.content), ['Hello', 'partial …']);
});

test('interruption before the first token keeps the user message', async () => {
  const c = await client();
  c.event({ type: 'user', content: 'first half' });
  await c.send();
  assert.deepEqual(c.sent.at(-1).history, [{ role: 'user', content: 'first half' }]);
});

test('disconnect after done lets queued audio finish', async () => {
  const c = await client();
  c.audio(true);
  c.done();
  await c.disconnect();
  c.flush();
  await tick();
  assert.equal(c.sources.length, 2);
  assert.ok(c.sources.every(s => !s.stopped));
});

test('New preserves the empty hint and stale preferences use server defaults', async () => {
  const c = await client({
    saved: { hc_voice: 'old', hc_model: 'old' },
    '/api/voices': { voices: ['a', 'b'], default: 'b' },
    '/api/models': { models: ['c', 'd'], default: 'd' },
  });
  assert.equal(c.sent[0].voice, 'b');
  assert.equal(c.sent[0].model, 'd');
  c.elements.newConvBtn.onclick();
  c.elements.modelSelect.onchange();
  assert.equal(c.elements.log.children[0], c.elements.emptyHint);
});

test('voice clips are sent once per connection and checked before sending', async () => {
  const c = await client();
  const input = c.elements.refFileInput;
  const uri = 'data:audio/ogg;base64,T2dnUw==';
  c.elements.voiceModeSelect.value = 'reference';
  input.files = [{ size: 4, name: 'clip.ogg', uri }];
  await input.onchange();
  await c.send();
  assert.equal(c.sent.at(-1).tts.ref_audio, uri);
  await c.send();
  assert.equal(c.sent.at(-1).tts.reuse_ref_audio, true);
  assert.equal(c.sent.at(-1).tts.ref_audio, undefined);
  await c.disconnect();
  await c.reconnect();
  await c.send();
  assert.equal(c.sent.at(-1).tts.ref_audio, uri);
  input.files = [{ size: 9 * 1024 * 1024 }];
  await input.onchange();
  assert.match(c.elements.refFileStatus.textContent, /8 MiB/);
});

test('the header shows the server version from public config', async () => {
  const c = await client({ '/api/config': { version: '1.2.3' } });
  assert.equal(c.elements.serverVersion.textContent, 'v1.2.3');
  const dirty = await client({ '/api/config': { version: '1.2.3+dirty' } });
  assert.equal(dirty.elements.serverVersion.textContent, 'v1.2.3*');
  assert.equal(dirty.elements.serverVersion.title, '1.2.3+dirty');
  const dev = await client({ '/api/config': { version: 'devel' } });
  assert.equal(dev.elements.serverVersion.textContent, 'devel');
  const version = '0.0.0-20270101000000-abcdef123456+dirty';
  const local = await client({ '/api/config': { version } });
  assert.equal(local.elements.serverVersion.textContent, 'abcdef123456*');
  assert.equal(local.elements.serverVersion.title, version);
});

test('oversized turn messages fail locally without closing the socket', async () => {
  const c = await client({ '/api/config': { max_upload_bytes: 1024 } });
  c.done();
  await tick();
  c.elements.systemPromptInput.value = 'a'.repeat(1024);
  await c.send();
  assert.equal(c.sent.length, 1);
  c.elements.systemPromptInput.value = '';
  await c.send();
  assert.equal(c.sent[1].turn_id, 3);
});

test('resending a lost turn does not duplicate typed or transcribed history', async () => {
  for (const input of ['typed', 'voice', 'transcribed']) {
    const c = await client();
    if (input !== 'typed') {
      c.voice(0.1, 500);
      c.voice(0, 850);
      await tick();
      assert.equal(c.sent.at(-1).type, 'turn.audio_end');
      if (input === 'transcribed') {
        c.event({ type: 'transcript', turn_id: 2, text: 'Next' });
        c.event({ type: 'user', turn_id: 2, content: 'Next' });
      }
    }
    await c.disconnect();
    await c.reconnect();
    const notice = c.elements.log.children.at(-1);
    assert.equal(notice.className, 'bubble bubble-error');
    assert.match(notice.children[0].textContent, /repeat or resend/);
    await c.send();
    const expected = input === 'typed' ? [] : [{ role: 'user', content: 'Hello' }];
    assert.deepEqual(c.sent.at(-1).history, expected);
  }
});

test('a socket closing after barge-in warns when the recording cannot be sent', async () => {
  const c = await client();
  c.audio();
  c.voice(0.1, 500);
  assert.equal(c.sent.at(-1).type, 'turn.cancel');
  await c.disconnect();
  c.voice(0, 850);
  await tick();
  assert.match(c.elements.log.children.at(-1).children[0].textContent, /Message not sent/);
  assert.equal(c.sent.at(-1).type, 'turn.cancel');
});
