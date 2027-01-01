#if os(iOS)
import Flutter
import UIKit
import UniformTypeIdentifiers
#else
import FlutterMacOS
import AppKit
import Vision
#endif
import Foundation
import Darwin
import Security
import LocalAuthentication
import AVFoundation

public class KotoSecureStorePlugin: NSObject, FlutterPlugin {
    private var scanner: QRScanner?
    public static func register(with registrar: FlutterPluginRegistrar) {
        #if os(iOS)
        let messenger = registrar.messenger()
        #else
        let messenger = registrar.messenger
        #endif
        let channel = FlutterMethodChannel(name: "koto_secure_store", binaryMessenger: messenger)
        registrar.addMethodCallDelegate(KotoSecureStorePlugin(), channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let options = call.arguments as? [String: Any]
        switch call.method {
        case "deviceModel":
            #if os(iOS)
            var info = utsname()
            guard uname(&info) == 0 else { result(nil); return }
            result(withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self) })
            #else
            var length = 0
            guard sysctlbyname("hw.model", nil, &length, nil, 0) == 0, length > 0 else { result(nil); return }
            var model = [CChar](repeating: 0, count: length)
            guard sysctlbyname("hw.model", &model, &length, nil, 0) == 0 else { result(nil); return }
            result(String(cString: model))
            #endif
            return
        case "confirmOwner":
            guard let reason = options?["reason"] as? String, !reason.isEmpty else {
                result(FlutterError(code: "bad_arguments", message: "Missing reason", details: nil)); return
            }
            LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, error in
                DispatchQueue.main.async {
                    if ok { result(true); return }
                    let code = (error as? LAError)?.code
                    if code == .userCancel || code == .systemCancel || code == .appCancel { result(false); return }
                    result(FlutterError(code: code == .passcodeNotSet ? "not_secure" : "auth_failed",
                                        message: error?.localizedDescription, details: nil))
                }
            }
            return
        case "copySensitive":
            guard let text = options?["text"] as? String else {
                result(FlutterError(code: "bad_arguments", message: "Missing text", details: nil)); return
            }
            let delay = TimeInterval(options?["clearAfterSeconds"] as? Int ?? 60)
            #if os(iOS)
            let type: String
            if #available(iOS 14, *) { type = UTType.utf8PlainText.identifier } else { type = "public.utf8-plain-text" }
            UIPasteboard.general.setItems([[type: text]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(delay)])
            #else
            let board = NSPasteboard.general
            let item = NSPasteboardItem()
            board.clearContents()
            guard item.setString(text, forType: .string),
                  item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
                  item.setData(Data(), forType: .init("org.nspasteboard.TransientType")), board.writeObjects([item]) else {
                result(FlutterError(code: "copy_failed", message: nil, details: nil)); return
            }
            let count = board.changeCount
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { if board.changeCount == count { board.clearContents() } }
            #endif
            result(nil); return
        case "setSecureScreen": result(nil); return
        case "openAppSettings":
            #if os(iOS)
            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) { ok in
                result(ok ? nil : FlutterError(code: "settings_failed", message: nil, details: nil))
            }
            #else
            let ok = NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
            result(ok ? nil : FlutterError(code: "settings_failed", message: nil, details: nil))
            #endif
            return
        case "scanQrCode": scan(result); return
        default: break
        }
        guard let args = call.arguments as? [String: Any], let key = args["key"] as? String else {
            result(FlutterError(code: "bad_arguments", message: "Missing key", details: nil))
            return
        }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.kototalk.secure_store",
            kSecAttrAccount as String: key,
        ]
        var status: OSStatus
        switch call.method {
        case "read":
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecItemNotFound { result(nil); return }
            if status == errSecSuccess {
                if let data = item as? Data, let value = String(data: data, encoding: .utf8) {
                    result(value); return
                }
                status = errSecDecode
            }
            if status == errSecDecode {
                result(FlutterError(code: "secret_unreadable", message: "Cannot decode keychain item", details: nil))
                return
            }
        case "write":
            guard let value = args["value"] as? String else {
                result(FlutterError(code: "bad_arguments", message: "Missing value", details: nil))
                return
            }
            let attributes: [String: Any] = [
                kSecValueData as String: Data(value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                query.merge(attributes) { _, new in new }
                status = SecItemAdd(query as CFDictionary, nil)
            }
        case "delete":
            status = SecItemDelete(query as CFDictionary)
            if status == errSecItemNotFound { result(nil); return }
        default:
            result(FlutterMethodNotImplemented); return
        }
        if status == errSecSuccess {
            result(nil)
        } else {
            result(FlutterError(code: "keychain_error", message: "Keychain status \(status)", details: nil))
        }
    }

    private func scan(_ result: @escaping FlutterResult) {
        guard scanner == nil else { result(FlutterError(code: "camera_busy", message: nil, details: nil)); return }
        #if os(iOS)
        let scanner = QRScanner()
        #else
        let scanner = QRScanner(window: nil)
        #endif
        self.scanner = scanner
        scanner.completion = { value in self.scanner = nil; result(value) }
        func authorized(_ allowed: Bool) {
            guard allowed else { scanner.finish(FlutterError(code: "camera_denied", message: nil, details: nil)); return }
            guard let device = AVCaptureDevice.default(for: .video) else { scanner.finish(cameraUnavailable()); return }
            scanner.present(device)
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: authorized(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: .video) { allowed in DispatchQueue.main.async { authorized(allowed) } }
        default: authorized(false)
        }
    }
}

