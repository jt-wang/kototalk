import ActivityKit
import AVFoundation
import CallKit
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let bridge = CallTranslateBridge()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    bridge.configure(binaryMessenger: engineBridge.applicationRegistrar.messenger())
  }
}

private final class StreamBox: NSObject, FlutterStreamHandler {
  var sink: FlutterEventSink?
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    return nil
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }
}

private final class CallTranslateBridge: NSObject, CXProviderDelegate {
  private let stateStream = StreamBox()
  private let audioStream = StreamBox()
  private var engine: AVAudioEngine?
  private var playerNode: AVAudioPlayerNode?
  private var playFormat48k: AVAudioFormat?
  private var farPlayerNode: AVAudioPlayerNode?
  private var playFormat16k: AVAudioFormat?
  private var pcmBuffer = Data()
  private var isSession = false
  private var statusTimer: Timer?
  private let audioQueue = DispatchQueue(label: "dev.kototalk.app.audio")
  private var lastLiveActivityUpdate = Date.distantPast
  private var currentLiveActivityId: String?
  private lazy var callKitProvider: CXProvider = {
    let cfg = CXProviderConfiguration()
    cfg.supportsVideo = false
    cfg.maximumCallGroups = 1
    cfg.maximumCallsPerCallGroup = 1
    cfg.supportedHandleTypes = [.generic]
    let p = CXProvider(configuration: cfg)
    p.setDelegate(self, queue: .main)
    return p
  }()
  private let callKitController = CXCallController()
  private var activeCallUuid: UUID?

  func configure(binaryMessenger: FlutterBinaryMessenger) {
    FlutterEventChannel(name: "dev.kototalk.app/state", binaryMessenger: binaryMessenger)
      .setStreamHandler(stateStream)
    FlutterEventChannel(name: "dev.kototalk.app/audio", binaryMessenger: binaryMessenger)
      .setStreamHandler(audioStream)
    FlutterMethodChannel(name: "dev.kototalk.app/native", binaryMessenger: binaryMessenger)
      .setMethodCallHandler { [weak self] call, result in
        self?.handle(call, result: result)
      }
  }

  private func stateMap() -> [String: Any] {
    let micGranted = AVAudioSession.sharedInstance().recordPermission == .granted
    return [
      "event": "state",
      "shizukuInstalled": true,
      "shizukuRunning": true,
      "shizukuGranted": true,
      "shizukuReady": true,
      "notifications": true,
      "mic": micGranted,
      "overlay": true,
      "session": isSession,
      "workProfile": false,
    ]
  }

  private func emitState() {
    let map = stateMap()
    DispatchQueue.main.async { [weak self] in self?.stateStream.sink?(map) }
  }

  private func emitEvent(_ payload: [String: Any]) {
    DispatchQueue.main.async { [weak self] in self?.stateStream.sink?(payload) }
  }

