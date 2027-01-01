(() => {
  const $ = id => document.getElementById(id);

  const I18N = {
    en: {
      appTitle: 'HomeChat',
      handsFreeOff: 'Hands-free: off',
      handsFreeOn: 'Hands-free: on',
      newConversation: 'New',
      settings: 'Settings',
      emptyTitle: 'Hold to talk, enable Hands-free, or type below',
      holdToTalk: 'Hold to talk',
      releaseToSend: 'Release to send',
      listeningHandsFree: 'Listening (hands-free)…',
      handsFreeActive: 'Hands-free active — just speak',
      stop: 'Stop',
      typeHint: 'Or type a message',
      send: 'Send',
      compacting: 'Compacting…',
      basicSettings: 'Basic',
      signOut: 'Sign out',
      voice: 'Voice',
      audioCodec: 'Audio codec',
      codecAuto: 'Auto (Opus)',
      silencePause: 'Silence pause',
      uiLanguage: 'UI Language',
      advancedSettings: 'Advanced settings',
      llmModel: 'LLM Model',
      systemPrompt: 'System prompt',
      systemPromptHint: 'Leave blank for server default',
      maxTokens: 'Max tokens',
      contextTokens: 'Compaction tokens',
      voiceMode: 'Voice mode',
      serverVoice: 'Server voice',
      voiceReference: 'Voice reference (cloning)',
      transcribeRef: 'Transcribe',
      refLimit: 'Choose an audio clip up to 8 MiB.',
      messageLimit: 'Message too large. Use a smaller clip or start a new conversation.',
      refText: 'Reference transcript (ref_text)',
      speed: 'Speed',
      voiceInstructions: 'Voice instructions (optional)',
      seed: 'Seed (optional integer)',
      currentSummary: 'Current conversation summary',
      thinking: 'Thinking…',
      listening: 'Listening…',
      reconnecting: 'Reconnecting…',
      resumeFailed: 'Couldn’t check your session. Select Resume to try again.',
      unsent: 'Message not sent. Please repeat or resend it after reconnecting.',
      lostTurn: 'Connection lost before the reply. Please repeat or resend your message.',
      expired: 'Session expired. Sign in again in a new tab, then resume here.',
      signIn: 'Sign in',
      resume: 'Resume',
      sameAccount: 'Sign in with the original account to resume this chat.',
    },
    zh: {
      appTitle: 'HomeChat',
      handsFreeOff: '免提：关',
      handsFreeOn: '免提：开',
      newConversation: '新对话',
      settings: '设置',
      emptyTitle: '按住说话、开启免提，或在下方输入文字',
      holdToTalk: '按住说话',
      releaseToSend: '松开发送',
      listeningHandsFree: '正在聆听（免提）…',
      handsFreeActive: '免提已开启，直接说话即可',
      stop: '停止',
      typeHint: '或者输入文字消息',
      send: '发送',
      compacting: '正在压缩上下文…',
      basicSettings: '基础设置',
      signOut: '退出登录',
      voice: '音色',
      audioCodec: '音频编码',
      codecAuto: '自动 (Opus)',
      silencePause: '停顿判定',
      uiLanguage: '界面语言',
      advancedSettings: '高级设置',
      llmModel: 'LLM 模型',
      systemPrompt: '系统提示词',
      systemPromptHint: '留空使用服务端默认提示词',
      maxTokens: '最大输出 Token',
      contextTokens: '压缩阈值 Token',
      voiceMode: '音色模式',
      serverVoice: '服务端音色',
      voiceReference: '声音参考（克隆）',
      transcribeRef: '识别文本',
      refLimit: '请选择不超过 8 MiB 的音频文件。',
      messageLimit: '消息过大，请使用更小的音频文件或开启新对话。',
      refText: '参考音频文本 (ref_text)',
      speed: '语速',
      voiceInstructions: '语音风格指令（可选）',
      seed: '随机种子（可选整数）',
      currentSummary: '当前对话摘要',
      thinking: '正在思考…',
      listening: '正在聆听…',
      reconnecting: '正在重连…',
      resumeFailed: '无法检查登录状态，请点击“继续”重试。',
      unsent: '消息未发送，请在重新连接后再说一遍或重新发送。',
      lostTurn: '收到回复前连接已断开，请重新说一遍或再次发送消息。',
      expired: '登录已过期。请在新标签页中重新登录，然后返回此处继续。',
      signIn: '登录',
      resume: '继续',
      sameAccount: '请使用原账号登录以继续此对话。',
    },
  };

  const RECORDING_TYPES = ['audio/webm;codecs=opus', 'audio/ogg;codecs=opus', 'audio/mp4'];
  const VAD = {
    floorDown: 0.3,
    floorUp: 3.0,
    minFloor: 0.001,
    onsetRatio: 3.0,
    onsetMin: 0.01,
    onsetSec: 0.15,
    playbackRatio: 6,
    playbackSec: 0.35,
    maxGap: 0.1,
    onsetWindow: 0.25,
    preroll: 0.48,
    keepRatio: 2,
    keepMin: 0.006,
    minSpeech: 0.3,
    maxUtterance: 30,
  };

  let serverConfig = null;
  let accountSub = null;
  let sessionExpired = false;
  let ws = null;
  let reconnectTimer = null;
  let reconnectDelayMs = 1000;
  let nextTurnId = 1;
  let nextReqId = 1;

  let history = [];
  let summary = '';
  let conversationId = 0;
  let compacting = false;
  let activeTurn = null;
  let pendingCompacts = new Map();

  let audioCtx = null;
  let nextPlayAt = 0;
  let playingSources = new Set();
  let opusSupported = null;

  let mediaStream = null;
  let micCtx = null;
  let levels = null;
  let delayedMic = null;
  let openingMic = null;
  let talkPressed = false;
  // Invalidate pending recorder and codec promises when a new utterance starts.
  let generation = 0;
  let recorder = null;
  let recordStartedAt = 0;
  let isHandsFree = false;
  let isManualRecording = false;
  let isAutoRecording = false;
  let wakeLock = null;
  let sentReference = null;
  let refDataUri = '';

  const vad = { pitchHold: 0, floor: 0.005, onset: [], gapFrames: 0, silence: 0, voiced: 0, length: 0, meterTime: 0, peak: 0 };

  const store = {
    get(k, d = '') { return localStorage.getItem('hc_' + k) ?? d; },
    set(k, v) { localStorage.setItem('hc_' + k, String(v)); },
  };

  function lang() {
    const saved = store.get('lang', navigator.language?.startsWith('zh') ? 'zh' : 'en');
    return saved === 'zh' ? 'zh' : 'en';
  }

  function t(key) {
    return (I18N[lang()] || I18N.en)[key] || key;
  }

  function applyI18n() {
    document.querySelectorAll('[data-i18n]').forEach(el => {
      el.textContent = t(el.dataset.i18n);
    });
    document.querySelectorAll('[data-i18n-placeholder]').forEach(el => {
      el.placeholder = t(el.dataset.i18nPlaceholder);
    });
    updateTalkButton();
    updateHandsFreeButton();
    updateVoiceBadge();
  }

  function setStatus(text) {
    $('statusText').textContent = text || '';
  }

  function setConnState(state) {
    const dot = $('connDot');
    dot.className = 'dot ' + (state === 'online' ? 'dot-online' : state === 'error' ? 'dot-error' : 'dot-offline');
    dot.title = state;
  }

  function updateVoiceBadge() {
    const mode = $('voiceModeSelect').value;
    const label = mode === 'reference' ? 'Ref' : ($('voiceSelect').value || '—');
    $('voiceBadge').textContent = label;
    const model = $('modelSelect').value || 'auto';
    $('emptySub').textContent = `${t('voice')}: ${label} · ${t('llmModel')}: ${model}`;
  }

  function updateHandsFreeButton() {
    const btn = $('handsFreeBtn');
    btn.textContent = isHandsFree ? t('handsFreeOn') : t('handsFreeOff');
    btn.classList.toggle('btn-handsfree-on', isHandsFree);
  }

  function updateTalkButton() {
    const btn = $('talkBtn');
    btn.classList.remove('recording', 'handsfree', 'auto-recording');
    if (isAutoRecording) {
      btn.classList.add('auto-recording');
      btn.textContent = t('listeningHandsFree');
    } else if (isManualRecording) {
      btn.classList.add('recording');
      btn.textContent = t('releaseToSend');
    } else if (isHandsFree) {
      btn.classList.add('handsfree');
      btn.textContent = t('handsFreeActive');
    } else {
      btn.textContent = t('holdToTalk');
    }
    $('stopBtn').classList.toggle('hidden', !activeTurn && playingSources.size === 0);
  }

  function appendBubble(kind, text, meta = '') {
    $('emptyHint')?.classList.add('hidden');
    const div = document.createElement('div');
    div.className = `bubble bubble-${kind}`;
    const body = document.createElement('div');
    body.className = 'bubble-text';
    body.textContent = text;
    div.appendChild(body);
    const metaEl = document.createElement('div');
    metaEl.className = 'bubble-meta';
    metaEl.textContent = meta;
    if (!meta) metaEl.classList.add('hidden');
    div.appendChild(metaEl);
    $('log').appendChild(div);
    $('log').scrollTop = $('log').scrollHeight;
    return { div, body, metaEl };
  }

  function updateSummaryPreview() {
    const box = $('summaryPreviewBox');
    if (summary) {
      box.classList.remove('hidden');
      $('summaryPreviewText').textContent = summary;
    } else {
      box.classList.add('hidden');
    }
  }

  function ensureAudioCtx() {
    if (!audioCtx) {
      const AC = window.AudioContext || window.webkitAudioContext;
      audioCtx = new AC();
    }
    if (audioCtx.state === 'suspended') {
      audioCtx.resume().catch(() => {});
    }
    return audioCtx;
  }

  function scheduleBuffer(buffer) {
    const ctx = ensureAudioCtx();
    const src = ctx.createBufferSource();
    src.buffer = buffer;
    src.connect(ctx.destination);
    const now = ctx.currentTime;
    const startAt = Math.max(now + 0.02, nextPlayAt);
    nextPlayAt = startAt + buffer.duration;
    playingSources.add(src);
    src.onended = () => {
      playingSources.delete(src);
      updateTalkButton();
    };
    src.start(startAt);
    updateTalkButton();
  }

  function stopPlayback() {
    for (const src of playingSources) {
      try { src.stop(); } catch {}
    }
    playingSources.clear();
    nextPlayAt = 0;
    updateTalkButton();
  }

  function playPCM(bytes, sampleRate) {
    const alignedLen = bytes.byteLength - (bytes.byteLength % 2);
    if (alignedLen <= 0) return;
    const view = new Int16Array(bytes.buffer, bytes.byteOffset, alignedLen / 2);
    const ctx = ensureAudioCtx();
    const buf = ctx.createBuffer(1, view.length, sampleRate || 24000);
    const ch = buf.getChannelData(0);
    for (let i = 0; i < view.length; i++) {
      ch[i] = view[i] / 32768;
    }
    scheduleBuffer(buf);
  }

  async function resolveCodec() {
    const selected = $('codecSelect').value;
    if (selected === 'pcm') return 'pcm';
    if (serverConfig && serverConfig.features && !serverConfig.features.opus) return 'pcm';
    if (opusSupported === null) {
      if (typeof AudioDecoder === 'undefined') {
        opusSupported = false;
      } else {
        try {
          const res = await AudioDecoder.isConfigSupported({
            codec: 'opus',
            sampleRate: 48000,
            numberOfChannels: 1,
          });
          opusSupported = !!res.supported;
        } catch {
          opusSupported = false;
        }
      }
    }
    return opusSupported ? 'opus' : 'pcm';
  }

  function pauseSession() {
    sessionExpired = true;
    if (isHandsFree) toggleHandsFree();
    $('sessionPrompt').hidden = false;
    setStatus('');
  }

  async function checkSession() {
    const res = await fetch('/api/me', { cache: 'no-store', signal: AbortSignal.timeout?.(5000) });
    if (res.status === 401) {
      pauseSession();
      return false;
    }
    if (!res.ok) throw new Error('Session check unavailable');
    const me = await res.json();
    if (accountSub && me.sub !== accountSub) {
      pauseSession();
      setStatus(t('sameAccount'));
      return false;
    }
    accountSub = me.sub;
    return true;
  }

  function connectWS() {
    if (sessionExpired) return;
    if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) return;
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    sentReference = null;
    const socket = new WebSocket(`${proto}//${location.host}/api/ws`);
    socket.binaryType = 'arraybuffer';
    ws = socket;

    socket.onopen = () => {
      reconnectDelayMs = 1000;
      setConnState('online');
      if ($('statusText').textContent === t('reconnecting')) setStatus('');
    };

    socket.onmessage = ev => {
      if (socket !== ws) return;
      if (typeof ev.data === 'string') {
        handleServerJSON(JSON.parse(ev.data));
      } else if (ev.data instanceof ArrayBuffer) {
        handleServerBinary(ev.data);
      }
    };

    socket.onclose = () => {
      if (socket !== ws) return;
      // A completed reply may still be flushing its decoder. Let playback continue.
      if (activeTurn && !activeTurn.done) {
        if (activeTurn.reply) {
          interrupt(false);
        } else {
          appendBubble('error', t('lostTurn'));
          failTurn(activeTurn);
        }
      }
      pendingCompacts.clear();
      compacting = false;
      $('compactBadge').classList.add('hidden');
      setConnState('offline');
      scheduleReconnect();
    };

    socket.onerror = () => {
      setConnState('error');
    };
  }

  function scheduleReconnect() {
    if (reconnectTimer) return;
    setStatus(t('reconnecting'));
    reconnectTimer = setTimeout(async () => {
      reconnectTimer = null;
      reconnectDelayMs = Math.min(reconnectDelayMs * 2, 15000);
      try {
        if (await checkSession()) connectWS();
      } catch {
        scheduleReconnect();
      }
    }, reconnectDelayMs);
  }

  function sendJSON(obj) {
    if (!ws || ws.readyState !== WebSocket.OPEN) {
      throw new Error(t('unsent'));
    }
    const payload = JSON.stringify(obj);
    if (new Blob([payload]).size > (serverConfig?.max_upload_bytes || 32 * 1024 * 1024)) {
      throw new Error(t('messageLimit'));
    }
    ws.send(payload);
  }

  function interrupt(sendCancel = true) {
    generation++;
    if (activeTurn) {
      const turn = activeTurn;
      turn.cancelled = true;
      for (const p of turn.opusPlayers.values()) p.close();
      turn.opusPlayers.clear();
      if (sendCancel && ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'turn.cancel', turn_id: turn.id }));
      }
      finishTurn(turn, true);
    }
    stopPlayback();
  }

  function failTurn(turn) {
    if (activeTurn !== turn) return;
    turn.failed = true;
    interrupt(false);
    setStatus(isHandsFree ? t('handsFreeActive') : '');
  }

  function finishTurn(turn, interrupted) {
    if (turn.finished) return;
    turn.finished = true;
    if (activeTurn === turn) activeTurn = null;
    if (!turn.failed && turn.userContent) history.push({ role: 'user', content: turn.userContent });
    if (!turn.failed && turn.reply) {
      history.push({ role: 'assistant', content: turn.reply + (interrupted ? ' …' : '') });
    }
    if (!turn.failed && interrupted && turn.botBubble) {
      turn.botBubble.metaEl.classList.remove('hidden');
      turn.botBubble.metaEl.textContent = `${turn.botBubble.metaEl.textContent} (interrupted)`.trim();
    }
    if (!interrupted && turn.shouldCompact && turn.summaryAtStart === summary) {
      runCompaction();
    }
    updateTalkButton();
  }

  function handleServerJSON(ev) {
    if (ev.type === 'compact.done') {
      const pending = pendingCompacts.get(ev.req_id);
      pendingCompacts.delete(ev.req_id);
      compacting = false;
      $('compactBadge').classList.add('hidden');
      if (pending && pending.conversationId === conversationId) {
        summary = ev.summary || '';
        const drop = Math.max(0, pending.sentLen - (ev.keep || 0));
        history = history.slice(drop);
        updateSummaryPreview();
      }
      return;
    }
    if (ev.type === 'compact.error') {
      pendingCompacts.delete(ev.req_id);
      compacting = false;
      $('compactBadge').classList.add('hidden');
      setStatus(`Compaction failed: ${ev.message}`);
      return;
    }

    const turn = activeTurn;
    if (!turn || ev.turn_id !== turn.id || turn.cancelled) return;

    switch (ev.type) {
      case 'transcript': {
        const kb = turn.recordedBytes ? Math.round(turn.recordedBytes / 1024) : 0;
        const meta = `STT ${ev.seconds ?? '-'}s · ${ev.language || '?'} · sent ${kb} kB ${ev.format || ''}`;
        turn.userContent = ev.text || '';
        turn.userBubble = appendBubble('user', ev.text || '(nothing heard)', meta);
        break;
      }
      case 'user':
        turn.userContent = ev.content || '';
        break;
      case 'tool_call': {
        let chip = turn.toolChips.get(ev.call_id);
        const label = `${ev.name} (${ev.status})${ev.summary ? ': ' + ev.summary : ''}`;
        if (!chip) {
          chip = appendBubble('tool', label);
          turn.toolChips.set(ev.call_id, chip);
        } else {
          chip.body.textContent = label;
        }
        break;
      }
      case 'text':
        turn.reply += ev.delta || '';
        if (!turn.botBubble) {
          turn.botBubble = appendBubble('assistant', turn.reply);
        } else {
          turn.botBubble.body.textContent = turn.reply;
          $('log').scrollTop = $('log').scrollHeight;
        }
        break;
      case 'audio_meta':
        turn.chunkMeta.set(ev.index, ev);
        setStatus(`Speaking · chunk ${(ev.index || 0) + 1}`);
        break;
      case 'error':
        appendBubble('error', `${ev.stage || 'server'} error: ${ev.message}`);
        if (ev.stage === 'protocol') sentReference = null;
        if (ev.stage !== 'tts') failTurn(turn);
        break;
      case 'done': {
        turn.done = true;
        const tm = ev.timings || {};
        const usage = ev.usage;
        const tok = usage
          ? ` · prompt ${usage.prompt_tokens} tokens, ${usage.cached_tokens ?? '?'} cached`
          : '';
        const kb = Math.round(turn.audioBytes / 1024);
        if (turn.botBubble) {
          turn.botBubble.metaEl.classList.remove('hidden');
          turn.botBubble.metaEl.textContent =
            `first token ${tm.llm_first_token ?? '-'}s · first audio ${tm.first_audio ?? '-'}s · ` +
            `LLM done ${tm.llm_done ?? '-'}s · ${turn.codec} ${kb} kB${tok}`;
        }
        turn.shouldCompact = !!ev.compact;
        // A failed TTS chunk can be missing its end marker. Flush any
        // remaining decoders before releasing this turn's cancellation flag.
        for (const index of turn.opusPlayers.keys()) finishOpusChunk(turn, index);
        Promise.resolve(turn.decodeTail).then(() => {
          if (turn !== activeTurn) return;
          finishTurn(turn, false);
          setStatus(isHandsFree ? t('handsFreeActive') : '');
        });
        break;
      }
    }
  }

  function finishOpusChunk(turn, index) {
    const player = turn.opusPlayers.get(index);
    turn.opusPlayers.delete(index);
    // The decoder checks turn.cancelled on every output, including during flush.
    turn.decodeTail = Promise.all([turn.decodeTail, player.finish().catch(() => {})]);
  }

  function handleServerBinary(buf) {
    if (buf.byteLength < 8) return;
    const view = new DataView(buf);
    const turnId = view.getUint32(0, false);
    const chunkIndex = view.getUint16(4, false);
    const codecByte = view.getUint8(6);
    const flags = view.getUint8(7);
    const chunkEnd = (flags & 0x01) !== 0;

    const turn = activeTurn;
    if (!turn || turn.id !== turnId || turn.cancelled) return;

    const payload = new Uint8Array(buf, 8);
    turn.audioBytes += payload.byteLength;

    if (codecByte === 1) {
      let player = turn.opusPlayers.get(chunkIndex);
      if (!player) {
        // Hold decoded buffers until all earlier chunks have finished flushing.
        let queued = turn.decodeTail ? [] : null;
        if (turn.decodeTail) turn.decodeTail.then(() => {
          if (!turn.cancelled) queued.forEach(scheduleBuffer);
          queued = null;
        });
        player = createOpusPlayer(
          ensureAudioCtx(),
          buffer => queued ? queued.push(buffer) : scheduleBuffer(buffer),
          () => turn.cancelled,
          err => appendBubble('error', `Playback error: ${err.message}`),
        );
        turn.opusPlayers.set(chunkIndex, player);
      }
      if (payload.byteLength > 0) {
        try {
          player.feed(payload);
        } catch (err) {
          appendBubble('error', `Opus decode error: ${err.message}`);
        }
      }
      if (chunkEnd) finishOpusChunk(turn, chunkIndex);
    } else if (payload.byteLength > 0) {
      const meta = turn.chunkMeta.get(chunkIndex);
      playPCM(payload, meta?.sample_rate || 24000);
    }
  }

  function buildTurnOverrides() {
    const mode = $('voiceModeSelect').value;
    const tts = {
      task_type: $('ttsTaskTypeSelect').value || 'Base',
      speed: parseFloat($('speedRange').value) || 1.0,
      instructions: $('ttsInstructionsInput').value.trim(),
    };
    const seedRaw = $('ttsSeedInput').value.trim();
    if (seedRaw !== '' && !Number.isNaN(Number(seedRaw))) {
      tts.seed = parseInt(seedRaw, 10);
    }
    let voice = '';
    if (mode === 'reference') {
      if (refDataUri && sentReference === refDataUri) tts.reuse_ref_audio = true;
      else tts.ref_audio = refDataUri;
      tts.ref_text = $('refTextInput').value.trim();
      tts.x_vector_only_mode = $('xVectorOnlyInput').checked;
    } else {
      voice = $('voiceSelect').value || '';
    }
    return {
      voice,
      tts,
      model: $('modelSelect').value || '',
      system_prompt: $('systemPromptInput').value,
      max_tokens: parseInt($('maxTokensInput').value, 10) || 0,
      context_tokens: parseInt($('contextTokensInput').value, 10) || 0,
    };
  }

  async function startTurn({ text = '', audioBlob = null }) {
    interrupt(true);
    ensureAudioCtx();
    const current = generation;
    const codec = await resolveCodec();
    if (current !== generation) return;
    const turnId = nextTurnId++;
    const overrides = buildTurnOverrides();

    const turn = {
      id: turnId,
      codec,
      userContent: text,
      userBubble: text ? appendBubble('user', text) : null,
      botBubble: null,
      reply: '',
      audioBytes: 0,
      recordedBytes: audioBlob ? audioBlob.size : 0,
      summaryAtStart: summary,
      cancelled: false,
      finished: false,
      shouldCompact: false,
      chunkMeta: new Map(),
      opusPlayers: new Map(),
      decodeTail: null,
      toolChips: new Map(),
    };
    activeTurn = turn;
    setStatus(t('thinking'));
    updateTalkButton();

    try {
      if (audioBlob && audioBlob.size + 4 > (serverConfig?.max_upload_bytes || 32 * 1024 * 1024)) {
        throw new Error(t('messageLimit'));
      }
      sendJSON({
        type: 'turn.start',
        turn_id: turnId,
        text,
        expect_audio: !!audioBlob,
        codec,
        history,
        summary,
        ...overrides,
      });

      if (!overrides.tts.reuse_ref_audio) sentReference = overrides.tts.ref_audio || null;
      if (audioBlob) {
        const audioBuf = await audioBlob.arrayBuffer();
        if (turn !== activeTurn) return;
        const frame = new Uint8Array(4 + audioBuf.byteLength);
        new DataView(frame.buffer).setUint32(0, turnId, false);
        frame.set(new Uint8Array(audioBuf), 4);
        ws.send(frame.buffer);
        sendJSON({ type: 'turn.audio_end', turn_id: turnId });
      }
    } catch (err) {
      appendBubble('error', err.message);
      failTurn(turn);
    }
  }

  function runCompaction() {
    if (compacting || !ws || ws.readyState !== WebSocket.OPEN) return;
    compacting = true;
    $('compactBadge').classList.remove('hidden');
    const reqId = `c-${nextReqId++}`;
    pendingCompacts.set(reqId, { sentLen: history.length, conversationId });
    try {
      sendJSON({
        type: 'compact',
        req_id: reqId,
        history,
        summary,
        system_prompt: $('systemPromptInput').value,
        model: $('modelSelect').value || '',
      });
    } catch (err) {
      handleServerJSON({ type: 'compact.error', req_id: reqId, message: err.message });
    }
  }

  // Microphone & Hands-Free VAD
  async function ensureMic() {
    ensureAudioCtx();
    if (openingMic) return openingMic;
    if (mediaStream) return;
    openingMic = openMic();
    try {
      await openingMic;
    } catch (err) {
      stopMic();
      throw err;
    } finally {
      openingMic = null;
    }
  }

  async function openMic() {
    const AC = window.AudioContext || window.webkitAudioContext;
    micCtx = new AC();
    await micCtx.audioWorklet.addModule('/assets/mic_levels.js');
    mediaStream = await navigator.mediaDevices.getUserMedia({
      audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1 },
    });
    const micSource = micCtx.createMediaStreamSource(mediaStream);
    // Reduce wind rumble before both detection and hands-free recording.
    const mic = micCtx.createBiquadFilter();
    mic.type = 'highpass';
    mic.frequency.value = 150;
    mic.Q.value = -3;
    micSource.connect(mic);
    // Detect speech live, but record from a delayed branch to keep the first syllable.
    const delay = micCtx.createDelay(1);
    delay.delayTime.value = VAD.preroll;
    delayedMic = micCtx.createMediaStreamDestination();
    delayedMic.channelCount = 1;
    mic.connect(delay);
    delay.connect(delayedMic);
    levels = new AudioWorkletNode(micCtx, 'mic-levels', { numberOfOutputs: 0 });
    levels.port.onmessage = ({ data }) => detectSpeech(data.rms, data.dt, data.periodic);
    mic.connect(levels);
  }

  function stopMic() {
    if (levels) levels.port.close();
    levels = null;
    delayedMic = null;
    if (recorder) stopRecorder();
    if (mediaStream) {
      mediaStream.getTracks().forEach(tr => tr.stop());
      mediaStream = null;
    }
    if (micCtx) {
      micCtx.close().catch(() => {});
      micCtx = null;
    }
    $('meterFill').style.width = '0%';
  }

  function startRecorder(source) {
    vad.onset.length = vad.gapFrames = 0;
    const mimeType = RECORDING_TYPES.find(m => MediaRecorder.isTypeSupported(m)) || '';
    const rec = new MediaRecorder(source, { mimeType, audioBitsPerSecond: 32000 });
    const chunks = [];
    rec.ondataavailable = ev => { if (ev.data?.size) chunks.push(ev.data); };
    rec.start();
    recorder = { rec, chunks };
    recordStartedAt = micCtx.currentTime;
    setStatus(t('listening'));
  }

  function stopRecorder() {
    const { rec, chunks } = recorder;
    recorder = null;
    return new Promise(resolve => {
      rec.onstop = () => resolve(new Blob(chunks, { type: rec.mimeType || 'audio/webm' }));
      if (rec.state === 'inactive') resolve(new Blob());
      else rec.stop();
    });
  }

  async function endUtterance(keep) {
    const current = generation;
    const manual = isManualRecording;
    const duration = micCtx.currentTime - recordStartedAt;
    isAutoRecording = isManualRecording = false;
    updateTalkButton();
    const blob = await stopRecorder();
    if (!isHandsFree && !recorder && !talkPressed) stopMic();
    if (current !== generation || (!manual && !isHandsFree)) return;
    if (keep && duration >= 0.3 && blob.size) {
      await startTurn({ audioBlob: blob });
    } else {
      setStatus(manual ? 'Too short; hold while speaking.' : t('handsFreeActive'));
    }
  }

  function detectSpeech(rms, dt, periodic) {
    vad.peak = Math.max(vad.peak, rms);
    vad.meterTime += dt;
    if (vad.meterTime >= 0.05) {
      const level = Math.min(1, Math.sqrt(vad.peak) * 2.5);
      $('meterFill').style.width = `${Math.round(level * 100)}%`;
      vad.meterTime = vad.peak = 0;
    }
    if (!isHandsFree || isManualRecording) return;

    // Allow unvoiced consonants near vowels. Sustained noise alone must
    // neither start a turn nor prevent the silence timer from expiring.
    vad.pitchHold = periodic ? 0.06 : Math.max(0, vad.pitchHold - dt);
    const speech = vad.pitchHold > 0;

    if (!isAutoRecording) {
      // Only raise the threshold during playback. Thinking and network gaps
      // still allow a normal onset, even while a turn is in flight.
      const playing = audioCtx.currentTime < nextPlayAt;
      // Require a strong start over speaker bleed, then allow softer syllables.
      const ratio = playing && !vad.onset.includes(true) ? VAD.playbackRatio : VAD.onsetRatio;
      // Count voiced time in a bounded window. A consonant or a breath may
      // split syllables, but separate noises must not accumulate indefinitely.
      const voiced = speech && rms > Math.max(VAD.onsetMin, vad.floor * ratio);
      const required = playing ? VAD.playbackSec : VAD.onsetSec;
      const windowSec = playing ? VAD.preroll : VAD.onsetWindow;
      vad.onset.push(voiced);
      const windowFrames = Math.round(windowSec / dt);
      while (vad.onset.length > windowFrames) vad.onset.shift();
      if (!voiced) {
        if (++vad.gapFrames >= Math.round(VAD.maxGap / dt)) vad.onset.length = 0;
        if (speech && rms > vad.floor) return;
        const tau = rms < vad.floor ? VAD.floorDown : VAD.floorUp;
        vad.floor = Math.max(VAD.minFloor, vad.floor + (rms - vad.floor) * Math.min(1, dt / tau));
        return;
      }
      vad.gapFrames = 0;
      const count = vad.onset.reduce((n, above) => n + Number(above), 0);
      if (count < Math.round(required / dt)) return;
      vad.voiced = count * dt;
      vad.length = vad.onset.length * dt;
      vad.silence = 0;
      interrupt(true);
      try {
        startRecorder(delayedMic.stream);
        isAutoRecording = true;
        updateTalkButton();
      } catch (err) {
        setStatus(`Mic error: ${err.message}`);
      }
      return;
    }

    vad.length += dt;
    if (speech && rms > Math.max(VAD.keepMin, vad.floor * VAD.keepRatio)) {
      vad.silence = 0;
      vad.voiced += dt;
    } else {
      vad.silence += dt;
    }
    const hangover = parseFloat($('hangoverRange').value) || 0.8;
    if (vad.silence >= hangover || vad.length >= VAD.maxUtterance) {
      endUtterance(vad.voiced >= VAD.minSpeech);
    }
  }

  async function pressTalk() {
    if (sessionExpired) return;
    if (talkPressed || recorder) return;
    talkPressed = true;
    interrupt(true);
    try {
      await ensureMic();
      if (!talkPressed || recorder) {
        if (!isHandsFree && !recorder) stopMic();
        return;
      }
      startRecorder(mediaStream);
      isManualRecording = true;
      updateTalkButton();
    } catch (err) {
      if (!isHandsFree) stopMic();
      setStatus(`Mic error: ${err.message}`);
    }
  }

  function releaseTalk() {
    talkPressed = false;
    if (isManualRecording) endUtterance(true);
  }

  async function toggleHandsFree() {
    if (sessionExpired && !isHandsFree) return;
    if (!isHandsFree) {
      try {
        await ensureMic();
        isHandsFree = true;
        vad.pitchHold = 0;
        vad.floor = 0.005;
        vad.onset.length = vad.gapFrames = 0;
        if (navigator.wakeLock?.request) {
          wakeLock = await navigator.wakeLock.request('screen').catch(() => null);
        }
        setStatus(t('handsFreeActive'));
      } catch (err) {
        setStatus(`Mic error: ${err.message}`);
      }
    } else {
      isHandsFree = false;
      isAutoRecording = false;
      if (!isManualRecording) stopMic();
      if (wakeLock) { wakeLock.release().catch(() => {}); wakeLock = null; }
      setStatus('');
    }
    updateHandsFreeButton();
    updateTalkButton();
  }

  // Bootstrap API calls
  async function fetchConfigAndUser() {
    try {
      const cfgRes = await fetch('/api/config');
      if (cfgRes.ok) {
        serverConfig = await cfgRes.json();
        const version = serverConfig.version || '';
        $('serverVersion').title = version;
        const clean = version.replace(/\+dirty$/, '');
        const revision = clean.match(/-([0-9a-f]{12})$/);
        const label = revision ? revision[1] : clean.replace(/^(?=\d)/, 'v');
        $('serverVersion').textContent = label + (version === clean ? '' : '*');
        const def = serverConfig.defaults || {};
        if (!$('maxTokensInput').value) $('maxTokensInput').value = def.max_tokens || 512;
        if (!$('contextTokensInput').value) $('contextTokensInput').value = def.context_tokens || 16384;
      }
    } catch {}

    try {
      const meRes = await fetch('/api/me');
      if (meRes.ok) {
        const me = await meRes.json();
        accountSub = me.sub;
        if (me.auth_enabled) {
          $('accountRow').classList.remove('hidden');
          $('accountName').textContent = me.name || me.sub;
          $('accountEmail').textContent = me.email || '';
        }
      }
    } catch {}
  }

  async function fetchVoices() {
    try {
      const res = await fetch('/api/voices');
      if (!res.ok) return;
      const body = await res.json();
      const sel = $('voiceSelect');
      const saved = store.get('voice');
      sel.innerHTML = '';
      const selected = body.voices?.includes(saved) ? saved : body.default;
      for (const v of (body.voices || [])) {
        sel.add(new Option(v, v, false, v === selected));
      }
      updateVoiceBadge();
    } catch {}
  }

  async function fetchModels() {
    try {
      const res = await fetch('/api/models');
      if (!res.ok) return;
      const body = await res.json();
      const sel = $('modelSelect');
      const saved = store.get('model');
      sel.innerHTML = '';
      const selected = body.models?.includes(saved) ? saved : body.default;
      for (const m of (body.models || [])) {
        sel.add(new Option(m, m, false, m === selected));
      }
      updateVoiceBadge();
    } catch {}
  }

  function wireEvents() {
    $('resumeBtn').onclick = async () => {
      try {
        if (!await checkSession()) return;
        sessionExpired = false;
        $('sessionPrompt').hidden = true;
        setStatus(t('reconnecting'));
        connectWS();
      } catch {
        sessionExpired = true;
        $('sessionPrompt').hidden = false;
        setStatus(t('resumeFailed'));
      }
    };
    $('settingsToggleBtn').onclick = () => $('settingsDrawer').classList.toggle('hidden');
    $('settingsCloseBtn').onclick = () => $('settingsDrawer').classList.add('hidden');
    $('handsFreeBtn').onclick = toggleHandsFree;
    $('stopBtn').onclick = () => interrupt(true);
    $('newConvBtn').onclick = () => {
      interrupt(true);
      history = [];
      summary = '';
      conversationId++;
      $('log').replaceChildren($('emptyHint'));
      $('emptyHint').classList.remove('hidden');
      updateSummaryPreview();
      setStatus(isHandsFree ? t('handsFreeActive') : '');
    };

    const talkBtn = $('talkBtn');
    talkBtn.addEventListener('pointerdown', e => { e.preventDefault(); pressTalk(); });
    talkBtn.addEventListener('pointerup', () => releaseTalk());
    talkBtn.addEventListener('pointercancel', () => releaseTalk());
    talkBtn.addEventListener('pointerleave', () => releaseTalk());

    document.addEventListener('keydown', e => {
      if (e.code === 'Space' && !e.repeat && !e.target.matches('input, textarea, select, summary')) {
        e.preventDefault();
        pressTalk();
      }
    });
    document.addEventListener('keyup', e => {
      if (e.code === 'Space' && !e.target.matches('input, textarea, select, summary')) {
        releaseTalk();
      }
    });

    $('textForm').onsubmit = e => {
      e.preventDefault();
      if (sessionExpired || ws?.readyState !== WebSocket.OPEN) return;
      const val = $('textInput').value.trim();
      if (!val) return;
      $('textInput').value = '';
      startTurn({ text: val });
    };

    $('voiceSelect').onchange = () => { store.set('voice', $('voiceSelect').value); updateVoiceBadge(); };
    $('modelSelect').onchange = () => { store.set('model', $('modelSelect').value); updateVoiceBadge(); };
    $('codecSelect').value = store.get('codec', 'auto');
    $('codecSelect').onchange = () => store.set('codec', $('codecSelect').value);

    const hangover = store.get('hangover', '0.8');
    $('hangoverRange').value = hangover;
    $('hangoverVal').textContent = `${parseFloat(hangover).toFixed(1)} s`;
    $('hangoverRange').oninput = () => {
      const v = parseFloat($('hangoverRange').value).toFixed(1);
      $('hangoverVal').textContent = `${v} s`;
      store.set('hangover', v);
    };

    $('uiLangSelect').value = lang();
    $('uiLangSelect').onchange = () => { store.set('lang', $('uiLangSelect').value); applyI18n(); };

    $('systemPromptInput').value = store.get('system_prompt', '');
    $('systemPromptInput').onchange = () => store.set('system_prompt', $('systemPromptInput').value);

    $('voiceModeSelect').value = store.get('voice_mode', 'server');
    const syncVoiceMode = () => {
      const isRef = $('voiceModeSelect').value === 'reference';
      $('refVoiceBox').classList.toggle('hidden', !isRef);
      updateVoiceBadge();
    };
    syncVoiceMode();
    $('voiceModeSelect').onchange = () => { store.set('voice_mode', $('voiceModeSelect').value); syncVoiceMode(); };

    $('speedRange').oninput = () => {
      $('speedVal').textContent = `${parseFloat($('speedRange').value).toFixed(2)}×`;
    };

    $('refFileInput').onchange = async () => {
      const file = $('refFileInput').files?.[0];
      refDataUri = '';
      if (!file) return;
      if (file.size > 8 * 1024 * 1024) {
        $('refFileInput').value = '';
        $('refFileStatus').textContent = t('refLimit');
        return;
      }
      const reader = new FileReader();
      reader.onload = () => {
        if ($('refFileInput').files?.[0] !== file) return;
        refDataUri = String(reader.result || '');
        $('refFileStatus').textContent = `${file.name} (${Math.round(file.size / 1024)} kB)`;
      };
      reader.readAsDataURL(file);
    };

    $('transcribeRefBtn').onclick = async () => {
      const file = $('refFileInput').files?.[0];
      if (!file) return;
      $('refFileStatus').textContent = 'Transcribing…';
      try {
        const form = new FormData();
        form.append('file', file, file.name);
        const res = await fetch('/api/transcribe', { method: 'POST', body: form });
        const body = await res.json();
        if (!res.ok) throw new Error(body.error || res.statusText);
        $('refTextInput').value = body.text || '';
        $('refFileStatus').textContent = 'Transcribed.';
      } catch (err) {
        $('refFileStatus').textContent = `Error: ${err.message}`;
      }
    };

    $('refreshVoicesBtn').onclick = fetchVoices;
    $('refreshModelsBtn').onclick = fetchModels;
  }

  async function init() {
    wireEvents();
    applyI18n();
    await fetchConfigAndUser();
    await Promise.all([fetchVoices(), fetchModels()]);
    connectWS();
  }

  init();
})();
