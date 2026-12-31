import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:home_chat/core/conversation_models.dart';
import 'package:home_chat/services/http_transport.dart';
import 'package:home_chat/services/llm_service.dart';
import 'package:home_chat/services/settings_store.dart';
import 'package:home_chat/services/stt_service.dart';
import 'package:home_chat/services/tts_service.dart';

class _FakeBackends {
  late final HttpServer server;
  final List<Map<String, dynamic>> requests = [];

  int llmFailFirst = 0;
  int ttsBusyCount = 0;
  bool holdTtsStream = false;
  List<String> llmDeltas = const ['Hello there. ', 'How are you?'];
  Map<String, dynamic>? llmUsage;
  String? llmStreamError;
  String summaryText = 'Compacted summary notes.';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_handle);
  }

  String get baseUrl => 'http://${server.address.host}:${server.port}/v1';

  Future<void> close() => server.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    final auth = req.headers.value(HttpHeaders.authorizationHeader);
    final rawBody = await req.fold<List<int>>([], (acc, b) => acc..addAll(b));

    if (req.method == 'GET' && path == '/v1/audio/voices') {
      requests.add({'path': path, 'auth': auth});
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'voices': ['alice', 'bob'],
          }),
        );
      await req.response.close();
      return;
    }

    if (req.method == 'GET' && path == '/v1/models') {
      requests.add({'path': path, 'auth': auth});
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'data': [
              {'id': 'whisper'},
            ],
          }),
        );
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && path == '/v1/audio/transcriptions') {
      requests.add({
        'path': path,
        'auth': auth,
        'contentType': req.headers.contentType?.toString(),
        'bodyText': utf8.decode(rawBody, allowMalformed: true),
      });
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'text': 'Hello world', 'language': 'en'}));
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && path == '/v1/chat/completions') {
      final json = jsonDecode(utf8.decode(rawBody)) as Map<String, dynamic>;
      requests.add({'path': path, 'auth': auth, 'body': json});

      if (llmFailFirst > 0) {
        llmFailFirst--;
        req.response
          ..statusCode = 502
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'error': {'message': 'temporary failure'},
            }),
          );
        await req.response.close();
        return;
      }

      if (json['stream'] != true) {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(
            jsonEncode({
              'choices': [
                {
                  'message': {'role': 'assistant', 'content': summaryText},
                },
              ],
            }),
          );
        await req.response.close();
        return;
      }

      req.response
        ..statusCode = 200
        ..bufferOutput = false
        ..headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream');
      if (llmStreamError != null) {
        req.response.write(
          'data: ${jsonEncode({
            'error': {'message': llmStreamError},
          })}\n\n',
        );
        await req.response.flush();
        await req.response.close();
        return;
      }
      for (final delta in llmDeltas) {
        req.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': delta},
              },
            ],
          })}\n\n',
        );
        await req.response.flush();
      }
      if (llmUsage != null) {
        req.response.write(
          'data: ${jsonEncode({'choices': [], 'usage': llmUsage})}\n\n',
        );
      }
      req.response.write('data: [DONE]\n\n');
      await req.response.close();
      return;
    }

    if (req.method == 'POST' && path == '/v1/audio/speech') {
      final json = jsonDecode(utf8.decode(rawBody)) as Map<String, dynamic>;
      requests.add({'path': path, 'auth': auth, 'body': json});

      if (ttsBusyCount > 0) {
        ttsBusyCount--;
        req.response
          ..statusCode = 503
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'error': 'busy'}));
        await req.response.close();
        return;
      }

      req.response
        ..statusCode = 200
        ..bufferOutput = false
        ..headers.set(HttpHeaders.contentTypeHeader, 'text/event-stream')
        ..headers.set('x-audio-sample-rate', '24000');

      final pcm = Uint8List.fromList([1, 0, 2, 0, 3, 0, 4, 0]);
      req.response.write(
        'data: ${jsonEncode({'type': 'speech.audio.delta', 'audio': base64Encode(pcm)})}\n\n',
      );
      await req.response.flush();

      if (holdTtsStream) {
        await Future<void>.delayed(const Duration(seconds: 5));
      }
      try {
        req.response.write(
          'data: ${jsonEncode({'type': 'speech.audio.done'})}\n\n',
        );
        await req.response.close();
      } catch (_) {
        // Client already disconnected on cancel.
      }
      return;
    }

    req.response.statusCode = 404;
    await req.response.close();
  }
}