  private func currentOutputRoute() -> (code: String, product: String) {
    guard let out = AVAudioSession.sharedInstance().currentRoute.outputs.first else {
      return ("builtin_speaker", "扬声器")
    }
    switch out.portType {
    case .bluetoothA2DP: return ("bluetooth_a2dp", out.portName)
    case .bluetoothHFP, .bluetoothLE: return ("bluetooth_sco", out.portName)
    case .headphones: return ("wired_headphones", out.portName)
    case .usbAudio: return ("usb_headset", out.portName)
    case .builtInReceiver: return ("builtin_earpiece", out.portName)
    default: return ("builtin_speaker", out.portName)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "state":
      result(stateMap())
    case "start":
      startCall(result: result)
    case "stop":
      let reason = (call.arguments as? [String: Any])?["reason"] as? String ?? "用户停止"
      stopCall(reason: reason)
      result(nil)
    case "speak", "listen":
      if let typed = call.arguments as? FlutterStandardTypedData {
        schedulePcm48k(typed.data)
      }
      result(nil)
    case "playFar":
      if let typed = call.arguments as? FlutterStandardTypedData {
        scheduleFarPcm16k(typed.data)
      }
      result(nil)
    case "callKitStart":
      let peer = (call.arguments as? [String: Any])?["name"] as? String ?? "KotoTalk 网关"
      startCallKit(peerName: peer)
      result(nil)
    case "callKitEnd":
      endCallKit()
      result(nil)
    case "captions":
      if let args = call.arguments as? [String: Any] {
        updateLiveActivity(args: args)
      }
      result(nil)
    case "hideCaptions":
      endLiveActivity()
      result(nil)
    case "inject", "monitorVolume",
         "openShizuku", "requestShizukuPermission", "requestNotifications",
         "style", "preview":
      result(nil)
    case "setApps":
      result(nil)
    case "requestMic":
      AVAudioSession.sharedInstance().requestRecordPermission { [weak self] _ in
        self?.emitState()
        DispatchQueue.main.async { result(nil) }
      }
    case "openAppSettings", "openOverlaySettings":
      if let url = URL(string: UIApplication.openSettingsURLString) {
        DispatchQueue.main.async { UIApplication.shared.open(url) }
      }
      result(nil)
    case "copy":
      if let text = call.arguments as? String {
        UIPasteboard.general.string = text
      }
      result(nil)
    case "share":
      if let args = call.arguments as? [String: Any],
         let text = args["text"] as? String {
        presentShare(items: [text], subject: args["subject"] as? String)
      }
      result(nil)
    case "shareFiles":
      if let args = call.arguments as? [String: Any],
         let paths = args["paths"] as? [String] {
        let urls = paths.map { URL(fileURLWithPath: $0) }
        presentShare(items: urls, subject: args["subject"] as? String)
      }
      result(nil)
    case "openUrl":
      guard let args = call.arguments as? [String: Any],
            let raw = args["url"] as? String,
            let url = URL(string: raw) else {
        result(false)
        return
      }
      DispatchQueue.main.async {
        UIApplication.shared.open(url, options: [:]) { ok in
          result(ok)
        }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startCall(result: @escaping FlutterResult) {
    let session = AVAudioSession.sharedInstance()
    switch session.recordPermission {
    case .denied:
      result("没有麦克风权限，请在系统设置中允许访问麦克风")
      return
    case .undetermined:
      session.requestRecordPermission { [weak self] granted in
        DispatchQueue.main.async {
          if granted {
            self?.beginAudioEngine(result: result)
          } else {
            self?.emitState()
            result("未授予麦克风权限")
          }
        }
      }
      return
    case .granted:
      beginAudioEngine(result: result)
    @unknown default:
      beginAudioEngine(result: result)
    }
  }

  private func beginAudioEngine(result: @escaping FlutterResult) {
    stopCall(reason: nil)
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(
        .playAndRecord,
        mode: .voiceChat,
        options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP]
      )
      try session.setActive(true)

      let audioEngine = AVAudioEngine()
      let pNode = AVAudioPlayerNode()
      let fNode = AVAudioPlayerNode()
      audioEngine.attach(pNode)
      audioEngine.attach(fNode)
      guard let pFmt = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 48000,
        channels: 1,
        interleaved: false
      ), let fFmt = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16000,
        channels: 1,
        interleaved: false
      ) else {
        result("无法初始化语音播报格式")
        return
      }
      audioEngine.connect(pNode, to: audioEngine.mainMixerNode, format: pFmt)
      audioEngine.connect(fNode, to: audioEngine.mainMixerNode, format: fFmt)

      let input = audioEngine.inputNode
      let inFormat = input.outputFormat(forBus: 0)
      guard let outFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
      ), let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
        result("无法初始化 16 kHz 麦克风格式")
        return
      }

      pcmBuffer.removeAll(keepingCapacity: true)
      input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
        guard let self else { return }
        let ratio = 16000.0 / max(1.0, inFormat.sampleRate)
        let cap = AVAudioFrameCount(max(1, Int(Double(buffer.frameLength) * ratio) + 32))
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var consumed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
          if consumed {
            status.pointee = .noDataNow
            return nil
          }
          consumed = true
          status.pointee = .haveData
          return buffer
        }
        guard err == nil, out.frameLength > 0, let ch = out.int16ChannelData else { return }
        let chunk = Data(bytes: ch[0], count: Int(out.frameLength) * 2)
        self.audioQueue.async {
          self.pcmBuffer.append(chunk)
          let blockBytes = 3200
          let silence = Data(count: blockBytes)
          while self.pcmBuffer.count >= blockBytes {
            let mic = Data(self.pcmBuffer.prefix(blockBytes))
            self.pcmBuffer.removeFirst(blockBytes)
            var combined = Data(capacity: blockBytes * 2)
            combined.append(mic)
            combined.append(silence)
            DispatchQueue.main.async {
              self.audioStream.sink?(FlutterStandardTypedData(bytes: combined))
            }
          }
        }
      }

      audioEngine.prepare()
      try audioEngine.start()
      pNode.play()
      fNode.play()

      engine = audioEngine
      playerNode = pNode
      playFormat48k = pFmt
      farPlayerNode = fNode
      playFormat16k = fFmt
      isSession = true

      emitState()
      emitEvent(["event": "started"])
      startLiveActivity(modeTitle: "实时翻译")
      emitStatusSnapshot()
      statusTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
        self?.emitStatusSnapshot()
      }
      result(nil)
    } catch {
      result("启动 iPhone 麦克风翻译失败：\(error.localizedDescription)")
    }
  }

  private func emitStatusSnapshot() {
    guard isSession else { return }
    let out = currentOutputRoute()
    let snapshot: [String: Any] = [
      "running": true,
      "mic": ["comm": out.code, "commProduct": out.product],
      "far": ["ok": true],
      "recordings": [] as [[String: Any]],
    ]
    if let jsonData = try? JSONSerialization.data(withJSONObject: snapshot),
       let jsonStr = String(data: jsonData, encoding: .utf8) {
      emitEvent(["event": "status", "json": jsonStr])
    }
  }

  private func schedulePcm48k(_ data: Data) {
    guard data.count >= 2, let node = playerNode, let fmt = playFormat48k else { return }
    let frames = AVAudioFrameCount(data.count / 2)
    guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames),
          let dst = buf.floatChannelData?[0] else { return }
    buf.frameLength = frames
    data.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      for i in 0..<Int(frames) {
        dst[i] = Float(samples[i]) / 32768.0
      }
    }
    if !node.isPlaying { node.play() }
    node.scheduleBuffer(buf, completionHandler: nil)
  }

  private func scheduleFarPcm16k(_ data: Data) {
    guard data.count >= 2, let node = farPlayerNode, let fmt = playFormat16k else { return }
    let frames = AVAudioFrameCount(data.count / 2)
    guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames),
          let dst = buf.floatChannelData?[0] else { return }
    buf.frameLength = frames
    data.withUnsafeBytes { raw in
      let samples = raw.bindMemory(to: Int16.self)
      for i in 0..<Int(frames) {
        dst[i] = Float(samples[i]) / 32768.0
      }
    }
    if !node.isPlaying { node.play() }
    node.scheduleBuffer(buf, completionHandler: nil)
  }

  private func startCallKit(peerName: String) {
    endCallKit()
    let uuid = UUID()
    activeCallUuid = uuid
    let handle = CXHandle(type: .generic, value: peerName)
    let action = CXStartCallAction(call: uuid, handle: handle)
    action.isVideo = false
    let tx = CXTransaction(action: action)
    callKitController.request(tx) { [weak self] err in
      if err == nil {
        self?.callKitProvider.reportOutgoingCall(with: uuid, startedConnectingAt: Date())
        self?.callKitProvider.reportOutgoingCall(with: uuid, connectedAt: Date())
      }
    }
  }

  private func endCallKit() {
    guard let uuid = activeCallUuid else { return }
    activeCallUuid = nil
    let action = CXEndCallAction(call: uuid)
    callKitController.request(CXTransaction(action: action)) { _ in }
  }

  func providerDidReset(_ provider: CXProvider) {
    activeCallUuid = nil
  }

  func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
    action.fulfill()
  }

  func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
    activeCallUuid = nil
    stopCall(reason: "已在 CallKit 挂断")
    action.fulfill()
  }

  private func stopCall(reason: String?) {
    statusTimer?.invalidate()
    statusTimer = nil
    playerNode?.stop()
    farPlayerNode?.stop()
    if let eng = engine {
      eng.inputNode.removeTap(onBus: 0)
      eng.stop()
    }
    playerNode = nil
    farPlayerNode = nil
    engine = nil
    playFormat48k = nil
    playFormat16k = nil
    audioQueue.async { self.pcmBuffer.removeAll(keepingCapacity: false) }
    let wasActive = isSession
    isSession = false
    endCallKit()
    endLiveActivity()
    if wasActive {
      if let reason {
        emitEvent(["event": "ended", "reason": reason])
      }
      emitState()
    }
  }

  private func presentShare(items: [Any], subject: String?) {
    DispatchQueue.main.async {
      guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
            let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
        return
      }
      let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
      if let subject { vc.setValue(subject, forKey: "subject") }
      if let pop = vc.popoverPresentationController {
        pop.sourceView = root.view
        pop.sourceRect = CGRect(x: root.view.bounds.midX, y: root.view.bounds.midY, width: 1, height: 1)
      }
      var top = root
      while let presented = top.presentedViewController { top = presented }
      top.present(vc, animated: true)
    }
  }

  // MARK: - iOS Live Activity & Dynamic Island

  private func startLiveActivity(modeTitle: String) {
    if #available(iOS 16.2, *) {
      guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
      endLiveActivity()
      let attrs = KotoTalkActivityAttributes(startedAt: Date())
      let initial = KotoTalkActivityAttributes.ContentState(
        modeTitle: modeTitle,
        originalLine: "",
        translatedLine: "",
        statusText: "正在收听…"
      )
      do {
        let activity = try Activity<KotoTalkActivityAttributes>.request(
          attributes: attrs,
          content: .init(state: initial, staleDate: nil),
          pushType: nil
        )
        currentLiveActivityId = activity.id
        lastLiveActivityUpdate = Date.distantPast
      } catch {}
    }
  }

  private func updateLiveActivity(args: [String: Any]) {
    if #available(iOS 16.2, *) {
      guard let activeId = currentLiveActivityId,
            let activity = Activity<KotoTalkActivityAttributes>.activities.first(where: { $0.id == activeId }) else {
        return
      }
      let now = Date()
      let lines = args["lines"] as? [[String: Any]] ?? []
      let last = lines.last
      let isDraft = (last?["draft"] as? Bool) == true
      if isDraft && now.timeIntervalSince(lastLiveActivityUpdate) < 0.75 {
        return
      }
      lastLiveActivityUpdate = now
      let title = (args["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
      let original = (last?["original"] as? String) ?? ""
      let translated = (last?["translation"] as? String) ?? ((args["text"] as? String) ?? "")
      let state = KotoTalkActivityAttributes.ContentState(
        modeTitle: (title?.isEmpty == false) ? title! : "实时翻译",
        originalLine: original,
        translatedLine: translated,
        statusText: "正在收听…"
      )
      Task {
        await activity.update(.init(state: state, staleDate: nil))
      }
    }
  }

  private func endLiveActivity() {
    if #available(iOS 16.2, *) {
      let activeId = currentLiveActivityId
      currentLiveActivityId = nil
      for activity in Activity<KotoTalkActivityAttributes>.activities {
        if activeId == nil || activity.id == activeId {
          Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
      }
    }
  }
}