private func cameraUnavailable() -> FlutterError {
    FlutterError(code: "camera_unavailable", message: nil, details: nil)
}

#if os(iOS)
private typealias ScannerHost = UIViewController
#else
private typealias ScannerHost = NSWindowController
#endif

private final class QRScanner: ScannerHost {
    var completion: ((Any?) -> Void)?
    let session = AVCaptureSession()
    let queue = DispatchQueue(label: "koto.camera")
    lazy var preview = AVCaptureVideoPreviewLayer(session: session)
    #if !os(iOS)
    var lastFrame = -Double.infinity
    #endif

    func present(_ device: AVCaptureDevice) {
        preview.videoGravity = .resizeAspectFill
        #if os(iOS)
        guard var host = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?.windows.first(where: { $0.isKeyWindow })?.rootViewController
        else { finish(cameraUnavailable()); return }
        while let presented = host.presentedViewController { host = presented }
        modalPresentationStyle = .fullScreen
        view.backgroundColor = .black
        view.layer.addSublayer(preview)
        let title = UILabel(); title.text = "对准另一台设备上的二维码"; title.textColor = .white
        let cancel = UIButton(type: .system); cancel.setTitle("取消", for: .normal); cancel.tintColor = .white
        cancel.addTarget(self, action: #selector(cancelScan), for: .touchUpInside)
        let bar = UIStackView(arrangedSubviews: [title, cancel]); bar.distribution = .equalSpacing
        bar.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(bar)
        NSLayoutConstraint.activate([bar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16)])
        host.present(self, animated: true) { self.start(device) }
        #else
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 400),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window = win
        win.isReleasedWhenClosed = false
        win.delegate = self
        guard let view = win.contentView else { finish(cameraUnavailable()); return }
        win.title = "对准另一台设备上的二维码"
        view.wantsLayer = true; preview.frame = view.bounds; view.layer?.addSublayer(preview)
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelScan)); view.addSubview(cancel)
        cancel.sizeToFit(); cancel.frame.origin = NSPoint(x: 16, y: 12)
        win.center(); showWindow(nil); start(device)
        #endif
    }

    private func start(_ device: AVCaptureDevice) {
        queue.async {
            guard let input = try? AVCaptureDeviceInput(device: device), self.session.canAddInput(input) else {
                DispatchQueue.main.async { self.finish(cameraUnavailable()) }; return
            }
            self.session.addInput(input)
            #if os(iOS)
            let output = AVCaptureMetadataOutput()
            #else
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            #endif
            guard self.session.canAddOutput(output) else { DispatchQueue.main.async { self.finish(cameraUnavailable()) }; return }
            self.session.addOutput(output)
            #if os(iOS)
            guard output.availableMetadataObjectTypes.contains(.qr) else { DispatchQueue.main.async { self.finish(cameraUnavailable()) }; return }
            output.metadataObjectTypes = [.qr]; output.setMetadataObjectsDelegate(self, queue: self.queue)
            #else
            output.setSampleBufferDelegate(self, queue: self.queue)
            #endif
            self.session.startRunning()
            if !self.session.isRunning { DispatchQueue.main.async { self.finish(cameraUnavailable()) } }
        }
    }

    @objc private func cancelScan() { finish(nil) }
    func finish(_ value: Any?) {
        guard let done = completion else { return }; completion = nil
        queue.async { self.session.stopRunning() }
        #if os(iOS)
        if presentingViewController != nil { dismiss(animated: true) { done(value) } } else { done(value) }
        #else
        if isWindowLoaded { window?.delegate = nil; close() }; done(value)
        #endif
    }
    #if os(iOS)
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); preview.frame = view.bounds }
    #endif
}

#if os(iOS)
extension QRScanner: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        if let value = objects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first {
            DispatchQueue.main.async { self.finish(value) }
        }
    }
}
#else
extension QRScanner: NSWindowDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(nil); return false }
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastFrame >= 0.2, let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }; lastFrame = now
        let request = VNDetectBarcodesRequest(); request.symbologies = [.qr]
        do { try VNImageRequestHandler(cvPixelBuffer: image, options: [:]).perform([request]) }
        catch { DispatchQueue.main.async { self.finish(cameraUnavailable()) }; return }
        if let value = (request.results as? [VNBarcodeObservation])?.first?.payloadStringValue {
            DispatchQueue.main.async { self.finish(value) }
        }
    }
}
#endif