void main() {
  late _FakeBackends backends;
  late HttpTransport transport;
  late SttService stt;
  late LlmService llm;
  late TtsService tts;
  late AppSettings settings;

  setUp(() async {
    backends = _FakeBackends();
    await backends.start();
    transport = HttpTransport();
    stt = SttService(transport);
    llm = LlmService(transport);
    tts = TtsService(transport);
    settings = AppSettings(
      sttUrl: backends.baseUrl,
      sttToken: 'stt-secret',
      llmUrl: backends.baseUrl,
      llmModel: 'test-llm',
      llmToken: 'llm-secret',
      ttsUrl: backends.baseUrl,
      ttsToken: 'tts-secret',
      selectedVoice: 'alice',
    );
  });

  tearDown(() async {
    transport.close(force: true);
    await backends.close();
  });

  test('STT sends multipart verbose_json request with bearer token', () async {
    final result = await stt.transcribe(
      audioBytes: Uint8List.fromList([10, 20, 30, 40]),
      settings: settings,
      cancelToken: CancelToken(),
    );

    expect(result.text, 'Hello world');
    expect(result.language, 'en');
    final req = backends.requests.single;
    expect(req['auth'], 'Bearer stt-secret');
    expect(req['bodyText'], contains('name="response_format"'));
    expect(req['bodyText'], contains('verbose_json'));
    expect(req['bodyText'], contains('name="model"'));
    expect(req['bodyText'], contains('whisper'));
    expect(req['bodyText'], contains('filename="speech.wav"'));
  });

  test('LLM streams deltas, parses usage, and retries once on 5xx', () async {
    backends.llmFailFirst = 1;
    backends.llmUsage = {
      'prompt_tokens': 120,
      'completion_tokens': 15,
      'prompt_tokens_details': {'cached_tokens': 96},
    };

    final deltas = <String>[];
    TokenUsage? usage;
    await for (final event in llm.streamChat(
      messages: const [LlmMessage(role: ChatRole.user, content: 'Hi')],
      settings: settings,
      cancelToken: CancelToken(),
    )) {
      if (event is LlmTextDelta) deltas.add(event.delta);
      if (event is LlmUsageEvent) usage = event.usage;
    }

    expect(deltas.join(), 'Hello there. How are you?');
    expect(usage?.promptTokens, 120);
    expect(usage?.completionTokens, 15);
    expect(usage?.cachedTokens, 96);
    expect(backends.requests.length, 2);
    final body = backends.requests.last['body'] as Map<String, dynamic>;
    expect(body['chat_template_kwargs'], {'enable_thinking': false});
    expect(body['stream_options'], {'include_usage': true});
  });

  test('LLM summarize performs non-streaming compaction call', () async {
    final summary = await llm.summarize(
      messages: const [
        LlmMessage(role: ChatRole.system, content: 'sys'),
        LlmMessage(role: ChatRole.user, content: 'u1'),
      ],
      settings: settings,
      cancelToken: CancelToken(),
    );
    expect(summary, 'Compacted summary notes.');
    final body = backends.requests.single['body'] as Map<String, dynamic>;
    expect(body['stream'], isFalse);
    expect(body['max_tokens'], 1024);
  });

  test(
    'TTS fetches voices, retries 503 busy, and streams PCM chunks',
    () async {
      final voices = await tts.fetchVoices(settings);
      expect(voices, ['alice', 'bob']);

      backends.ttsBusyCount = 1;
      final chunks = await tts
          .streamSpeech(
            text: 'Hello there.',
            language: 'english',
            settings: settings,
            cancelToken: CancelToken(),
          )
          .toList();

      expect(chunks.length, 1);
      expect(chunks.single.sampleRate, 24000);
      expect(chunks.single.pcmBytes, [1, 0, 2, 0, 3, 0, 4, 0]);
      final speechReq = backends.requests.last['body'] as Map<String, dynamic>;
      expect(speechReq['voice'], 'alice');
      expect(speechReq['response_format'], 'pcm');
      expect(speechReq['stream_format'], 'sse');
      expect(speechReq.containsKey('ref_audio'), isFalse);
    },
  );

  test(
    'TTS voice reference mode sends ref_audio and ref_text without voice',
    () async {
      final refSettings = settings.copyWith(
        voiceMode: VoiceMode.voiceReference,
        refAudioUrl: 'https://example.com/ref.wav',
        refText: 'Reference transcript.',
        ttsSpeed: 1.2,
      );

      final chunks = await tts
          .streamSpeech(
            text: 'Cloned voice test.',
            language: 'english',
            settings: refSettings,
            cancelToken: CancelToken(),
            resolvedRefAudio: 'https://example.com/ref.wav',
          )
          .toList();

      expect(chunks.length, 1);
      final body = backends.requests.single['body'] as Map<String, dynamic>;
      expect(body.containsKey('voice'), isFalse);
      expect(body['ref_audio'], 'https://example.com/ref.wav');
      expect(body['ref_text'], 'Reference transcript.');
      expect(body['speed'], 1.2);
    },
  );

  test('CancelToken aborts an in-flight TTS stream promptly', () async {
    backends.holdTtsStream = true;
    final token = CancelToken();

    final received = <TtsAudioChunk>[];
    Object? caught;
    try {
      await for (final chunk in tts.streamSpeech(
        text: 'Long sentence.',
        language: 'english',
        settings: settings,
        cancelToken: token,
      )) {
        received.add(chunk);
        token.cancel();
      }
    } catch (e) {
      caught = e;
    }

    expect(received.length, 1);
    expect(caught, isA<CancelledException>());
  });
}
