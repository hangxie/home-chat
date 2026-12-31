import AVFoundation
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VoicePcmPlayerPlugin") {
      VoicePcmPlayerPlugin.register(with: registrar)
    }
  }
}

/// Low-latency streaming 16-bit LE mono PCM player backed by AVAudioEngine.
///
/// Intentionally preserves the AVAudioSession category/options configured by
/// `audio_session` (.playAndRecord + .voiceChat + .defaultToSpeaker) so iOS
/// hardware AEC and loudspeaker routing stay intact.
final class VoicePcmPlayerPlugin: NSObject, FlutterPlugin {
  private let channel: FlutterMethodChannel
  private let lock = NSLock()
  private var engine: AVAudioEngine?
  private var playerNode: AVAudioPlayerNode?
  private var format: AVAudioFormat?
  private var pendingBuffers = 0
  private var generation = 0

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "com.xiehang.home_chat/pcm_player",
      binaryMessenger: registrar.messenger()
    )
    let instance = VoicePcmPlayerPlugin(channel: channel)
    registrar.addMethodCallDelegate(instance, channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "setup":
      let args = call.arguments as? [String: Any]
      let sampleRate = (args?["sample_rate"] as? Int) ?? 24000
      let channels = (args?["num_channels"] as? Int) ?? 1
      do {
        try setup(sampleRate: sampleRate, channels: channels)
        result(true)
      } catch {
        result(FlutterError(code: "AUDIO_ERROR", message: error.localizedDescription, details: nil))
      }

    case "feed":
      guard let args = call.arguments as? [String: Any],
            let typed = args["buffer"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "BAD_ARGS", message: "Missing PCM buffer", details: nil))
        return
      }
      do {
        try feed(data: typed.data)
        result(true)
      } catch {
        result(FlutterError(code: "AUDIO_ERROR", message: error.localizedDescription, details: nil))
      }

    case "release":
      releaseEngine()
      result(true)

    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func setup(sampleRate: Int, channels: Int) throws {
    releaseEngine()

    guard let audioFormat = AVAudioFormat(
      commonFormat: .pcmFormatFloat32,
      sampleRate: Double(sampleRate),
      channels: AVAudioChannelCount(channels),
      interleaved: false
    ) else {
      throw NSError(domain: "VoicePcmPlayer", code: -1, userInfo: [
        NSLocalizedDescriptionKey: "Invalid audio format",
      ])
    }

    let audioEngine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    audioEngine.attach(node)
    audioEngine.connect(node, to: audioEngine.mainMixerNode, format: audioFormat)
    audioEngine.prepare()
    try audioEngine.start()
    node.play()

    lock.lock()
    self.engine = audioEngine
    self.playerNode = node
    self.format = audioFormat
    self.pendingBuffers = 0
    lock.unlock()
  }

  private func feed(data: Data) throws {
    lock.lock()
    guard let audioEngine = self.engine,
          let node = self.playerNode,
          let audioFormat = self.format else {
      lock.unlock()
      throw NSError(domain: "VoicePcmPlayer", code: -2, userInfo: [
        NSLocalizedDescriptionKey: "setup must be called before feed",
      ])
    }
    let currentGen = self.generation
    lock.unlock()

    let channels = Int(audioFormat.channelCount)
    let frameCount = data.count / (2 * channels)
    guard frameCount > 0 else { return }

    guard let buffer = AVAudioPCMBuffer(
      pcmFormat: audioFormat,
      frameCapacity: AVAudioFrameCount(frameCount)
    ) else {
      return
    }
    buffer.frameLength = AVAudioFrameCount(frameCount)

    data.withUnsafeBytes { rawBuf in
      let int16Ptr = rawBuf.bindMemory(to: Int16.self)
      if let channelData = buffer.floatChannelData {
        for ch in 0..<channels {
          let dst = channelData[ch]
          for i in 0..<frameCount {
            let sample = Int16(littleEndian: int16Ptr[i * channels + ch])
            dst[i] = Float(sample) / 32768.0
          }
        }
      }
    }

    if !audioEngine.isRunning {
      try audioEngine.start()
    }
    if !node.isPlaying {
      node.play()
    }

    lock.lock()
    self.pendingBuffers += 1
    lock.unlock()

    node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
      guard let self = self else { return }
      self.lock.lock()
      let matches = (self.generation == currentGen)
      var drained = false
      if matches {
        self.pendingBuffers = max(0, self.pendingBuffers - 1)
        drained = (self.pendingBuffers == 0)
      }
      self.lock.unlock()
      if drained {
        DispatchQueue.main.async {
          self.channel.invokeMethod("onDrained", arguments: nil)
        }
      }
    }
  }

  private func releaseEngine() {
    lock.lock()
    generation += 1
    let node = playerNode
    let audioEngine = engine
    playerNode = nil
    engine = nil
    format = nil
    pendingBuffers = 0
    lock.unlock()

    node?.stop()
    audioEngine?.stop()
  }
}
