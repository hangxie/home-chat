import 'package:audio_session/audio_session.dart';
import 'package:material_ui/material_ui.dart';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, TargetPlatform;

import 'audio/android_hands_free.dart';
import 'audio/audio_recorder_service.dart';
import 'audio/audio_session_manager.dart';
import 'audio/pcm_audio_player.dart';
import 'l10n/app_localizations.dart';
import 'services/http_transport.dart';
import 'services/llm_service.dart';
import 'services/settings_store.dart';
import 'services/stt_service.dart';
import 'services/tts_service.dart';
import 'state/chat_controller.dart';
import 'ui/chat_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settingsStore = await SettingsStore.create();
  final transport = HttpTransport();
  final player = FlutterPcmAudioPlayer();
  final controller = ChatController(
    settingsStore: settingsStore,
    sttService: SttService(transport),
    llmService: LlmService(transport),
    ttsService: TtsService(transport),
    audioSession: NativeAudioSessionConfigurator(),
    audioCapture: RecordAudioCapture(),
    pcmPlayer: player,
    handsFreeService: defaultTargetPlatform == TargetPlatform.android
        ? AndroidHandsFree(await AudioSession.instance)
        : null,
  );
  await controller.initialize();
  runApp(HomeChatApp(controller: controller));
}

class HomeChatApp extends StatelessWidget {
  const HomeChatApp({super.key, required this.controller});

  final ChatController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        return MaterialApp(
          title: 'HomeChat',
          debugShowCheckedModeBanner: false,
          locale: controller.settings.resolvedLocale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          theme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF2563EB),
              brightness: Brightness.light,
            ),
          ),
          darkTheme: ThemeData(
            useMaterial3: true,
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF2563EB),
              brightness: Brightness.dark,
            ),
          ),
          home: ChatScreen(controller: controller),
        );
      },
    );
  }
}
