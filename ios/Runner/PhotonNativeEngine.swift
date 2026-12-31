import AVFoundation
import Flutter
import Foundation
import Metal
import Photos
import UIKit
import UniformTypeIdentifiers
import Vision

/// 13 项 Color Recipes + LUT 参数，与 Dart 侧逐字段对应（20 个 Float = 80 字节）
struct PhotonUniforms {
    var exposure: Float = 0
    var contrast: Float = 0
    var highlights: Float = 0
    var shadows: Float = 0
    var saturation: Float = 0
    var temperature: Float = 0
    var tint: Float = 0
    var vignette: Float = 0
    var grain: Float = 0
    var fade: Float = 0
    var bleachBypass: Float = 0
    var bloom: Float = 0
    var sharpen: Float = 0
    var lutStrength: Float = 0.85
    var lutSize: Float = 33
    var lutEnabled: Float = 0
    var mirror: Float = 0
    var time: Float = 0
    var width: Float = 0
    var height: Float = 0
}

/// 原生相机 + Metal GPU 显影引擎：实时预览与成片共用同一套 shader
final class PhotonNativeEngine: NSObject, FlutterTexture,
    AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate,
    AVCaptureFileOutputRecordingDelegate, UIDocumentPickerDelegate {

    private let channel: FlutterMethodChannel
    private let textures: FlutterTextureRegistry
    private var textureId: Int64 = -1

    /// 变焦上限：与 Doka 风格一致，最大 2.5x（不随设备最大数码变焦放开）
    static let zoomCap: Float = 2.5

    /// 构图分析开关（uniformLock 保护）与节流时间戳（仅 videoQueue 访问）
    private var compositionEnabled = false
    private var lastAnalysisTime: CFAbsoluteTime = 0

    /// 联网识别返回的主体（Dart 侧定期请求云端视觉模型后写入；超时自动失效回退本地算法）
    private struct OnlineSubject {
        var cx: Float
        var cy: Float
        var bw: Float
        var bh: Float
        var label: String
        var tip: String
        var ts: CFAbsoluteTime
    }
    private let onlineLock = NSLock()
    private var onlineSubject: OnlineSubject?
    /// 联网结果有效期（秒）：超过即视为过期，自动用本地算法兜底
    private static let onlineFreshSeconds: CFAbsoluteTime = 6.0

    // MARK: - 本地主体跟踪状态（仅 videoQueue 访问）

    private enum SubjectKind: String {
        case face, person, object
    }

    private struct TrackedBox {
        var cx: Float
        var cy: Float
        var bw: Float
        var bh: Float
        var kind: String
        var label: String
        var ts: CFAbsoluteTime
    }

    private struct VisionSubject {
        var cx: Float
        var cy: Float
        var bw: Float
        var bh: Float
        var kind: SubjectKind
        var label: String
    }

    private var trackedBox: TrackedBox?
    private var candidateBox: TrackedBox?
    private var onlineSmoothBox: TrackedBox?
    private var anchorX: Float = 0.5
    private var anchorY: Float = 0.5
    private var hasAnchor = false

    // Metal 资源全部可空：初始化失败不崩溃，只在 start 时向 Dart 报错
    private let metalDevice: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let renderPipeline: MTLRenderPipelineState?
    private let initError: String?
    private var cvCache: CVMetalTextureCache?

    /// 同时保护 uniforms 与 lutTexture 的读写，避免主线程与视频线程竞争
    private let uniformLock = NSLock()
    private var lutTexture: MTLTexture?
    private var uniforms = PhotonUniforms()

    private let session = AVCaptureSession()
    private var videoOutput: AVCaptureVideoDataOutput?
    private var photoOutput: AVCapturePhotoOutput?
    private var movieOutput: AVCaptureMovieFileOutput?
    private var currentInput: AVCaptureDeviceInput?
    private var currentDevice: AVCaptureDevice?
    private let videoQueue = DispatchQueue(label: "com.cununion.photon.video", qos: .userInteractive)

    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var latestBuffer: CVPixelBuffer?
    private let bufferLock = NSLock()
    private let ciContext = CIContext(options: nil)

    private var isFront = false
    private var burstRemaining = 0
    private var burstTag = "burst"
    private var motionTag = "motion"
    private var lutSize: Int = 33
    private var lutValues: [Float] = []
    private var running = false

    init(messenger: FlutterBinaryMessenger, textureRegistry: FlutterTextureRegistry) {
        self.channel = FlutterMethodChannel(name: "photon_camera/native", binaryMessenger: messenger)
        self.textures = textureRegistry

        var device: MTLDevice?
        var queue: MTLCommandQueue?
        var pipeline: MTLRenderPipelineState?
        var failure: String?

        if let dev = MTLCreateSystemDefaultDevice() {
            device = dev
            if let q = dev.makeCommandQueue() {
                queue = q
                do {
                    let lib = try dev.makeLibrary(source: kPhotonShaderSource, options: nil)
                    guard let vfn = lib.makeFunction(name: "photonVertex"),
                          let ffn = lib.makeFunction(name: "photonFragment") else {
                        throw NSError(domain: "PhotonMetal", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "着色器入口函数缺失"])
                    }
                    let desc = MTLRenderPipelineDescriptor()
                    desc.vertexFunction = vfn
                    desc.fragmentFunction = ffn
                    desc.colorAttachments[0].pixelFormat = .bgra8Unorm
                    pipeline = try dev.makeRenderPipelineState(descriptor: desc)
                } catch {
                    failure = "Metal 着色器编译失败：\(error.localizedDescription)"
                }
            } else {
                failure = "无法创建 Metal 命令队列"
            }
        } else {
            failure = "当前设备不支持 Metal"
        }

        self.metalDevice = device
        self.commandQueue = queue
        self.renderPipeline = pipeline
        self.initError = failure

        super.init()

        if let dev = device {
            CVMetalTextureCacheCreate(nil, nil, dev, nil, &cvCache)
        }
        self.textureId = textureRegistry.register(self)
        if failure == nil {
            let values = PhotonNativeEngine.identityLut(33)
            self.lutValues = values
            self.lutTexture = makeLutTexture(values, size: 33)
        }
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
    }

    deinit {
        if running { session.stopRunning() }
        textures.unregisterTexture(textureId)
    }

    // MARK: - FlutterTexture

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        bufferLock.lock()
        let buf = latestBuffer
        bufferLock.unlock()
        guard let b = buf else { return nil }
        return Unmanaged.passRetained(b)
    }

    // MARK: - MethodChannel

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        switch call.method {
        case "start":
            startCamera(result: result)
        case "stop":
            if running {
                session.stopRunning()
                running = false
            }
            result(nil)
        case "setRecipe":
            applyRecipe(args)
            result(nil)
        case "setLut":
            let name = args["name"] as? String ?? ""
            let strength = args["strength"] as? Double ?? 0.85
            applyBuiltinLut(name, strength: Float(strength))
            result(nil)
        case "clearLut":
            uniformLock.lock()
            uniforms.lutEnabled = 0
            uniformLock.unlock()
            result(nil)
        case "pickLutFile":
            pickLutFile(result: result)
        case "parseLutText":
            let text = args["text"] as? String ?? ""
            uniformLock.lock()
            let strength = uniforms.lutStrength
            uniformLock.unlock()
            let ok = applyCubeLut(text, strength: strength)
            result(ok)
        case "setZoom":
            let z = args["level"] as? Double ?? 1.0
            setZoom(Float(z))
            result(nil)
        case "setFocusPoint":
            let x = args["x"] as? Double ?? 0.5
            let y = args["y"] as? Double ?? 0.5
            focusAt(x: x, y: y)
            result(nil)
        case "switchCamera":
            switchCamera(result: result)
        case "setMirror":
            let mirror: Float = (args["enabled"] as? Bool ?? false) ? 1 : 0
            uniformLock.lock()
            uniforms.mirror = mirror
            uniformLock.unlock()
            result(nil)
        case "setComposition":
            let enabled = args["enabled"] as? Bool ?? false
            uniformLock.lock()
            compositionEnabled = enabled
            uniformLock.unlock()
            if !enabled {
                onlineLock.lock()
                onlineSubject = nil
                onlineLock.unlock()
            }
            videoQueue.async { [weak self] in
                self?.lastAnalysisTime = 0
                self?.resetTracking()
            }
            result(nil)
        case "setOnlineSubject":
            // 联网视觉模型返回的主体框（归一化显示坐标，原点左上）
            let x = (args["x"] as? NSNumber)?.floatValue ?? -1
            let y = (args["y"] as? NSNumber)?.floatValue ?? -1
            let w = (args["w"] as? NSNumber)?.floatValue ?? 0
            let h = (args["h"] as? NSNumber)?.floatValue ?? 0
            guard x >= 0, y >= 0, w >= 0.02, h >= 0.02, w <= 1.5, h <= 1.5 else { result(false); return }
            let sub = OnlineSubject(
                cx: min(max(x + w / 2, 0), 1),
                cy: min(max(y + h / 2, 0), 1),
                bw: w, bh: h,
                label: args["label"] as? String ?? "",
                tip: args["tip"] as? String ?? "",
                ts: CFAbsoluteTimeGetCurrent())
            onlineLock.lock()
            onlineSubject = sub
            onlineLock.unlock()
            result(true)
        case "clearOnlineSubject":
            onlineLock.lock()
            onlineSubject = nil
            onlineLock.unlock()
            result(nil)
        case "grabAnalysisFrame":
            grabAnalysisFrame(result: result)
        case "loadAiConfig":
            result(UserDefaults.standard.string(forKey: "photon.ai.config") ?? "")
        case "saveAiConfig":
            let json = args["json"] as? String ?? ""
            UserDefaults.standard.set(json, forKey: "photon.ai.config")
            result(nil)
        case "capture":
            let mode = args["mode"] as? String ?? "photo"
            capture(mode: mode, result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - 相机生命周期

    private func startCamera(result: @escaping FlutterResult) {
        if renderPipeline == nil || commandQueue == nil || cvCache == nil {
            result(FlutterError(code: "native_init", message: initError ?? "原生渲染初始化失败", details: nil))
            return
        }
        if running {
            result(["textureId": textureId, "maxZoom": cappedMaxZoom])
            return
        }
        requestPermissions {
            DispatchQueue.main.async {
                guard self.configureSession() else {
                    result(FlutterError(code: "no_camera",
                                        message: "未获得相机权限或未找到摄像头，请到 设置 > PhotonCamera 授权相机",
                                        details: nil))
                    return
                }
                self.session.startRunning()
                self.running = true
                result(["textureId": self.textureId, "maxZoom": self.cappedMaxZoom])
            }
        }
    }

    private func requestPermissions(_ done: @escaping () -> Void) {
        let group = DispatchGroup()
        group.enter()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            group.leave()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { _ in group.leave() }
        default:
            group.leave()
        }
        group.enter()
        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited:
            group.leave()
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in group.leave() }
        default:
            group.leave()
        }
        group.notify(queue: .main) { done() }
    }

    /// 配置采集会话；成功配置了摄像头输入返回 true
    private func configureSession() -> Bool {
        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080

        if let input = currentInput {
            session.removeInput(input)
            currentInput = nil
        }
        let pos: AVCaptureDevice.Position = isFront ? .front : .back
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        currentInput = input
        currentDevice = device

        if videoOutput == nil {
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.setSampleBufferDelegate(self, queue: videoQueue)
            out.alwaysDiscardsLateVideoFrames = true
            if session.canAddOutput(out) {
                session.addOutput(out)
                if let conn = out.connection(with: .video), conn.isVideoOrientationSupported {
                    conn.videoOrientation = .portrait
                }
                videoOutput = out
            }
        }
        if photoOutput == nil {
            let out = AVCapturePhotoOutput()
            out.isHighResolutionCaptureEnabled = true
            if session.canAddOutput(out) {
                session.addOutput(out)
                if let conn = out.connection(with: .video), conn.isVideoOrientationSupported {
                    conn.videoOrientation = .portrait
                }
                photoOutput = out
            }
        }
        if movieOutput == nil {
            let out = AVCaptureMovieFileOutput()
            if session.canAddOutput(out) {
                session.addOutput(out)
                if let conn = out.connection(with: .video), conn.isVideoOrientationSupported {
                    conn.videoOrientation = .portrait
                }
                movieOutput = out
            }
        }
        session.commitConfiguration()

        uniformLock.lock()
        uniforms.mirror = isFront ? 1 : 0
        uniformLock.unlock()
        return videoOutput != nil
    }

    private var cappedMaxZoom: Double {
        let m = currentDevice?.maxAvailableVideoZoomFactor ?? 2.0
        return Double(min(Float(m), PhotonNativeEngine.zoomCap))
    }

    private func switchCamera(result: @escaping FlutterResult) {
        isFront = !isFront
        let ok = configureSession()
        onlineLock.lock()
        onlineSubject = nil
        onlineLock.unlock()
        videoQueue.async { [weak self] in self?.resetTracking() }
        result(["front": isFront, "ok": ok, "maxZoom": cappedMaxZoom])
    }

    private func setZoom(_ level: Float) {
        guard let d = currentDevice else { return }
        do {
            try d.lockForConfiguration()
            let maxZoom = min(Float(d.maxAvailableVideoZoomFactor), PhotonNativeEngine.zoomCap)
            d.videoZoomFactor = CGFloat(max(1.0, min(level, maxZoom)))
            d.unlockForConfiguration()
        } catch {}
    }

    private func focusAt(x: Double, y: Double) {
        guard let d = currentDevice, d.isFocusPointOfInterestSupported else { return }
        let pt = CGPoint(x: x, y: y)
        do {
            try d.lockForConfiguration()
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = pt }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = pt }
            if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            d.unlockForConfiguration()
        } catch {}
    }

    // MARK: - Color Recipes

    private func applyRecipe(_ args: [String: Any]) {
        func f(_ key: String, _ fallback: Float = 0) -> Float {
            (args[key] as? NSNumber)?.floatValue ?? fallback
        }
        uniformLock.lock()
        uniforms.exposure = f("exposure")
        uniforms.contrast = f("contrast")
        uniforms.highlights = f("highlights")
        uniforms.shadows = f("shadows")
        uniforms.saturation = f("saturation")
        uniforms.temperature = f("temperature")
        uniforms.tint = f("tint")
        uniforms.vignette = f("vignette")
        uniforms.grain = f("grain")
        uniforms.fade = f("fade")
        uniforms.bleachBypass = f("bleachBypass")
        uniforms.bloom = f("bloom")
        uniforms.sharpen = f("sharpen")
        uniformLock.unlock()
    }

    // MARK: - 3D LUT（2D atlas + 三线性插值）

    private static func identityLut(_ n: Int) -> [Float] {
        var out = [Float](repeating: 0, count: n * n * n * 3)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let i = ((b * n + g) * n + r) * 3
                    out[i] = Float(r) / Float(n - 1)
                    out[i + 1] = Float(g) / Float(n - 1)
                    out[i + 2] = Float(b) / Float(n - 1)
                }
            }
        }
        return out
    }

    private func applyBuiltinLut(_ name: String, strength: Float) {
        let n = 33
        var values = PhotonNativeEngine.identityLut(n)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let idx = ((b * n + g) * n + r) * 3
                    var R = Float(r) / Float(n - 1)
                    var G = Float(g) / Float(n - 1)
                    var B = Float(b) / Float(n - 1)
                    let luma = 0.2126 * R + 0.7152 * G + 0.0722 * B
                    switch name {
                    case "cinematic":
                        // 青橙：阴影推青蓝，高光推暖橙
                        let sh = 1.0 - luma
                        R += luma * 0.10 - sh * 0.04
                        G += sh * 0.02
                        B += sh * 0.11 - luma * 0.07
                        R = (R - 0.5) * 1.12 + 0.5
                        B = (B - 0.5) * 1.12 + 0.5
                    case "leica":
                        // 徕卡生动：暖调 + 高对比 + 微绿
                        R += 0.045 + luma * 0.03
                        G += 0.012
                        B -= 0.035
                        R = (R - 0.5) * 1.16 + 0.5
                        G = (G - 0.5) * 1.16 + 0.5
                        B = (B - 0.5) * 1.16 + 0.5
                    case "fuji":
                        // 富士胶片：绿偏青、高光柔和、微暖黄
                        G += 0.025
                        R += 0.02
                        B -= 0.015
                        let soft = 0.5 + (luma - 0.5) * 0.92
                        let k = soft / max(luma, 0.001)
                        R *= k; G *= k; B *= k
                    default:
                        break
                    }
                    values[idx] = min(max(R, 0), 1)
                    values[idx + 1] = min(max(G, 0), 1)
                    values[idx + 2] = min(max(B, 0), 1)
                }
            }
        }
        let tex = makeLutTexture(values, size: n)
        uniformLock.lock()
        lutValues = values
        lutSize = n
        lutTexture = tex
        uniforms.lutSize = Float(n)
        uniforms.lutEnabled = name.isEmpty ? 0 : 1
        uniforms.lutStrength = strength
        uniformLock.unlock()
    }

    /// 解析标准 .cube 文件并归一化重采样到 33^3
    private func applyCubeLut(_ text: String, strength: Float) -> Bool {
        var size = 0
        var raw: [Float] = []
        for line in text.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.isEmpty || s.hasPrefix("#") { continue }
            if s.hasPrefix("LUT_3D_SIZE") {
                size = Int(s.split(separator: " ").last ?? "") ?? 0
                continue
            }
            if s.hasPrefix("TITLE") || s.hasPrefix("DOMAIN_") || s.hasPrefix("LUT_1D") { continue }
            let parts = s.split(separator: " ").compactMap { Float($0) }
            if parts.count >= 3 {
                raw.append(parts[0]); raw.append(parts[1]); raw.append(parts[2])
            }
        }
        guard size >= 2 && size <= 65 && raw.count >= size * size * size * 3 else { return false }
        let n = 33
        var out = [Float](repeating: 0, count: n * n * n * 3)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let cr = Float(r) / Float(n - 1) * Float(size - 1)
                    let cg = Float(g) / Float(n - 1) * Float(size - 1)
                    let cb = Float(b) / Float(n - 1) * Float(size - 1)
                    let c = sampleCube(raw, size, cr, cg, cb)
                    let idx = ((b * n + g) * n + r) * 3
                    out[idx] = c[0]; out[idx + 1] = c[1]; out[idx + 2] = c[2]
                }
            }
        }
        let tex = makeLutTexture(out, size: n)
        uniformLock.lock()
        lutValues = out
        lutSize = n
        lutTexture = tex
        uniforms.lutSize = Float(n)
        uniforms.lutEnabled = 1
        uniforms.lutStrength = strength
        uniformLock.unlock()
        return true
    }

    private func sampleCube(_ data: [Float], _ n: Int, _ r: Float, _ g: Float, _ b: Float) -> [Float] {
        let r0 = Int(floor(r)), g0 = Int(floor(g)), b0 = Int(floor(b))
        let r1 = min(r0 + 1, n - 1), g1 = min(g0 + 1, n - 1), b1 = min(b0 + 1, n - 1)
        let fr = r - Float(r0), fg = g - Float(g0), fb = b - Float(b0)
        func at(_ rr: Int, _ gg: Int, _ bb: Int) -> [Float] {
            let i = ((bb * n + gg) * n + rr) * 3
            return [data[i], data[i + 1], data[i + 2]]
        }
        var res = [Float](repeating: 0, count: 3)
        for c in 0..<3 {
            let v00 = at(r0, g0, b0)[c] * (1 - fr) + at(r1, g0, b0)[c] * fr
            let v10 = at(r0, g1, b0)[c] * (1 - fr) + at(r1, g1, b0)[c] * fr
            let v01 = at(r0, g0, b1)[c] * (1 - fr) + at(r1, g0, b1)[c] * fr
            let v11 = at(r0, g1, b1)[c] * (1 - fr) + at(r1, g1, b1)[c] * fr
            let v0 = v00 * (1 - fg) + v10 * fg
            let v1 = v01 * (1 - fg) + v11 * fg
            res[c] = v0 * (1 - fb) + v1 * fb
        }
        return res
    }

    private func makeLutTexture(_ values: [Float], size n: Int) -> MTLTexture? {
        guard let dev = metalDevice else { return nil }
        let w = 8 * n, h = 8 * n
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for b in 0..<n {
            let tx = b % 8, ty = b / 8
            for g in 0..<n {
                for r in 0..<n {
                    let si = ((b * n + g) * n + r) * 3
                    let di = ((ty * n + g) * w + (tx * n + r)) * 4
                    bytes[di] = UInt8(min(max(values[si], 0), 1) * 255)
                    bytes[di + 1] = UInt8(min(max(values[si + 1], 0), 1) * 255)
                    bytes[di + 2] = UInt8(min(max(values[si + 2], 0), 1) * 255)
                    bytes[di + 3] = 255
                }
            }
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = .shaderRead
        guard let tex = dev.makeTexture(descriptor: desc) else { return nil }
        bytes.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: w * 4)
        }
        return tex
    }

    private func pickLutFile(result: @escaping FlutterResult) {
        DispatchQueue.main.async {
            guard let ut = UTType(filenameExtension: "cube") else { result(false); return }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [ut], asCopy: true)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            var host: UIViewController?
            if let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }) {
                host = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController
            }
            if host == nil {
                host = UIApplication.shared.windows.first?.rootViewController
            }
            while let p = host?.presentedViewController { host = p }
            guard let top = host else { result(false); return }
            top.present(picker, animated: true)
            result(true)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        controller.dismiss(animated: true)
        guard let url = urls.first, let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        uniformLock.lock()
        let strength = uniforms.lutStrength
        uniformLock.unlock()
        let ok = applyCubeLut(text, strength: strength)
        channel.invokeMethod("onLutPicked", arguments: ["ok": ok, "name": url.lastPathComponent])
    }

    // MARK: - 实时视频帧 → Metal 渲染 → FlutterTexture

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let src = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let rendered = renderPreview(src) else { return }
        bufferLock.lock()
        latestBuffer = rendered
        bufferLock.unlock()
        textures.textureFrameAvailable(textureId)
        maybeAnalyzeComposition(src: src, preview: rendered)
    }

    // MARK: - AI 构图分析（显著性主体检测 → 三分法评分 / 引导 / 自动缩放建议）
    //
    // 视频帧经连接物理旋转为竖屏画面（1080x1920），分析直接在竖屏归一化坐标 (u, v) 上进行：
    // u: 0=左 1=右，v: 0=上 1=下，与屏幕/叠加层坐标一致。

    private func maybeAnalyzeComposition(src: CVPixelBuffer, preview: CVPixelBuffer) {
        uniformLock.lock()
        let enabled = compositionEnabled
        uniformLock.unlock()
        if !enabled { return }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastAnalysisTime < 0.30 { return }
        lastAnalysisTime = now
        analyzeComposition(src: src, preview: preview)
    }

    private func sendComposition(_ payload: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.channel.invokeMethod("onComposition", arguments: payload)
        }
    }

    private func analyzeComposition(src buf: CVPixelBuffer, preview: CVPixelBuffer?) {
        // 0) 联网识别结果有效期内直接采用（带轻量平滑与跳变抑制，避免逐次结果乱跳）
        let now = CFAbsoluteTimeGetCurrent()
        onlineLock.lock()
        let online = onlineSubject
        onlineLock.unlock()
        if let o = online, now - o.ts < PhotonNativeEngine.onlineFreshSeconds,
           o.bw >= 0.02, o.bh >= 0.02 {
            var cu = min(max(o.cx, 0), 1)
            var cv = min(max(o.cy, 0), 1)
            var cw = min(max(o.bw, 0.02), 1)
            var ch = min(max(o.bh, 0.02), 1)
            if let prev = onlineSmoothBox, now - prev.ts < 2.5 {
                let jump = hypotf(prev.cx - cu, prev.cy - cv)
                if jump < 0.40 {
                    let a: Float = 0.55
                    cu = prev.cx + (cu - prev.cx) * a
                    cv = prev.cy + (cv - prev.cy) * a
                    cw = prev.bw + (cw - prev.bw) * a
                    ch = prev.bh + (ch - prev.bh) * a
                }
            }
            onlineSmoothBox = TrackedBox(cx: cu, cy: cv, bw: cw, bh: ch,
                                         kind: "online", label: o.label, ts: now)
            finishComposition(u: cu, v: cv, bw: cw, bh: ch,
                              source: "online", kind: "online", label: o.label, tip: o.tip)
            return
        }
        onlineSmoothBox = nil

        // 1) 本地优先：系统 Vision —— 人脸优先（人像），其次人体（人物），最后注意力显著性（物体）
        if let pv = preview, let det = detectSubjectVision(preview: pv) {
            let t = CFAbsoluteTimeGetCurrent()
            let raw = TrackedBox(cx: det.cx, cy: det.cy, bw: det.bw, bh: det.bh,
                                 kind: det.kind.rawValue, label: det.label, ts: t)
            let st = stabilizeTracking(raw, now: t)
            finishComposition(u: st.cx, v: st.cy, bw: st.bw, bh: st.bh,
                              source: "local", kind: st.kind, label: st.label, tip: "")
            return
        }

        // 2) 兜底：64x64 网格平均亮度（每格稀疏采样，约 2ms 内完成）
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        let baseOpt = CVPixelBufferGetBaseAddress(buf)
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        guard let base = baseOpt, w >= 32, h >= 32 else {
            CVPixelBufferUnlockBaseAddress(buf, .readOnly)
            return
        }
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        // 2) 64x64 网格平均亮度（每格稀疏采样，约 2ms 内完成）
        let gw = 64
        let gh = 64
        var luma = [Float](repeating: 0, count: gw * gh)
        for gy in 0..<gh {
            let y0 = gy * h / gh
            let y1 = max(y0 + 1, min(h, (gy + 1) * h / gh))
            let stepY = max(1, (y1 - y0) / 4)
            for gx in 0..<gw {
                let x0 = gx * w / gw
                let x1 = max(x0 + 1, min(w, (gx + 1) * w / gw))
                let stepX = max(1, (x1 - x0) / 4)
                var sum: Float = 0
                var cnt: Float = 0
                var yy = y0
                while yy < y1 {
                    let row = yy * bpr
                    var xx = x0
                    while xx < x1 {
                        let o = row + xx * 4
                        let b = Float(ptr[o])
                        let g = Float(ptr[o + 1])
                        let r = Float(ptr[o + 2])
                        sum += 0.2126 * r + 0.7152 * g + 0.0722 * b
                        cnt += 1
                        xx += stepX
                    }
                    yy += stepY
                }
                luma[gy * gw + gx] = cnt > 0 ? sum / cnt : 0
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, .readOnly)

        // 2) 显著性：亮度梯度 + 中心先验（主体通常靠近画面中部）
        var sal = [Float](repeating: 0, count: gw * gh)
        var maxSal: Float = 0
        var sumSal: Float = 0
        for gy in 0..<gh {
            for gx in 0..<gw {
                let i = gy * gw + gx
                let c = luma[i]
                var diff: Float = 0
                var n: Float = 0
                if gx > 0 { diff += abs(c - luma[i - 1]); n += 1 }
                if gx < gw - 1 { diff += abs(c - luma[i + 1]); n += 1 }
                if gy > 0 { diff += abs(c - luma[i - gw]); n += 1 }
                if gy < gh - 1 { diff += abs(c - luma[i + gw]); n += 1 }
                let grad = n > 0 ? diff / n : 0
                let nx = (Float(gx) + 0.5) / Float(gw) - 0.5
                let ny = (Float(gy) + 0.5) / Float(gh) - 0.5
                let centerW = expf(-(nx * nx + ny * ny) * 3.2)
                let val = grad * (0.35 + 0.65 * centerW)
                sal[i] = val
                sumSal += val
                if val > maxSal { maxSal = val }
            }
        }
        let meanSal = sumSal / Float(gw * gh)
        // 画面过于平淡 / 纯色 / 全黑：没有可识别主体
        guard maxSal > 2.0 && meanSal > 0.35 else {
            sendComposition(["ok": false, "source": "local"])
            return
        }

        // 3) 阈值化求主体：加权质心 + 包围盒
        let threshold = max(meanSal * 1.5, maxSal * 0.28)
        var wx: Float = 0
        var wy: Float = 0
        var wsum: Float = 0
        var minX = gw - 1
        var maxX = 0
        var minY = gh - 1
        var maxY = 0
        var hit = 0
        for gy in 0..<gh {
            for gx in 0..<gw {
                let val = sal[gy * gw + gx]
                if val < threshold { continue }
                let wgt = val - threshold * 0.5
                wx += (Float(gx) + 0.5) * wgt
                wy += (Float(gy) + 0.5) * wgt
                wsum += wgt
                if gx < minX { minX = gx }
                if gx > maxX { maxX = gx }
                if gy < minY { minY = gy }
                if gy > maxY { maxY = gy }
                hit += 1
            }
        }
        guard wsum > 0, hit >= 3 else {
            sendComposition(["ok": false, "source": "local"])
            return
        }

        // 4) 转成显示坐标（前摄画面在着色器里做了水平镜像，引导坐标同步翻转）
        let flip = isFront
        let cxRaw = wx / wsum / Float(gw)
        let cyRaw = wy / wsum / Float(gh)
        let u = flip ? 1.0 - cxRaw : cxRaw
        let v = cyRaw
        let u0 = flip ? 1.0 - Float(maxX + 1) / Float(gw) : Float(minX) / Float(gw)
        let u1 = flip ? 1.0 - Float(minX) / Float(gw) : Float(maxX + 1) / Float(gw)
        let v0 = Float(minY) / Float(gh)
        let v1 = Float(maxY + 1) / Float(gh)
        let bw = max(0.02, u1 - u0)
        let bh = max(0.02, v1 - v0)
        let t2 = CFAbsoluteTimeGetCurrent()
        let rawBox = TrackedBox(cx: u, cy: v, bw: bw, bh: bh, kind: "local", label: "", ts: t2)
        let stBox = stabilizeTracking(rawBox, now: t2)
        finishComposition(u: stBox.cx, v: stBox.cy, bw: stBox.bw, bh: stBox.bh,
                          source: "local", kind: stBox.kind, label: stBox.label, tip: "")
    }

    // MARK: - Vision 本地主体识别（人像优先）

    /// 人脸 → 人体 → 注意力显著性；坐标为预览显示坐标（原点左上，含前摄镜像）
    private func detectSubjectVision(preview: CVPixelBuffer) -> VisionSubject? {
        guard let cg = scaledCGImage(preview, maxSide: 512) else { return nil }

        // 1) 人脸检测
        let faceReq = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:]).perform([faceReq])
        let faces: [VNFaceObservation] = (faceReq.results ?? []).filter {
            $0.boundingBox.width > 0.02 && $0.boundingBox.height > 0.02
        }
        if let face = faces.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) {
            let fb = face.boundingBox
            let faceArea = Float(fb.width * fb.height)
            // 人脸较小时尝试找人体框，与脸框合并得到完整人像范围
            if faceArea < 0.06 {
                let humanReq = VNDetectHumanRectanglesRequest()
                humanReq.upperBodyOnly = false
                try? VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:]).perform([humanReq])
                let humans: [VNHumanObservation] = humanReq.results ?? []
                var bestBody: CGRect?
                var bestArea: CGFloat = 0
                for h in humans {
                    let hb = h.boundingBox
                    if !hb.intersects(fb) { continue }
                    let a = hb.width * hb.height
                    if a > bestArea && a < 0.92 {
                        bestArea = a
                        bestBody = hb
                    }
                }
                if let body = bestBody {
                    let merged = body.union(fb)
                    if let s = makeSubject(fromVision: merged, kind: .face, label: "人像") {
                        return s
                    }
                }
            }
            // 用脸框估算人像取景范围（含头顶留白与肩部）
            let w = min(0.62, max(0.08, Float(fb.width) * 2.3))
            let h = min(0.80, max(0.10, Float(fb.height) * 3.3))
            let cx = Float(fb.midX)
            let faceTop = Float(1.0 - fb.maxY)
            var top = faceTop - Float(fb.height) * 0.35
            if top + h > 1.0 { top = max(0.0, 1.0 - h) }
            if top < 0 { top = 0 }
            var left = cx - w / 2
            left = max(0, min(left, 1 - w))
            return VisionSubject(cx: left + w / 2, cy: top + h / 2, bw: w, bh: h,
                                 kind: .face, label: "人像")
        }

        // 2) 人体检测
        let humanReq = VNDetectHumanRectanglesRequest()
        humanReq.upperBodyOnly = false
        try? VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:]).perform([humanReq])
        let humans: [VNHumanObservation] = (humanReq.results ?? []).filter {
            let a = $0.boundingBox.width * $0.boundingBox.height
            return a > 0.015 && a < 0.90
        }
        if let body = humans.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) {
            if let s = makeSubject(fromVision: body.boundingBox, kind: .person, label: "人物") {
                return s
            }
        }

        // 3) 注意力显著性（物体）
        let salReq = VNGenerateAttentionBasedSaliencyImageRequest()
        try? VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:]).perform([salReq])
        if let obs = salReq.results?.first, let objects = obs.salientObjects {
            var best: VNRectangleObservation?
            var bestScore: Float = 0
            for o in objects {
                let a = Float(o.boundingBox.width * o.boundingBox.height)
                if a < 0.02 || a > 0.80 { continue }
                if o.confidence > bestScore {
                    bestScore = o.confidence
                    best = o
                }
            }
            if let b = best?.boundingBox, bestScore > 0.2 {
                if let s = makeSubject(fromVision: b, kind: .object, label: "主体") {
                    return s
                }
            }
        }
        return nil
    }

    /// Vision 归一化框（原点左下）→ 预览显示坐标（原点左上，主体中心 + 宽高）
    private func makeSubject(fromVision rect: CGRect, kind: SubjectKind, label: String) -> VisionSubject? {
        let x = Float(rect.minX)
        let top = Float(1.0 - rect.maxY)
        let w = Float(rect.width)
        let h = Float(rect.height)
        guard w > 0.03, h > 0.03 else { return nil }
        var bw = min(0.98, max(0.04, w))
        var bh = min(0.98, max(0.04, h))
        var bx = min(max(0.0, x), max(0.0, 1.0 - bw))
        var by = min(max(0.0, top), max(0.0, 1.0 - bh))
        if bx + bw > 1.0 { bw = 1.0 - bx }
        if by + bh > 1.0 { bh = 1.0 - by }
        guard bw > 0.03, bh > 0.03 else { return nil }
        return VisionSubject(cx: bx + bw / 2, cy: by + bh / 2, bw: bw, bh: bh,
                             kind: kind, label: label)
    }

    // MARK: - 主体跟踪防抖

    private func boxIoU(_ a: TrackedBox, _ b: TrackedBox) -> Float {
        let ax0 = a.cx - a.bw / 2, ax1 = a.cx + a.bw / 2
        let ay0 = a.cy - a.bh / 2, ay1 = a.cy + a.bh / 2
        let bx0 = b.cx - b.bw / 2, bx1 = b.cx + b.bw / 2
        let by0 = b.cy - b.bh / 2, by1 = b.cy + b.bh / 2
        let ix = max(0, min(ax1, bx1) - max(ax0, bx0))
        let iy = max(0, min(ay1, by1) - max(ay0, by0))
        let inter = ix * iy
        let uni = a.bw * a.bh + b.bw * b.bh - inter
        return uni > 0.0001 ? inter / uni : 0
    }

    /// 同主体 EMA 平滑跟随；换主体需连续两次一致才切换；旧主体短暂保持，避免框来回跳
    private func stabilizeTracking(_ raw: TrackedBox, now: CFAbsoluteTime) -> TrackedBox {
        guard let old = trackedBox, now - old.ts < 1.6 else {
            trackedBox = raw
            candidateBox = nil
            return raw
        }
        let dist = hypotf(old.cx - raw.cx, old.cy - raw.cy)
        let iou = boxIoU(old, raw)
        if old.kind == raw.kind && (iou > 0.15 || dist < 0.10) {
            let a: Float = 0.45
            let merged = TrackedBox(cx: old.cx + (raw.cx - old.cx) * a,
                                    cy: old.cy + (raw.cy - old.cy) * a,
                                    bw: old.bw + (raw.bw - old.bw) * a,
                                    bh: old.bh + (raw.bh - old.bh) * a,
                                    kind: raw.kind, label: raw.label, ts: now)
            trackedBox = merged
            candidateBox = nil
            return merged
        }
        if let cand = candidateBox, now - cand.ts < 1.0, cand.kind == raw.kind,
           hypotf(cand.cx - raw.cx, cand.cy - raw.cy) < 0.12 || boxIoU(cand, raw) > 0.3 {
            trackedBox = raw
            candidateBox = nil
            return raw
        }
        candidateBox = raw
        if now - old.ts < 1.2 {
            return old
        }
        trackedBox = raw
        candidateBox = nil
        return raw
    }

    private func resetTracking() {
        trackedBox = nil
        candidateBox = nil
        onlineSmoothBox = nil
        hasAnchor = false
        anchorX = 0.5
        anchorY = 0.5
    }

    /// 统一构图评分 / 引导 / 自动缩放建议：联网识别与本地算法共用
    private func finishComposition(u: Float, v: Float, bw: Float, bh: Float,
                                   source: String, kind: String, label: String, tip: String) {
        let area = max(0.001, min(0.98, bw * bh))

        // 构图目标锚点（带滞回）：已锁定目标在 0.20 范围内就保持不变，避免中心/三分点来回跳
        var tx: Float = 0.5
        var ty: Float = 0.5
        let distCenter = hypotf(u - 0.5, v - 0.5)
        if hasAnchor && hypotf(u - anchorX, v - anchorY) < 0.20 {
            tx = anchorX
            ty = anchorY
        } else if distCenter <= 0.14 {
            tx = 0.5
            ty = 0.5
        } else {
            let anchors: [(Float, Float)] = [
                (1.0 / 3.0, 1.0 / 3.0), (2.0 / 3.0, 1.0 / 3.0),
                (1.0 / 3.0, 2.0 / 3.0), (2.0 / 3.0, 2.0 / 3.0),
            ]
            var best: Float = 9.0
            for a in anchors {
                let d = hypotf(u - a.0, v - a.1)
                if d < best {
                    best = d
                    tx = a.0
                    ty = a.1
                }
            }
        }
        anchorX = tx
        anchorY = ty
        hasAnchor = true

        // 评分：位置 62% + 大小 38%（人像理想占比略大）
        let distTarget = hypotf(u - tx, v - ty)
        let posScore = max(0.0, min(1.0, 1.0 - distTarget / 0.30))
        let idealArea: Float = kind == "face" ? 0.20 : (kind == "person" ? 0.16 : 0.15)
        let sizeScore = max(0.0, min(1.0, 1.0 - abs(logf(area / idealArea)) / 1.8))
        let score = Int((0.62 * posScore + 0.38 * sizeScore) * 100.0 + 0.5)

        // 自动缩放建议（面积与变焦平方成正比，带死区避免微小抖动触发缩放）
        let zoomCur = Float(currentDevice?.videoZoomFactor ?? 1.0)
        var suggest = zoomCur
        if area < idealArea * 0.55 {
            let want = sqrtf(idealArea / area)
            suggest = min(PhotonNativeEngine.zoomCap, max(1.0, zoomCur * want))
        } else if area > idealArea * 2.4 {
            let want = sqrtf(idealArea * 1.5 / area)
            suggest = max(1.0, min(PhotonNativeEngine.zoomCap, zoomCur * want))
        }

        // 手机移动方向：主体需向 (tx-u, ty-v) 移动，手机反向移动即可让主体回到三分点
        let moveX = u - tx
        let moveY = v - ty
        let ready = score >= 86 && abs(suggest - zoomCur) < 0.15 && area >= 0.06

        sendComposition([
            "ok": true,
            "source": source,
            "kind": kind,
            "label": label,
            "tip": tip,
            "cx": Double(u), "cy": Double(v),
            "tx": Double(tx), "ty": Double(ty),
            "bx": Double(u - bw / 2), "by": Double(v - bh / 2),
            "bw": Double(bw), "bh": Double(bh),
            "area": Double(area),
            "score": score,
            "zoom": Double(zoomCur),
            "suggestZoom": Double(suggest),
            "moveX": Double(moveX), "moveY": Double(moveY),
            "ready": ready,
        ])
    }

    /// 抽取当前预览画面（着色器处理后、竖屏、已镜像）为 512px JPEG，供 Dart 侧上传云端识别
    private func grabAnalysisFrame(result: @escaping FlutterResult) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let payload = self?.encodeAnalysisFrame()
            DispatchQueue.main.async {
                if let data = payload {
                    result(FlutterStandardTypedData(bytes: data))
                } else {
                    result(nil)
                }
            }
        }
    }

    /// 后台线程完成：取最新预览帧 → 缩到 512px → JPEG
    private func encodeAnalysisFrame() -> Data? {
        bufferLock.lock()
        let buf = latestBuffer
        bufferLock.unlock()
        guard let pb = buf, let small = scaledCGImage(pb, maxSide: 512) else { return nil }
        return UIImage(cgImage: small).jpegData(compressionQuality: 0.6)
    }

    /// 将预览帧等比例缩小为长边不超过 maxSide 的 CGImage（Vision 识别 / 上传共用）
    private func scaledCGImage(_ pb: CVPixelBuffer, maxSide: CGFloat) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pb)
        let ew = ci.extent.width
        let eh = ci.extent.height
        guard ew >= 8, eh >= 8 else { return nil }
        let scale = min(1.0, maxSide / max(ew, eh))
        let tw = max(1, Int((ew * scale).rounded()))
        let th = max(1, Int((eh * scale).rounded()))
        guard let full = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(full, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return ctx.makeImage()
    }

    private func ensurePool(width: Int, height: Int) {
        if pixelBufferPool != nil && poolWidth == width && poolHeight == height { return }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pixelBufferPool)
        poolWidth = width
        poolHeight = height
    }

    private func renderPreview(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        ensurePool(width: w, height: h)
        guard let pool = pixelBufferPool else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess, let out = dst else { return nil }
        guard render(src: src, dst: out) else { return nil }
        return out
    }

    /// 预览与成片共用的 Metal 渲染（线程安全：每次调用独立快照 uniform 与 LUT 引用）
    private func render(src: CVPixelBuffer, dst: CVPixelBuffer) -> Bool {
        guard let pipeline = renderPipeline, let queue = commandQueue, let cache = cvCache else { return false }
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)

        var srcTexRef: CVMetalTexture?
        var dstTexRef: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(nil, cache, src, nil, .bgra8Unorm, w, h, 0, &srcTexRef)
        let dt = CVMetalTextureCacheCreateTextureFromImage(nil, cache, dst, nil, .bgra8Unorm, w, h, 0, &dstTexRef)
        guard st == kCVReturnSuccess, dt == kCVReturnSuccess,
              let srcRef = srcTexRef, let dstRef = dstTexRef,
              let srcTex = CVMetalTextureGetTexture(srcRef),
              let dstTex = CVMetalTextureGetTexture(dstRef) else { return false }

        uniformLock.lock()
        var u = uniforms
        let lut = lutTexture
        uniformLock.unlock()
        guard let lutTex = lut else { return false }
        u.time = Float(CFAbsoluteTimeGetCurrent())
        u.width = Float(w)
        u.height = Float(h)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dstTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(lutTex, index: 1)
        withUnsafeBytes(of: &u) { raw in
            enc.setFragmentBytes(raw.baseAddress!, length: MemoryLayout<PhotonUniforms>.size, index: 0)
        }
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return true
    }

    // MARK: - 拍照 / 连拍 / 动态 / 幻影

    private func capture(mode: String, result: @escaping FlutterResult) {
        guard running, let photoOut = photoOutput else { result(false); return }
        let settings = AVCapturePhotoSettings()
        settings.isHighResolutionPhotoEnabled = true
        let tag = "\(mode)_\(Int(Date().timeIntervalSince1970 * 1000))"

        if mode == "burst" {
            burstRemaining = 5
            burstTag = tag
        } else if mode == "motion" {
            motionTag = tag
            startMotionRecording(tag: tag)
        }
        photoOut.capturePhoto(with: settings, delegate: self)
        result(true)
    }

    private func startMotionRecording(tag: String) {
        guard let movieOut = movieOutput, !movieOut.isRecording else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag).mov")
        try? FileManager.default.removeItem(at: url)
        movieOut.startRecording(to: url, recordingDelegate: self)
        DispatchQueue.global().asyncAfter(deadline: .now() + 3.0) { [weak self] in
            self?.movieOutput?.stopRecording()
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        guard error == nil, let data = photo.fileDataRepresentation(),
              let ci0 = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return }
        var ci = ci0
        let ext0 = ci.extent
        guard ext0.width.isFinite, ext0.height.isFinite, ext0.width >= 1, ext0.height >= 1 else { return }

        // 限制长边 3072，避免高像素机型成片缓冲内存峰值过高导致闪退
        let maxSide: CGFloat = 3072
        let longSide = max(ext0.width, ext0.height)
        if longSide > maxSide {
            let s = maxSide / longSide
            ci = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        let ext1 = ci.extent
        if ext1.origin.x != 0 || ext1.origin.y != 0 {
            ci = ci.transformed(by: CGAffineTransform(translationX: -ext1.origin.x, y: -ext1.origin.y))
        }
        let ext2 = ci.extent
        let w = max(1, Int(ext2.width.rounded()))
        let h = max(1, Int(ext2.height.rounded()))
        guard w <= 8192, h <= 8192 else { return }

        guard let srcBuf = makeBgraBuffer(w: w, h: h), let dstBuf = makeBgraBuffer(w: w, h: h) else { return }
        ciContext.render(ci, to: srcBuf)
        guard render(src: srcBuf, dst: dstBuf) else { return }
        savePixelBufferToPhotos(dstBuf)

        if burstRemaining > 1 {
            burstRemaining -= 1
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let s = self, let out = s.photoOutput else { return }
                let st = AVCapturePhotoSettings()
                st.isHighResolutionPhotoEnabled = false
                out.capturePhoto(with: st, delegate: s)
            }
        } else {
            burstRemaining = 0
        }
    }

    private func makeBgraBuffer(w: Int, h: Int) -> CVPixelBuffer? {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess else {
            return nil
        }
        return pb
    }

    private func savePixelBufferToPhotos(_ pb: CVPixelBuffer) {
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
        let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.95)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("photon_\(UUID().uuidString).jpg")
        try? data?.write(to: url)
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        let performSave: () -> Void = {
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
            } completionHandler: { _, _ in
                try? FileManager.default.removeItem(at: url)
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .authorized || status == .limited {
            performSave()
        } else if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
                if newStatus == .authorized || newStatus == .limited {
                    DispatchQueue.main.async { performSave() }
                }
            }
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        guard error == nil else { try? FileManager.default.removeItem(at: outputFileURL); return }
        let performSave: () -> Void = {
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
            } completionHandler: { _, _ in
                try? FileManager.default.removeItem(at: outputFileURL)
            }
        }
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .authorized || status == .limited {
            performSave()
        } else if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
                if newStatus == .authorized || newStatus == .limited {
                    DispatchQueue.main.async { performSave() }
                }
            }
        } else {
            try? FileManager.default.removeItem(at: outputFileURL)
        }
    }
}
