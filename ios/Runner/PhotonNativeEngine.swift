import AVFoundation
import Flutter
import Foundation
import Metal
import Photos
import UIKit
import UniformTypeIdentifiers

/// 13 项 Color Recipes + LUT 参数，与 Dart 侧逐字段对应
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

    private let metalDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let renderPipeline: MTLRenderPipelineState
    private let uniformBuffer: MTLBuffer
    private var cvCache: CVMetalTextureCache?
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
    private var lutValues: [Float] = [] // r,g,b 顺序，33^3
    private var running = false

    init(messenger: FlutterBinaryMessenger, textureRegistry: FlutterTextureRegistry) {
        self.channel = FlutterMethodChannel(name: "photon_camera/native", binaryMessenger: messenger)
        self.textures = textureRegistry
        guard let dev = MTLCreateSystemDefaultDevice() else {
            fatalError("Metal is not available on this device")
        }
        self.metalDevice = dev
        self.commandQueue = dev.makeCommandQueue()!
        do {
            let lib = try dev.makeLibrary(source: kPhotonShaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "photonVertex")
            desc.fragmentFunction = lib.makeFunction(name: "photonFragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.renderPipeline = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            fatalError("Metal shader compile failed: \(error)")
        }
        self.uniformBuffer = dev.makeBuffer(length: MemoryLayout<PhotonUniforms>.size, options: [])!
        CVMetalTextureCacheCreate(nil, nil, dev, nil, &cvCache)

        super.init()
        self.textureId = textureRegistry.register(self)
        self.lutValues = PhotonNativeEngine.identityLut(33)
        self.lutTexture = makeLutTexture(self.lutValues, size: 33)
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
            if running { session.stopRunning(); running = false }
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
            uniforms.lutEnabled = 0
            result(nil)
        case "pickLutFile":
            pickLutFile(result: result)
        case "parseLutText":
            let text = args["text"] as? String ?? ""
            let ok = applyCubeLut(text, strength: uniforms.lutStrength)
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
            uniforms.mirror = (args["enabled"] as? Bool ?? false) ? 1 : 0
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
        requestPermissions {
            DispatchQueue.main.async {
                self.configureSession()
                if !self.running {
                    self.session.startRunning()
                    self.running = true
                }
                result(["textureId": self.textureId, "maxZoom": self.currentDevice?.maxAvailableVideoZoomFactor ?? 2.0])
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

    private func configureSession() {
        session.beginConfiguration()
        session.sessionPreset = .hd1920x1080

        if let input = currentInput {
            session.removeInput(input)
        }
        let pos: AVCaptureDevice.Position = isFront ? .front : .back
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            session.commitConfiguration()
            return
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
                videoOutput = out
            }
        }
        if photoOutput == nil {
            let out = AVCapturePhotoOutput()
            out.isHighResolutionCaptureEnabled = true
            if session.canAddOutput(out) {
                session.addOutput(out)
                photoOutput = out
            }
        }
        if movieOutput == nil {
            let out = AVCaptureMovieFileOutput()
            if session.canAddOutput(out) {
                session.addOutput(out)
                movieOutput = out
            }
        }
        session.commitConfiguration()
        uniforms.mirror = isFront ? 1 : 0
    }

    private func switchCamera(result: @escaping FlutterResult) {
        isFront = !isFront
        configureSession()
        result(["front": isFront])
    }

    private func setZoom(_ level: Float) {
        guard let d = currentDevice else { return }
        do {
            try d.lockForConfiguration()
            d.videoZoomFactor = CGFloat(max(1.0, min(level, Float(d.maxAvailableVideoZoomFactor))))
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
        lutValues = values
        lutSize = n
        lutTexture = makeLutTexture(values, size: n)
        uniforms.lutSize = Float(n)
        uniforms.lutEnabled = name.isEmpty ? 0 : 1
        uniforms.lutStrength = strength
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
        lutValues = out
        lutSize = n
        lutTexture = makeLutTexture(out, size: n)
        uniforms.lutSize = Float(n)
        uniforms.lutEnabled = 1
        uniforms.lutStrength = strength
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
        guard let tex = metalDevice.makeTexture(descriptor: desc) else { return nil }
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
            let top = UIApplication.shared.windows.first?.rootViewController
            top?.present(picker, animated: true)
            result(true)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        controller.dismiss(animated: true)
        guard let url = urls.first, let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let ok = applyCubeLut(text, strength: uniforms.lutStrength)
        channel.invokeMethod("onLutPicked", arguments: ["ok": ok, "name": url.lastPathComponent])
    }

    // MARK: - 实时视频帧 → Metal 渲染 → FlutterTexture

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let src = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        guard let rendered = renderPixelBuffer(src) else { return }
        bufferLock.lock()
        latestBuffer = rendered
        bufferLock.unlock()
        textures.textureFrameAvailable(textureId)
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

    private func renderPixelBuffer(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        ensurePool(width: w, height: h)
        guard let pool = pixelBufferPool, let cache = cvCache, let lut = lutTexture else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst) == kCVReturnSuccess, let out = dst else { return nil }

        var srcTexRef: CVMetalTexture?
        var dstTexRef: CVMetalTexture?
        let st = CVMetalTextureCacheCreateTextureFromImage(nil, cache, src, nil, .bgra8Unorm, w, h, 0, &srcTexRef)
        let dt = CVMetalTextureCacheCreateTextureFromImage(nil, cache, out, nil, .bgra8Unorm, w, h, 0, &dstTexRef)
        guard st == kCVReturnSuccess, dt == kCVReturnSuccess,
              let srcRef = srcTexRef, let dstRef = dstTexRef,
              let srcTex = CVMetalTextureGetTexture(srcRef),
              let dstTex = CVMetalTextureGetTexture(dstRef) else { return nil }

        uniforms.time = Float(CFAbsoluteTimeGetCurrent())
        uniforms.width = Float(w)
        uniforms.height = Float(h)
        withUnsafePointer(to: &uniforms) { ptr in
            uniformBuffer.contents().copyMemory(from: ptr, byteCount: MemoryLayout<PhotonUniforms>.size)
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dstTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let cmd = commandQueue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        enc.setRenderPipelineState(renderPipeline)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentTexture(lut, index: 1)
        enc.setFragmentBuffer(uniformBuffer, offset: 0, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return out
    }

    // MARK: - 拍照 / 连拍 / 动态 / 幻影

    private func capture(mode: String, result: @escaping FlutterResult) {
        guard let photoOut = photoOutput else { result(false); return }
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
        guard let movieOut = movieOutput else { return }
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
              let ci = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return }
        let w = Int(ci.extent.width), h = Int(ci.extent.height)
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let src = pb else { return }
        ciContext.render(ci, to: src)
        guard let rendered = renderPixelBuffer(src) else { return }
        saveImageToPhotos(rendered)

        if burstRemaining > 1 {
            burstRemaining -= 1
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let s = self else { return }
                let st = AVCapturePhotoSettings()
                st.isHighResolutionPhotoEnabled = false
                s.photoOutput?.capturePhoto(with: st, delegate: s)
            }
        }
    }

    private func saveImageToPhotos(_ pb: CVPixelBuffer) {
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
        let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.95)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("photon_\(UUID().uuidString).jpg")
        try? data?.write(to: url)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
        } completionHandler: { _, _ in
            try? FileManager.default.removeItem(at: url)
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        guard error == nil else { try? FileManager.default.removeItem(at: outputFileURL); return }
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
        } completionHandler: { _, _ in
            try? FileManager.default.removeItem(at: outputFileURL)
        }
    }
}
