import AVFoundation
import Flutter
import UIKit

public final class KotoVoicePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private var eventSink: FlutterEventSink?
  private var recordEngine: AVAudioEngine?
  private var playEngine: AVAudioEngine?
  private var playerNode: AVAudioPlayerNode?
  private var pendingPlayResult: FlutterResult?
  private let queue = DispatchQueue(label: "dev.kototalk.voice.ios")

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = KotoVoicePlugin()
    let methods = FlutterMethodChannel(
      name: "dev.kototalk/voice",
      binaryMessenger: registrar.messenger()
    )
    let events = FlutterEventChannel(
      name: "dev.kototalk/voice/events",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(instance, channel: methods)
    events.setStreamHandler(instance)
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }

  private func emit(_ payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in
      self?.eventSink?(payload)
    }
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "checkRecord":
      startCheckRecord(result: result)
    case "checkStop":
      stopCheckRecord(emitRecorded: true)
      result(nil)
    case "checkPlay":
      guard let args = call.arguments as? [String: Any],
            let typed = args["pcm"] as? FlutterStandardTypedData,
            let rate = args["rate"] as? Int, rate > 0 else {
        result(["played": false, "reason": "无效的音频数据"])
        return
      }
      playPcm(typed.data, sampleRate: Double(rate), result: result)
    case "checkPlayStop":
      stopCheckPlay(played: false, reason: "已停止")
      result(nil)
    case "localStatus":
      result([
        "system": ["supported": false, "installed": false, "reason": "iOS 端请使用在线 Soniox 实时识别与翻译"],
        "translation": ["downloaded": [] as [String], "error": "iOS 端使用在线 Soniox"],
      ])
    case "localDownload":
      emit(["event": "localDownload", "state": "error", "message": "iOS 端请使用在线 Soniox"])
      result(nil)
    case "localDeleteModel":
      result(nil)
    case "localOpenSpeechSettings":
      if let url = URL(string: UIApplication.openSettingsURLString) {
        DispatchQueue.main.async { UIApplication.shared.open(url) }
      }
      result("settings")
    case "localStart":
      result("unsupported")
    case "localPcm", "localFinish", "localCancel":
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startCheckRecord(result: @escaping FlutterResult) {
    let session = AVAudioSession.sharedInstance()
    switch session.recordPermission {
    case .denied:
      result("没有麦克风权限，请在系统设置中允许访问麦克风")
      return
    case .undetermined:
      session.requestRecordPermission { [weak self] granted in
        DispatchQueue.main.async {
          if granted {
            self?.beginCheckEngine(result: result)
          } else {
            result("未授予麦克风权限")
          }
        }
      }
      return
    case .granted:
      beginCheckEngine(result: result)
    @unknown default:
      beginCheckEngine(result: result)
    }
  }

  private func beginCheckEngine(result: @escaping FlutterResult) {
    stopCheckRecord(emitRecorded: false)
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playAndRecord,
        mode: .voiceChat,
        options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
      )
      try session.setActive(true)

      let engine = AVAudioEngine()
      let input = engine.inputNode
      let inFormat = input.outputFormat(forBus: 0)
      guard let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
      ) else {
        result("无法创建 16 kHz 录音格式")
        return
      }
      guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
        result("无法初始化音频采样率转换器")
        return
      }

      input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
        guard let self else { return }
        let ratio = 16000.0 / max(1.0, inFormat.sampleRate)
        let outFrames = AVAudioFrameCount(max(1, Int(Double(buffer.frameLength) * ratio) + 32))
        guard let converted = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outFrames) else {
          return
        }
        var consumed = false
        var convError: NSError?
        converter.convert(to: converted, error: &convError) { _, outStatus in
          if consumed {
            outStatus.pointee = .noDataNow
            return nil
          }
          consumed = true
          outStatus.pointee = .haveData
          return buffer
        }
        if convError == nil, converted.frameLength > 0, let ptr = converted.int16ChannelData {
          let byteCount = Int(converted.frameLength) * 2
          let data = Data(bytes: ptr[0], count: byteCount)
          self.emit([
            "event": "check",
            "state": "audio",
            "pcm": FlutterStandardTypedData(bytes: data),
          ])
        }
      }
      engine.prepare()
      try engine.start()
      recordEngine = engine
      result(nil)
    } catch {
      result("启动麦克风失败：\(error.localizedDescription)")
    }
  }

  private func stopCheckRecord(emitRecorded: Bool) {
    if let engine = recordEngine {
      engine.inputNode.removeTap(onBus: 0)
      engine.stop()
      recordEngine = nil
      if emitRecorded {
        emit(["event": "check", "state": "recorded"])
      }
    }
  }

  private func currentOutputRoute() -> (code: String, product: String) {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    guard let out = outputs.first else {
      return ("builtin_speaker", "扬声器")
    }
    switch out.portType {
    case .bluetoothA2DP:
      return ("bluetooth_a2dp", out.portName)
    case .bluetoothHFP, .bluetoothLE:
      return ("bluetooth_sco", out.portName)
    case .headphones:
      return ("wired_headphones", out.portName)
    case .usbAudio:
      return ("usb_headset", out.portName)
    case .builtInReceiver:
      return ("builtin_earpiece", out.portName)
    default:
      return ("builtin_speaker", out.portName)
    }
  }

  private func playPcm(_ data: Data, sampleRate: Double, result: @escaping FlutterResult) {
    stopCheckPlay(played: false, reason: "被新播放打断")
    guard data.count >= 2 else {
      result(["played": false, "reason": "音频为空"])
      return
    }
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playAndRecord,
        mode: .default,
        options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
      )
      try session.setActive(true)

      let engine = AVAudioEngine()
      let node = AVAudioPlayerNode()
      engine.attach(node)

      guard let srcFmt = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: true
      ),
      let playFmt = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: sampleRate,
        channels: 1,
        interleaved: false
      ) else {
        result(["played": false, "reason": "无法创建播放格式"])
        return
      }

      let frames = AVAudioFrameCount(data.count / 2)
      guard let floatBuf = AVAudioPCMBuffer(pcmFormat: playFmt, frameCapacity: frames),
            let dst = floatBuf.floatChannelData?[0] else {
        result(["played": false, "reason": "无法分配播放缓冲"])
        return
      }
      floatBuf.frameLength = frames
      data.withUnsafeBytes { raw in
        let samples = raw.bindMemory(to: Int16.self)
        for i in 0..<Int(frames) {
          dst[i] = Float(samples[i]) / 32768.0
        }
      }

      _ = srcFmt
      engine.connect(node, to: engine.mainMixerNode, format: playFmt)
      engine.prepare()
      try engine.start()

      playEngine = engine
      playerNode = node
      pendingPlayResult = result

      let route = currentOutputRoute()
      node.scheduleBuffer(floatBuf, at: nil, options: []) { [weak self] in
        DispatchQueue.main.async {
          guard let self, let cb = self.pendingPlayResult else { return }
          self.pendingPlayResult = nil
          self.playEngine?.stop()
          self.playEngine = nil
          self.playerNode = nil
          cb([
            "played": true,
            "device": route.code,
            "product": route.product,
            "reason": "",
          ])
        }
      }
      node.play()
    } catch {
      result(["played": false, "reason": error.localizedDescription])
    }
  }

  private func stopCheckPlay(played: Bool, reason: String) {
    playerNode?.stop()
    playEngine?.stop()
    playerNode = nil
    playEngine = nil
    if let cb = pendingPlayResult {
      pendingPlayResult = nil
      let route = currentOutputRoute()
      cb([
        "played": played,
        "device": route.code,
        "product": route.product,
        "reason": reason,
      ])
    }
  }
}
