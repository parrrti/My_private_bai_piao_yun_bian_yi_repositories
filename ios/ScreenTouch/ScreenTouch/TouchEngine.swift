import Foundation
import ARKit
import Vision
import SceneKit
import AVFoundation
import CoreVideo
import UIKit
import simd
import Combine

/// 一根手指（屏幕归一化坐标 0..1 左上原点 + 在摄像头预览里的位置，用于界面反馈）
struct TouchFinger: Identifiable, Equatable {
    let id: Int
    var x: Float
    var y: Float
    var down: Bool
    var vx: CGFloat
    var vy: CGFloat
}

final class TouchEngine: NSObject, ObservableObject, ARSessionDelegate {

    // MARK: - 界面状态
    @Published var status: String = "点「标定屏幕」，然后依次点屏幕四角"
    @Published var calibProgress: Int = 0
    @Published var calibrated: Bool = false
    @Published var adjustMode: Bool = false
    @Published var fingers: [TouchFinger] = []
    @Published var candidateViews: [CGPoint] = []
    @Published var debugInfo: String = ""
    @Published var cornerViews: [CGPoint] = []
    @Published var selectedCorner: Int? = nil
    @Published var nudgeOffsets: [simd_float3] = Array(repeating: .zero, count: 4)
    @Published var fps: Double = 0
    @Published var depthImage: UIImage?
    @Published var nativeZoom: CGFloat = 1.0 {
        didSet { if abs(nativeZoom - lastAppliedZoom) > 0.001 { setNativeZoom(nativeZoom) } }
    }
    @Published var maxFingers: Int = 2 {
        didSet { UserDefaults.standard.set(maxFingers, forKey: "maxFingers") }
    }
    @Published var minConfidence: Float = 0.40 {
        didSet { if !initializing { UserDefaults.standard.set(minConfidence, forKey: "minConfidence") } }
    }
    @Published var touchEnter: Float = 0.015 {
        didSet {
            if !initializing {
                let v = min(max(touchEnter, 0.004), 0.2)
                UserDefaults.standard.set(v, forKey: "touchEnter")
            }
        }
    }
    @Published var touchExit: Float = 0.035 {
        didSet {
            if !initializing {
                let v = min(max(touchExit, 0.008), 0.3)
                UserDefaults.standard.set(v, forKey: "touchExit")
            }
        }
    }
    @Published var sendEnabled: Bool = true {
        didSet { if !initializing { UserDefaults.standard.set(sendEnabled, forKey: "sendEnabled") } }
    }
    @Published var useFrontCamera: Bool = false {
        didSet {
            if !initializing { UserDefaults.standard.set(useFrontCamera, forKey: "useFrontCamera") }
            if !initializing && useFrontCamera != oldValue {
                if useFrontCamera {
                    // 前置侧放：检测区域从屏幕平面前 5mm 开始，厚度 15cm
                    touchEnter = 0.005
                    touchExit = 0.010
                    if !frontRunning { startFrontCV() } else { restartSession() }
                } else {
                    touchEnter = 0.015
                    touchExit = 0.035
                    restartSession()
                }
            }
        }
    }
    @Published var flipX: Bool = true {
        didSet { if !initializing { UserDefaults.standard.set(flipX, forKey: "flipX") } }
    }
    @Published var flipY: Bool = true {
        didSet { if !initializing { UserDefaults.standard.set(flipY, forKey: "flipY") } }
    }
    @Published var screenW: Int = 2880 {
        didSet { if !initializing { UserDefaults.standard.set(screenW, forKey: "screenW") } }
    }
    @Published var screenH: Int = 1800 {
        didSet { if !initializing { UserDefaults.standard.set(screenH, forKey: "screenH") } }
    }
    @Published var highPrecision: Bool = true {
        didSet { if !initializing { UserDefaults.standard.set(highPrecision, forKey: "highPrecision") } }
    }
    var initializing = true
    var savedBrightness: CGFloat = -1
    @Published var blackedOut: Bool = false
    @Published var connected: Bool = false
    @Published var linkInfo: String = "未连接电脑（检查同一 Wi-Fi、IP、防火墙）"
    var currentFront = false

    let session = ARSession()
    weak var arView: ARSCNView?

    // 前置 CV 模式（FrontCapture.swift 用）
    let capSession = AVCaptureSession()
    let frontVideoQueue = DispatchQueue(label: "screentouch.front.video")
    let frontDepthQueue = DispatchQueue(label: "screentouch.front.depth")
    var frontDepthMap: CVPixelBuffer?
    weak var frontPreviewLayer: AVCaptureVideoPreviewLayer?
    var frontSize: CGSize = .zero
    var frontIntrinsics: (fx: Float, fy: Float, cx: Float, cy: Float) = (500, 500, 0, 0)
    var frontRunning = false
    var frontProcessing = false
    var frontVideoOut: AVCaptureVideoDataOutput?
    var frontDepthOut: AVCaptureDepthDataOutput?
    var frontDevice: AVCaptureDevice?
    var frontBaseFx: Float = 500
    struct FrontTrack { var id: Int; var world: simd_float3; var x: Float; var y: Float; var firstSeen: TimeInterval; var lastSeen: TimeInterval }
    var frontTracks: [FrontTrack] = []
    @Published var frontJointActive = false
    var frontJointStart: TimeInterval = 0
    var frontJointLastTry: TimeInterval = 0
    var frontJointBuffer: CVPixelBuffer?
    var frontCornerIndex = 0
    var frontMarkerReady = false
    var frontMarkerNx: Float = 0
    var frontMarkerNy: Float = 0
    var frontMarkerD0: Float = 0
    var frontMarkerTouchFrames = 0
    @Published var frontCornerPrompt: String = ""
    var lastCloudSent: TimeInterval = 0
    var cloudFrameId = 0
    var lastPreviewSent: TimeInterval = 0
    var previewFrameId = 0
    var lastDepthSent: TimeInterval = 0
    var depthFrameId = 0
    @Published var aiEpochs: Int = 300 {
        didSet { if !initializing { UserDefaults.standard.set(aiEpochs, forKey: "aiEpochs") } }
    }
    @Published var aiReady = false
    @Published var aiStatus: String = "AI 未训练"
    @Published var aiInferOn = false
    struct AIPlane { var o: simd_float3; var u: simd_float3; var v: simd_float3; var n: simd_float3; var uu: Float; var vv: Float; var camSide: Float; var flipX: Bool; var flipY: Bool; var enter: Float; var zone: Float }
    var aiPlane: AIPlane?
    var aiCollecting = false
    var aiXs: [[Float]] = []
    var aiYs: [[Float]] = []
    var aiLastNeg: TimeInterval = 0
    var aiColorBuffer: CVPixelBuffer?
    var aiTipHas = false
    var aiTipNx: Float = 0
    var aiTipNy: Float = 0
    var aiTipConf: Float = 0
    var aiLastTipRun: TimeInterval = 0
    var aiTipBusy = false
    var aiDown = false
    var aiSX: Float = 0.5
    var aiSY: Float = 0.5
    var aiModel = LocalAIModel()
    var aiTrainBusy = false
    @Published var frontZoneDepth: Float = 0.02 {
        didSet { if !initializing { UserDefaults.standard.set(frontZoneDepth, forKey: "frontZoneDepth") } }
    }

    var host: String {
        didSet { UserDefaults.standard.set(host, forKey: "host") }
    }
    var port: Int {
        didSet { UserDefaults.standard.set(port, forKey: "port") }
    }

    // 相机原生（AVCaptureDevice）数码变焦
    var camZoom: CGFloat = 1.0
    var lastAppliedZoom: CGFloat = 1.0

    // 标定平面
    var cornerWorld: [simd_float3] = []
    var adjustBase: [simd_float3] = []
    var planeOrigin: simd_float3 = .zero
    var planeU: simd_float3 = .zero
    var planeV: simd_float3 = .zero
    var planeN: simd_float3 = .zero

    // 三维预览节点
    var planeNodes: [SCNNode] = []
    var fingerNodes: [SCNNode] = []
    var cornerMarkNodes: [SCNNode] = []

    // 手指跟踪
    struct Tracked {
        var ema: simd_float3
        var lastDown: Bool       // 去抖后实际生效的状态
        var sx: Float
        var sy: Float
        var pendingRaw: Bool?    // 原始状态变化等待确认
        var pendingSince: TimeInterval = 0
        var lastSeen: TimeInterval = 0
        var downSince: TimeInterval = 0
        var downPos: simd_float3 = .zero
    }
    var tracked: [String: Tracked] = [:]
    var nextId = 0
    var lastTapEnd: TimeInterval = 0
    var lastTapPos: simd_float3 = .zero
    var downFingers: [Int: (x: Float, y: Float, world: simd_float3)] = [:]

    var lastFrame: ARFrame?
    var lastDepthMap: CVPixelBuffer?
    var viewSize: CGSize = .zero
    var frameCount = 0
    var lastFpsTime = Date()
    var lastDepthPreview = Date.distantPast
    let visionQueue = DispatchQueue(label: "screentouch.vision")
    var processing = false
    var udp = UDPClient()
    var lastAckTime = Date.distantPast
    var hbTimer: Timer?

    override init() {
        let d = UserDefaults.standard
        host = d.string(forKey: "host") ?? "192.168.1.186"
        port = d.integer(forKey: "port") == 0 ? 5055 : d.integer(forKey: "port")
        super.init()
        maxFingers = d.integer(forKey: "maxFingers") == 0 ? 2 : d.integer(forKey: "maxFingers")
        let z = d.double(forKey: "camZoom")
        camZoom = z > 0 ? CGFloat(z) : 1.0
        lastAppliedZoom = camZoom
        nativeZoom = camZoom
        // 恢复全部设置
        if d.object(forKey: "touchEnter") != nil { touchEnter = Float(d.double(forKey: "touchEnter")) }
        if d.object(forKey: "touchExit") != nil { touchExit = Float(d.double(forKey: "touchExit")) }
        // 防御：历史版本可能存过 0/非法值，恢复默认
        if !(touchEnter >= 0.0008 && touchEnter <= 0.2) { touchEnter = 0.015 }
        if !(touchExit >= 0.001 && touchExit <= 0.3) { touchExit = 0.035 }
        if touchExit < touchEnter { touchExit = max(0.035, touchEnter * 1.5) }
        if d.object(forKey: "sendEnabled") != nil { sendEnabled = d.bool(forKey: "sendEnabled") }
        if d.object(forKey: "highPrecision") != nil { highPrecision = d.bool(forKey: "highPrecision") }
        if d.object(forKey: "useFrontCamera") != nil { useFrontCamera = d.bool(forKey: "useFrontCamera") }
        if d.object(forKey: "maxFingers") != nil { maxFingers = d.integer(forKey: "maxFingers") }
        if d.object(forKey: "flipX") != nil { flipX = d.bool(forKey: "flipX") }
        if d.object(forKey: "flipY") != nil { flipY = d.bool(forKey: "flipY") }
        if d.object(forKey: "minConfidence") != nil { minConfidence = Float(d.double(forKey: "minConfidence")) }
        if !(minConfidence >= 0.15 && minConfidence <= 0.95) { minConfidence = 0.40 }
        if d.object(forKey: "screenW") != nil { screenW = d.integer(forKey: "screenW") }
        if d.object(forKey: "screenH") != nil { screenH = d.integer(forKey: "screenH") }
        if d.object(forKey: "frontZoneDepth") != nil { frontZoneDepth = Float(d.double(forKey: "frontZoneDepth")) }
        if d.object(forKey: "aiEpochs") != nil, d.integer(forKey: "aiEpochs") >= 10 { aiEpochs = d.integer(forKey: "aiEpochs") }
        if !(frontZoneDepth >= 0.002 && frontZoneDepth <= 0.4) { frontZoneDepth = 0.02 }
        if screenW < 100 { screenW = 2880 }
        if screenH < 100 { screenH = 1800 }
        for _ in 0..<10 {
            let s = makeDot(radius: 0.008, color: UIColor.cyan)
            s.isHidden = true
            fingerNodes.append(s)
        }
        udp.onReceive = { [weak self] data in
            guard let self = self else { return }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            if let cmd = obj["cmd"] as? String, cmd == "plane" || cmd == "aistart" || cmd == "sample" || cmd == "aitrain" || cmd == "aiinfer" {
                DispatchQueue.main.async { self.handleAIMessage(obj) }
                return
            }
            if obj["cmd"] as? String == "screenpts",
               let arr = obj["pts"] as? [[Double]], arr.count == 4 {
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let depth = self.frontDepthMap else { return }
                    let dw = CVPixelBufferGetWidth(depth), dh = CVPixelBufferGetHeight(depth)
                    if self.frontSize == .zero { self.frontSize = CGSize(width: dw, height: dh) }
                    if self.frontIntrinsics.cx == 0 { self.frontSetupIntrinsics(width: dw, height: dh) }
                    var cs: [simd_float3] = []
                    var failed = -1
                    for (i, a) in arr.enumerated() where a.count >= 2 {
                        // 电脑看到的是顺时针转 90° 的画面，换回深度图原始横向坐标
                        let nx = min(max(Float(a[1]), 0), 1)
                        let ny = min(max(1 - Float(a[0]), 0), 1)
                        if let d = self.sampleFrontDepth(depthMap: depth, nx: nx, ny: ny) {
                            cs.append(self.frontUnproject(nx: nx, ny: ny, d: d))
                        } else {
                            failed = i
                            break
                        }
                    }
                    DispatchQueue.main.async {
                        if failed >= 0 || cs.count != 4 {
                            self.status = "电脑选的第 \(failed + 1) 个角没测到深度，请换个位置再点一下"
                            return
                        }
                        self.cornerWorld = cs
                        self.adjustBase = cs
                        self.finishCalibration()
                        self.status = "电脑已选定屏幕四角，已锁定"
                    }
                }
                return
            }
            if obj["cmd"] as? String == "screen",
               let arr = obj["corners"] as? [[Double]], arr.count == 4 {
                var cs: [simd_float3] = []
                for a in arr where a.count >= 3 {
                    cs.append(simd_float3(Float(a[0]), Float(a[1]), Float(a[2])))
                }
                if cs.count == 4 {
                    DispatchQueue.main.async {
                        self.cornerWorld = cs
                        self.adjustBase = cs
                        self.frontJointActive = false
                        self.finishCalibration()
                        self.status = "电脑已选定屏幕四角，已同步锁定"
                    }
                }
                return
            }
            if let t = obj["ack"] as? Double {
                let now = Date().timeIntervalSince1970 * 1000
                let rtt = max(0, now - t)
                let sw = obj["w"] as? Int
                let sh = obj["h"] as? Int
                DispatchQueue.main.async {
                    self.connected = true
                    self.lastAckTime = Date()
                    self.linkInfo = String(format: "已连接 %@:%d - 延迟 %.1f ms", self.host, self.port, rtt)
                    if let sw = sw, let sh = sh, sw >= 100, sh >= 100,
                       self.screenW != sw || self.screenH != sh {
                        self.screenW = sw
                        self.screenH = sh
                    }
                }
            }
        }
        initializing = false
    }

    func setHost(_ h: String) { host = h }
    func setPort(_ p: Int) { port = p }
    func currentHost() -> String { host }
    func currentPort() -> Int { port }

    func attach(view: ARSCNView) {
        arView = view
        viewSize = view.bounds.size
        for n in fingerNodes { view.scene.rootNode.addChildNode(n) }
    }

    // MARK: - 原生相机变焦

    func setNativeZoom(_ z: CGFloat) {
        if useFrontCamera || frontRunning {
            let clamped = min(max(z, 1.0), 3.0)
            camZoom = clamped
            lastAppliedZoom = clamped
            UserDefaults.standard.set(Double(clamped), forKey: "camZoom")
            if abs(nativeZoom - clamped) > 0.001 {
                DispatchQueue.main.async { self.nativeZoom = clamped }
            }
            if let dev = frontDevice {
                do {
                    try dev.lockForConfiguration()
                    let maxZ = min(3.0, dev.activeFormat.videoMaxZoomFactor)
                    let target = min(max(CGFloat(clamped), dev.minAvailableVideoZoomFactor), maxZ)
                    dev.videoZoomFactor = target
                    dev.unlockForConfiguration()
                } catch {
                    status = "前置相机变焦失败"
                }
            }
            // 数码变焦等效于焦距同比例放大，深度反投影内参同步缩放
            frontIntrinsics.fx = frontBaseFx * Float(clamped)
            frontIntrinsics.fy = frontBaseFx * Float(clamped)
            return
        }
        let clamped = min(max(z, 1.0), 3.0)
        camZoom = clamped
        lastAppliedZoom = clamped
        UserDefaults.standard.set(Double(clamped), forKey: "camZoom")
        if abs(nativeZoom - clamped) > 0.001 {
            DispatchQueue.main.async { self.nativeZoom = clamped }
        }
        let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: currentFront ? .front : .back)
            ?? AVCaptureDevice.default(for: .video)
        guard let dev = dev else { return }
        do {
            try dev.lockForConfiguration()
            let maxZ = min(3.0, dev.activeFormat.videoMaxZoomFactor)
            dev.videoZoomFactor = min(max(clamped, dev.minAvailableVideoZoomFactor), maxZ)
            dev.unlockForConfiguration()
        } catch {
            status = "相机变焦失败"
        }
    }

    // MARK: - 会话

    func start() {
        session.delegate = self
        startHeartbeat()
        if useFrontCamera {
            currentFront = true
            startFrontCV()
            return
        }
        stopFrontCV()
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            status = "这台设备不支持 LiDAR 深度（需要 Pro 机型）"
            return
        }
        currentFront = false
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = [.sceneDepth]
        config.planeDetection = [.vertical, .horizontal]
        config.worldAlignment = .gravity
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        cornerWorld = []
        calibProgress = 0
        calibrated = false
        clearPlanePreview()
        setNativeZoom(camZoom)
    }

    func restartSession() {
        session.pause()
        start()
    }

    func startHeartbeat() {
        hbTimer?.invalidate()
        hbTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.host.isEmpty { return }
            if Date().timeIntervalSince(self.lastAckTime) > 2.0 {
                DispatchQueue.main.async {
                    if self.connected { self.connected = false }
                    self.linkInfo = "未连接 \(self.host):\(self.port) — 检查同一 Wi-Fi / IP / Windows 防火墙放行 UDP \(self.port)"
                }
            }
            let payload: [String: Any] = [
                "t": Int(Date().timeIntervalSince1970 * 1000),
                "fingers": [],
                "hb": 1
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload) {
                self.udp.send(data, host: self.host, port: UInt16(self.port))
            }
        }
    }

    // MARK: - 标定

    /// 三指轻点：全屏纯黑 / 恢复
    func toggleBlackout() {
        blackedOut.toggle()
        if blackedOut {
            savedBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = 0.0
        } else if savedBrightness >= 0 {
            UIScreen.main.brightness = savedBrightness
        }
    }

    func beginCalibration() {
        if useFrontCamera {
            status = "手机正在持续发送点云：电脑浏览器打开 http://<电脑IP>:8766 点选屏幕四角"
            return
        }
        if useFrontCamera && !frontRunning { startFrontCV() }
        frontTracks = []
        cornerWorld = []
        calibProgress = 0
        calibrated = false
        adjustMode = false
        clearPlanePreview()
        status = "依次点屏幕四角：左上 → 右上 → 左下 → 右下"
    }

    func cancelCalibration() {
        cornerWorld = []
        calibProgress = 0
        calibrated = false
        adjustMode = false
        clearPlanePreview()
        status = "已取消标定"
    }

    /// 把 AR 视图上的点击点转成世界坐标，存为屏幕角点
    func addCalibrationTap(viewPoint: CGPoint) {
        guard cornerWorld.count < 4 else { return }
        guard let frame = lastFrame else {
            status = "相机还没就绪，等一下再点"
            return
        }
        let size = arView?.bounds.size ?? viewSize

        // 1) ARKit 射线命中屏幕平面（最准）
        var world: simd_float3?
        if let view = arView {
            for al in [ARRaycastQuery.TargetAlignment.vertical, .any] {
                if let q = view.raycastQuery(from: viewPoint, allowing: .estimatedPlane, alignment: al),
                   let hit = session.raycast(q).first {
                    let t = hit.worldTransform
                    world = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
                    break
                }
            }
        }
        // 2) 退路：深度反投影
        if world == nil, let dm = lastDepthMap ?? depthMapFor(frame) {
            world = depthPoint(frame: frame, depthMap: dm, viewPoint: viewPoint, viewSize: size)
        }
        guard let p = world else {
            status = "这个点没测到深度（太暗/反光），挪一下再点"
            return
        }
        cornerWorld.append(p)
        addCornerMark(p)
        calibProgress = cornerWorld.count
        status = "已记录 \(calibProgress)/4" + (calibProgress < 4 ? "，点下一个角" : "")
        if cornerWorld.count == 4 {
            finishCalibration()
        }
    }

    /// 四角自动拟合为矩形（手点不可能点出完美矩形）
    @discardableResult
    func rectifyRectangle() -> Float {
        guard cornerWorld.count == 4 else { return 0 }
        let p0 = cornerWorld[0], p1 = cornerWorld[1], p2 = cornerWorld[2], p3 = cornerWorld[3]
        let e1 = simd_normalize(p1 - p0)
        var n = simd_cross(p1 - p0, p2 - p0)
        guard simd_length(n) > 1e-6 else { return 0 }
        n = simd_normalize(n)
        let e2 = simd_normalize(simd_cross(n, e1))
        let pts = [p0, p1, p2, p3].map { simd_float2(simd_dot($0 - p0, e1), simd_dot($0 - p0, e2)) }
        let c = simd_float2((pts[0].x + pts[1].x + pts[2].x + pts[3].x) / 4,
                            (pts[0].y + pts[1].y + pts[2].y + pts[3].y) / 4)
        let signs: [(Float, Float)] = [(-1, -1), (1, -1), (-1, 1), (1, 1)]

        // 强制长宽比 = 电脑屏幕比例，只允许等比例缩放
        let ratio: Float = max(0.1, Float(screenW) / Float(screenH)) // a 是宽，b = a / ratio
        func evaluate(_ theta: Float) -> (Float, Float, Float, Float) { // (err, a, b, theta)
            let ct = cos(theta), st = sin(theta)
            var num: Float = 0
            var den: Float = 0
            for (i, q) in pts.enumerated() {
                let dx = q.x - c.x, dy = q.y - c.y
                let xr = ct * dx + st * dy
                let yr = -st * dx + ct * dy
                let s = signs[i].0, t = signs[i].1
                num += s * xr + (t * yr) / ratio
                den += 1 + 1 / (ratio * ratio)
            }
            let a = den > 0 ? num / den : 0
            let b = a / ratio
            guard a > 0.01, b > 0.01 else { return (Float.greatestFiniteMagnitude, 0, 0, theta) }
            var err: Float = 0
            for (i, q) in pts.enumerated() {
                let dx = q.x - c.x, dy = q.y - c.y
                let xr = ct * dx + st * dy
                let yr = -st * dx + ct * dy
                let ex = xr - signs[i].0 * a
                let ey = yr - signs[i].1 * b
                err += ex * ex + ey * ey
            }
            return (err, a, b, theta)
        }

        var best = (err: Float.greatestFiniteMagnitude, a: Float(0), b: Float(0), theta: Float(0))
        // 粗搜 ±30°
        var t: Float = -0.52
        while t <= 0.52 {
            let r = evaluate(t)
            if r.0 < best.err { best = r }
            t += 0.01
        }
        // 细搜
        var t2 = best.theta - 0.02
        while t2 <= best.theta + 0.02 {
            let r = evaluate(t2)
            if r.0 < best.err { best = r }
            t2 += 0.002
        }
        guard best.a > 0.01, best.b > 0.01 else { return 0 }

        // 矩形四角（局部坐标系里）
        let ct = cos(best.theta), st = sin(best.theta)
        var newCorners: [simd_float3] = []
        for (sx, sy) in signs {
            let lx = sx * best.a, ly = sy * best.b
            let wx = c.x + ct * lx - st * ly
            let wy = c.y + st * lx + ct * ly
            newCorners.append(p0 + e1 * wx + e2 * wy)
        }
        cornerWorld = newCorners
        let rms = sqrt(best.err / 8) * 100 // cm
        return rms
    }

    func finishCalibration() {
        let rms = rectifyRectangle()
        rebuildPlane()
        guard planeN != .zero else { return }
        calibrated = true
        tracked.removeAll()
        addPlanePreview()
        let lu = simd_length(planeU), lv = simd_length(planeV)
        status = String(format: "屏幕已锁定并矫正为矩形：%.0f×%.0f cm（拟合误差 %.1f cm）", lu * 100, lv * 100, rms)
        refreshCornerViews()
    }

    func rebuildPlane() {
        guard cornerWorld.count == 4 else { planeN = .zero; return }
        let tl = cornerWorld[0], tr = cornerWorld[1], bl = cornerWorld[2], br = cornerWorld[3]
        let u = tr - tl
        let v = bl - tl
        let n = simd_cross(u, v)
        let lu = simd_length(u), lv = simd_length(v), ln = simd_length(n)
        guard lu > 0.05, lv > 0.05, ln > 0.0001 else {
            planeN = .zero
            status = "四角点得不对（太近或斜了），重新标定"
            cornerWorld = []
            calibProgress = 0
            calibrated = false
            clearPlanePreview()
            return
        }
        planeOrigin = tl
        planeU = u
        planeV = v
        planeN = n / ln
        _ = br
    }

    // MARK: - 位置微调（拖动四角，重新锁定）

    func toggleAdjustMode() {
        guard calibrated else {
            status = "请先点「标定屏幕」点完四角，再调位置"
            return
        }
        adjustMode.toggle()
        if adjustMode {
            adjustBase = cornerWorld
            nudgeOffsets = Array(repeating: .zero, count: 4)
            selectedCorner = nil
            status = "拖动四角，或点一个角再用下方 ± 调 XYZ 偏移"
        } else {
            selectedCorner = nil
            status = "屏幕位置已更新"
        }
        refreshCornerViews()
        refreshCornerViews()
    }

    func selectCorner(_ index: Int) {
        guard adjustMode, cornerWorld.count == 4 else { return }
        if selectedCorner != index {
            selectedCorner = index
            status = "已选中角 \(index + 1)，用下方 ± 按毫米微调 X/Y/Z"
        }
    }

    func selectNearestCorner(_ point: CGPoint) {
        guard adjustMode, cornerViews.count == 4 else { return }
        var best = 0
        var bestD = CGFloat.greatestFiniteMagnitude
        for (i, p) in cornerViews.enumerated() {
            let d = hypot(p.x - point.x, p.y - point.y)
            if d < bestD { bestD = d; best = i }
        }
        selectCorner(best)
    }

    func nudgeSelectedCorner(axis: Int, deltaMeters: Float) {
        guard calibrated, adjustMode, let i = selectedCorner, adjustBase.count == 4 else { return }
        var off = nudgeOffsets[i]
        switch axis {
        case 0: off.x += deltaMeters
        case 1: off.y += deltaMeters
        default: off.z += deltaMeters
        }
        nudgeOffsets[i] = off
        cornerWorld[i] = adjustBase[i] + off
        rebuildPlane()
        addPlanePreview()
        refreshCornerViews()
    }

    func resetSelectedCorner() {
        guard let i = selectedCorner, adjustBase.count == 4 else { return }
        nudgeOffsets[i] = .zero
        cornerWorld[i] = adjustBase[i]
        rebuildPlane()
        addPlanePreview()
        refreshCornerViews()
        status = "角 \(i + 1) 已复原"
    }

    /// 拖动结束：吸附成电脑屏幕比例的矩形
    func dragEnded() {
        guard calibrated, adjustMode else { return }
        let rms = rectifyRectangle()
        rebuildPlane()
        addPlanePreview()
        refreshCornerViews()
        let lu = simd_length(planeU), lv = simd_length(planeV)
        status = String(format: "已等比例矫正：%.0f×%.0f cm（误差 %.1f cm）", lu * 100, lv * 100, rms)
    }

    /// 检测电脑全屏显示的 4 个白色标定方块（服务端 --pattern 模式）
    func detectPatternMarkers(frame: ARFrame, depthMap: CVPixelBuffer) -> [simd_float3]? {
        let req = VNDetectRectanglesRequest()
        req.maximumObservations = 12
        req.minimumSize = 0.008
        req.minimumAspectRatio = 0.7
        req.maximumAspectRatio = 1.4
        req.minimumConfidence = 0.35
        req.quadratureTolerance = 30
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.capturedImage,
                                            orientation: currentFront ? .leftMirrored : .right,
                                            options: [:])
        do { try handler.perform([req]) } catch { return nil }
        let obs = req.results ?? []
        struct Item { var vx: Float; var vy: Float; var world: simd_float3; var area: Float }
        var items: [Item] = []
        for o in obs {
            let b = o.boundingBox
            let w = Float(b.width), h = Float(b.height)
            guard h > 0.001 else { continue }
            let asp = w / h
            let area = w * h
            guard asp > 0.7, asp < 1.4, area > 0.0002, area < 0.08 else { continue }
            let vx = Float(b.midX), vy = Float(b.midY)
            // Vision 归一化（竖屏，左下原点）→ 相机图像（横屏，左上原点，变焦后）
            let nx = 1 - vy
            let ny = 1 - vx
            guard let wpt = worldPoint(frame: frame, depthMap: depthMap, imageNormX: nx, imageNormY: ny) else { continue }
            items.append(Item(vx: vx, vy: vy, world: wpt, area: area))
        }
        guard items.count >= 4 else { return nil }
        // 取面积最大的 4 个
        let top = items.sorted { $0.area > $1.area }.prefix(4)
        let arr = Array(top)
        // 用屏幕俯视坐标（x 右，y 下）排序四角
        var bestTL = 0, bestBR = 0, bestTR = 0, bestBL = 0
        var minSum = Float.greatestFiniteMagnitude, maxSum = -Float.greatestFiniteMagnitude
        var maxDiff = -Float.greatestFiniteMagnitude, minDiff = Float.greatestFiniteMagnitude
        for (i, it) in arr.enumerated() {
            let sx = it.vx, sy = 1 - it.vy
            if sx + sy < minSum { minSum = sx + sy; bestTL = i }
            if sx + sy > maxSum { maxSum = sx + sy; bestBR = i }
            if sx - sy > maxDiff { maxDiff = sx - sy; bestTR = i }
            if sx - sy < minDiff { minDiff = sx - sy; bestBL = i }
        }
        let ids = Set([bestTL, bestTR, bestBL, bestBR])
        guard ids.count == 4 else { return nil }
        return [arr[bestTL].world, arr[bestTR].world, arr[bestBL].world, arr[bestBR].world]
    }

    /// 自动检测画面里的矩形（电脑屏幕）并定位
    func autoLocate() {
        if useFrontCamera {
            status = "前置 CV 模式请手动点四角标定（自动定位仅支持后置）"
            return
        }
        guard let frame = lastFrame else { status = "相机还没就绪"; return }
        guard let depthMap = lastDepthMap ?? depthMapFor(frame) else { status = "没有深度数据（前置需人脸在画面里/原深感支持）"; return }
        // 优先：检测电脑屏幕上的 4 个白色标定方块（服务端 --pattern）
        if let m = detectPatternMarkers(frame: frame, depthMap: depthMap) {
            let tl = m[0], tr = m[1], bl = m[2], br = m[3]
            let u = (tr - tl) / 0.8
            let v = (bl - tl) / 0.8
            cornerWorld = [
                tl - u * 0.1 - v * 0.1,
                tr + u * 0.1 - v * 0.1,
                bl - u * 0.1 + v * 0.1,
                br + u * 0.1 + v * 0.1,
            ]
            let rms = rectifyRectangle()
            rebuildPlane()
            guard planeN != .zero else { status = "标定方块定位无效，请重试"; return }
            calibrated = true
            adjustMode = true
            adjustBase = cornerWorld
            nudgeOffsets = Array(repeating: .zero, count: 4)
            selectedCorner = nil
            addPlanePreview()
            refreshCornerViews()
            let lu = simd_length(planeU), lv = simd_length(planeV)
            status = String(format: "标定方块定位成功：%.0f×%.0f cm（误差 %.1f cm）", lu * 100, lv * 100, rms)
            return
        }

        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 5
        request.minimumAspectRatio = 0.3
        request.maximumAspectRatio = 1.0
        request.minimumSize = 0.2
        request.minimumConfidence = 0.3
        request.quadratureTolerance = 40
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.capturedImage,
                                            orientation: currentFront ? .leftMirrored : .right,
                                            options: [:])
        do { try handler.perform([request]) } catch {
            status = "自动定位失败：\(error.localizedDescription)"
            return
        }
        let obs = (request.results ?? []).sorted { a, b in
            a.boundingBox.width * a.boundingBox.height > b.boundingBox.width * b.boundingBox.height
        }
        guard !obs.isEmpty else {
            status = "没检测到标定方块/屏幕：电脑端加 --pattern 显示四个白块再点「自动定位」，或手动标定"
            return
        }
        let target = Float(screenW) / Float(screenH)
        var chosen: VNRectangleObservation?
        var bestScore: Float = -1
        for o in obs {
            let box = o.boundingBox
            let asp = Float(box.width / max(box.height, 0.0001))
            let score = Float(box.width * box.height) * (1.0 - min(1.0, abs(asp - target) / max(target, 0.01)))
            if score > bestScore { bestScore = score; chosen = o }
        }
        guard let r = chosen else { status = "没自动检测到屏幕"; return }
        let visPts: [CGPoint] = [r.topLeft, r.topRight, r.bottomLeft, r.bottomRight]
        var world: [simd_float3] = []
        for p in visPts {
            let vx = Float(p.x), vy = Float(p.y)
            let nx = 1 - vy
            let ny = 1 - vx
            if let w = worldPoint(frame: frame, depthMap: depthMap, imageNormX: nx, imageNormY: ny) {
                world.append(w)
            }
        }
        guard world.count == 4 else {
            status = "自动定位：角点深度无效，换下角度再试"
            return
        }
        cornerWorld = world
        let rms = rectifyRectangle()
        rebuildPlane()
        guard planeN != .zero else { status = "自动定位结果无效，请重试"; return }
        calibrated = true
        adjustMode = true
        adjustBase = cornerWorld
        nudgeOffsets = Array(repeating: .zero, count: 4)
        selectedCorner = nil
        addPlanePreview()
        refreshCornerViews()
        let lu = simd_length(planeU), lv = simd_length(planeV)
        status = String(format: "自动定位成功：%.0f×%.0f cm（误差 %.1f cm），可点角微调", lu * 100, lv * 100, rms)
    }

    func autoRectifyNow() {
        guard calibrated else { return }
        let rms = rectifyRectangle()
        rebuildPlane()
        addPlanePreview()
        refreshCornerViews()
        let lu = simd_length(planeU), lv = simd_length(planeV)
        status = String(format: "已重新矫正为矩形：%.0f×%.0f cm（误差 %.1f cm）", lu * 100, lv * 100, rms)
    }

    func dragCorner(_ index: Int, to viewPoint: CGPoint) {
        guard calibrated, index >= 0, index < 4 else { return }
        if useFrontCamera {
            dragCornerFront(index, viewPoint: viewPoint)
            return
        }
        guard let frame = lastFrame else { return }
        let size = arView?.bounds.size ?? viewSize
        guard let p = rayPlanePoint(frame: frame, viewPoint: viewPoint, viewSize: size) else { return }
        cornerWorld[index] = p
        if adjustBase.count == 4 {
            adjustBase[index] = p
            nudgeOffsets[index] = .zero
        }
        let oldN = planeN
        // 用新角点重新拟合平面（保持其它角）
        rebuildPlaneForDrag(fallbackNormal: oldN)
        addPlanePreview()
        refreshCornerViews()
    }

    func rebuildPlaneForDrag(fallbackNormal: simd_float3) {
        guard cornerWorld.count == 4 else { return }
        let tl = cornerWorld[0], tr = cornerWorld[1], bl = cornerWorld[2], br = cornerWorld[3]
        let u = tr - tl, v = bl - tl
        let n = simd_cross(u, v)
        guard simd_length(u) > 0.05, simd_length(v) > 0.05, simd_length(n) > 0.0001 else { return }
        planeOrigin = tl
        planeU = u
        planeV = v
        planeN = n / simd_length(n)
        _ = (br, fallbackNormal)
    }

    func refreshCornerViews() {
        if useFrontCamera {
            if calibrated && cornerWorld.count == 4 { refreshFrontCornerViews() } else { cornerViews = [] }
            return
        }
        guard calibrated, let frame = lastFrame else { cornerViews = []; return }
        let size = arView?.bounds.size ?? viewSize
        let pts = cornerWorld.compactMap { projectToView($0, frame: frame, viewSize: size) }
        DispatchQueue.main.async { self.cornerViews = pts }
    }

    // MARK: - 几何：投影 / 射线

    func intrinsicsScaled(_ frame: ARFrame) -> (Float, Float, Float, Float) {
        let k = frame.camera.intrinsics
        return (k[0][0] * Float(camZoom), k[1][1] * Float(camZoom), k[2][0], k[2][1])
    }

    /// 世界坐标 → AR 视图坐标
    func projectToView(_ world: simd_float3, frame: ARFrame, viewSize size: CGSize) -> CGPoint? {
        guard size.width > 0, size.height > 0 else { return nil }
        let inv = simd_inverse(frame.camera.transform)
        let pc = inv * simd_float4(world, 1)
        let depth = -pc.z
        guard depth > 0.01 else { return nil }
        let (fx, fy, cx, cy) = intrinsicsScaled(frame)
        let px = cx + fx * pc.x / depth
        let py = cy - fy * pc.y / depth
        let res = frame.camera.imageResolution
        let norm = CGPoint(x: CGFloat(px / Float(res.width)), y: CGFloat(py / Float(res.height)))
        let t = frame.displayTransform(for: .portrait, viewportSize: size)
        return norm.applying(t)
    }

    /// AR 视图坐标 → 世界射线（沿相机变焦后的内参）
    func rayFromView(_ viewPoint: CGPoint, frame: ARFrame, viewSize size: CGSize) -> (simd_float3, simd_float3)? {
        guard size.width > 0, size.height > 0 else { return nil }
        let t = frame.displayTransform(for: .portrait, viewportSize: size).inverted()
        let norm = viewPoint.applying(t)
        let res = frame.camera.imageResolution
        let px = Float(norm.x) * Float(res.width)
        let py = Float(norm.y) * Float(res.height)
        let (fx, fy, cx, cy) = intrinsicsScaled(frame)
        let dx = (px - cx) / fx
        let dy = -(py - cy) / fy
        let dirCam = simd_normalize(simd_float3(dx, dy, -1))
        let camT = frame.camera.transform
        var dir = camT * simd_float4(dirCam, 0)
        dir.w = 0
        let origin = simd_float3(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)
        return (origin, simd_normalize(simd_float3(dir.x, dir.y, dir.z)))
    }

    /// 射线与当前屏幕平面求交
    func rayPlanePoint(frame: ARFrame, viewPoint: CGPoint, viewSize size: CGSize) -> simd_float3? {
        guard planeN != .zero, let (o, d) = rayFromView(viewPoint, frame: frame, viewSize: size) else { return nil }
        let denom = simd_dot(d, planeN)
        guard abs(denom) > 1e-6 else { return nil }
        let t = simd_dot(planeOrigin - o, planeN) / denom
        guard t > 0 else { return nil }
        return o + d * t
    }

    /// 视图点击点 + 深度 → 世界坐标（标定退路）
    func depthPoint(frame: ARFrame, depthMap: CVPixelBuffer, viewPoint: CGPoint, viewSize size: CGSize) -> simd_float3? {
        let frameData = frame
        let t = frameData.displayTransform(for: .portrait, viewportSize: size).inverted()
        let norm = viewPoint.applying(t)
        guard norm.x.isFinite, norm.y.isFinite else { return nil }
        // 用射线方向在深度图上取深度
        let nx = Float(norm.x), ny = Float(norm.y)
        guard let d = sampleDepth(depthMap: depthMap, camNormX: nx, camNormY: ny) else { return nil }
        let res = frame.camera.imageResolution
        let px = nx * Float(res.width)
        let py = ny * Float(res.height)
        let (fx, fy, cx, cy) = intrinsicsScaled(frame)
        let xc = (px - cx) / fx * d
        let yc = -(py - cy) / fy * d
        let zc = -d
        let w = frame.camera.transform * simd_float4(xc, yc, zc, 1)
        return simd_float3(w.x, w.y, w.z)
    }

    // MARK: - 三维预览

    func addCornerMark(_ p: simd_float3) {
        guard let scene = arView?.scene else { return }
        let node = makeDot(radius: 0.01, color: UIColor.systemYellow)
        node.simdPosition = p
        scene.rootNode.addChildNode(node)
        cornerMarkNodes.append(node)
    }

    func clearPlanePreview() {
        for n in planeNodes { n.removeFromParentNode() }
        for n in cornerMarkNodes { n.removeFromParentNode() }
        planeNodes.removeAll()
        cornerMarkNodes.removeAll()
        cornerViews = []
    }

    func addPlanePreview() {
        guard let scene = arView?.scene, cornerWorld.count == 4 else { return }
        clearPlanePreview()
        let tl = cornerWorld[0], tr = cornerWorld[1], bl = cornerWorld[2], br = cornerWorld[3]

        let quad = SCNNode(geometry: quadGeometry([v3(tl), v3(tr), v3(bl), v3(br)]))
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor.cyan.withAlphaComponent(0.22)
        mat.isDoubleSided = true
        mat.lightingModel = .constant
        quad.geometry?.materials = [mat]
        scene.rootNode.addChildNode(quad)
        planeNodes.append(quad)

        let pairs: [(simd_float3, simd_float3)] = [(tl, tr), (tr, br), (br, bl), (bl, tl)]
        for (a, b) in pairs {
            let line = SCNNode(geometry: lineGeometry(v3(a), v3(b)))
            let lm = SCNMaterial()
            lm.diffuse.contents = UIColor.systemGreen
            lm.lightingModel = .constant
            line.geometry?.materials = [lm]
            scene.rootNode.addChildNode(line)
            planeNodes.append(line)
        }
        for c in [tl, tr, bl, br] {
            let dot = makeDot(radius: 0.012, color: UIColor.systemGreen)
            dot.simdPosition = c
            scene.rootNode.addChildNode(dot)
            planeNodes.append(dot)
        }
    }

    func v3(_ p: simd_float3) -> SCNVector3 { SCNVector3(p.x, p.y, p.z) }

    func quadGeometry(_ verts: [SCNVector3]) -> SCNGeometry {
        let src = SCNGeometrySource(vertices: verts)
        let idx: [Int32] = [0, 1, 2, 1, 3, 2]
        return SCNGeometry(sources: [src], elements: [SCNGeometryElement(indices: idx, primitiveType: .triangles)])
    }

    func lineGeometry(_ a: SCNVector3, _ b: SCNVector3) -> SCNGeometry {
        let src = SCNGeometrySource(vertices: [a, b])
        return SCNGeometry(sources: [src], elements: [SCNGeometryElement(indices: [Int32(0), Int32(1)], primitiveType: .line)])
    }

    func updateFingerNodes() {
        let values = downFingers.keys.sorted().compactMap { downFingers[$0] }
        for (i, node) in fingerNodes.enumerated() {
            if i < values.count {
                node.simdPosition = values[i].world
                node.isHidden = false
            } else {
                node.isHidden = true
            }
        }
    }

    // MARK: - 深度采样 / 反投影

    /// 输入：相机图像（变焦后）归一化坐标；返回深度图（1x 全视场）上的深度值
    func sampleDepth(depthMap: CVPixelBuffer, camNormX nx: Float, camNormY ny: Float) -> Float? {
        let buf = depthMap
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        // 变焦 = 中心裁剪：换算到深度图上的位置
        let z = Float(max(camZoom, 1.0))
        let dnx = 0.5 + (nx - 0.5) / z
        let dny = 0.5 + (ny - 0.5) / z
        guard dnx >= 0, dnx <= 1, dny >= 0, dny <= 1 else { return nil }
        let cx = Int(dnx * Float(w))
        let cy = Int(dny * Float(h))
        var vals: [Float] = []
        for dy in -2...2 {
            for dx in -2...2 {
                let x = cx + dx, y = cy + dy
                guard x >= 0, x < w, y >= 0, y < h else { continue }
                let p = base.advanced(by: y * bpr + x * 4).assumingMemoryBound(to: Float32.self)
                let d = p.pointee
                if d.isFinite, d > 0.05, d < 10 { vals.append(d) }
            }
        }
        guard !vals.isEmpty else { return nil }
        vals.sort()
        // 用靠近中位数偏小的值（指尖表面），更稳
        return vals[vals.count / 3]
    }

    /// 相机图像归一化坐标（变焦后，landscape 左上原点）→ 世界坐标
    func worldPoint(frame: ARFrame, depthMap: CVPixelBuffer, imageNormX nx: Float, imageNormY ny: Float) -> simd_float3? {
        guard let d = sampleDepth(depthMap: depthMap, camNormX: nx, camNormY: ny) else { return nil }
        let res = frame.camera.imageResolution
        let px = nx * Float(res.width)
        let py = ny * Float(res.height)
        let (fx, fy, cx, cy) = intrinsicsScaled(frame)
        let xc = (px - cx) / fx * d
        let yc = -(py - cy) / fy * d
        let zc = -d
        let world = frame.camera.transform * simd_float4(xc, yc, zc, 1)
        return simd_float3(world.x, world.y, world.z)
    }

    // MARK: - 深度预览图

    func updateDepthPreview(_ depthMap: CVPixelBuffer) {
        let now = Date()
        guard now.timeIntervalSince(lastDepthPreview) > 0.25 else { return }
        lastDepthPreview = now
        let buf = depthMap
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard let base = CVPixelBufferGetBaseAddress(buf) else {
            CVPixelBufferUnlockBaseAddress(buf, .readOnly)
            return
        }
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        let pw = 72
        let ph = Int(Double(pw) * Double(w) / Double(h))
        var pixels = [UInt8](repeating: 0, count: pw * ph)
        for py in 0..<ph {
            for px in 0..<pw {
                let lx = Int((Double(py) + 0.5) / Double(ph) * Double(w))
                let ly = Int((1.0 - (Double(px) + 0.5) / Double(pw)) * Double(h))
                guard lx >= 0, lx < w, ly >= 0, ly < h else { continue }
                let p = base.advanced(by: ly * bpr + lx * 4).assumingMemoryBound(to: Float32.self)
                let d = p.pointee
                let v: Float = (d.isFinite && d > 0.05 && d < 5) ? min(max((2.5 - d) / 2.2, 0), 1) * 255 : 0
                pixels[py * pw + px] = UInt8(v)
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, .readOnly)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cg = CGImage(width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 8,
                               bytesPerRow: pw, space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        let img = UIImage(cgImage: cg, scale: 1, orientation: .up)
        DispatchQueue.main.async { self.depthImage = img }
    }

    /// 取当前帧深度图：后置 LiDAR 用 sceneDepth/smoothed，前置原深感用 capturedDepthData 兜底
    func depthMapFor(_ frame: ARFrame) -> CVPixelBuffer? {
        if highPrecision, let d = frame.smoothedSceneDepth ?? frame.sceneDepth { return d.depthMap }
        if let d = frame.sceneDepth ?? frame.smoothedSceneDepth { return d.depthMap }
        if let cd = frame.capturedDepthData {
            let conv = cd.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
            return conv.depthDataMap
        }
        return nil
    }

    // MARK: - 帧回调

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        lastFrame = frame
        if let arView = arView, arView.bounds.size != .zero { viewSize = arView.bounds.size }
        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastFpsTime) >= 1.0 {
            let f = Double(frameCount) / now.timeIntervalSince(lastFpsTime)
            frameCount = 0
            lastFpsTime = now
            DispatchQueue.main.async { self.fps = f }
        }
        if calibrated { refreshCornerViews() }
        guard let depthMap = depthMapFor(frame) else { return }
        lastDepthMap = depthMap
        updateDepthPreview(depthMap)
        guard calibrated, sendEnabled else { return }
        if processing { return }
        processing = true
        let pixelBuffer = frame.capturedImage
        visionQueue.async { [weak self] in
            defer { self?.processing = false }
            self?.processHands(frame: frame, depthMap: depthMap, pixelBuffer: pixelBuffer)
        }
    }

    func processHands(frame: ARFrame, depthMap: CVPixelBuffer, pixelBuffer: CVPixelBuffer) {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer,
                                            orientation: currentFront ? .leftMirrored : .right,
                                            options: [:])
        do {
            try handler.perform([request])
        } catch {
            return
        }
        let results = request.results ?? []
        let size = viewSize
        let tips: [VNHumanHandPoseObservation.JointName] = [.indexTip, .middleTip, .ringTip, .littleTip, .thumbTip]
        struct Cand { var world: simd_float3; var dist: Float }
        var candMap: [String: Cand] = [:]
        var debugPts: [CGPoint] = []
        var minDist: Float = .greatestFiniteMagnitude
        for (hi, obs) in results.enumerated() {
            guard let pts = try? obs.recognizedPoints(.all) else { continue }
            for (ti, tip) in tips.enumerated() {
                guard let p = pts[tip], Float(p.confidence) > minConfidence else { continue }
                // Vision 归一化（竖屏，左下原点）→ 相机图像（横屏，左上原点，变焦后）
                let vx = Float(p.location.x), vy = Float(p.location.y)
                let nx = 1 - vy
                let ny = 1 - vx
                guard let w = worldPoint(frame: frame, depthMap: depthMap, imageNormX: nx, imageNormY: ny) else { continue }
                let dd = abs(simd_dot(w - planeOrigin, planeN))
                if dd < minDist { minDist = dd }
                candMap["\(hi):\(ti)"] = Cand(world: w, dist: dd)
                if let vp = projectToView(w, frame: frame, viewSize: size) { debugPts.append(vp) }
            }
        }
        let dbg = candMap.isEmpty ? "未检测到手" : String(format: "指尖距平面 %.1f cm（阈值 %.1f cm）", minDist * 100, enterDebug())
        DispatchQueue.main.async {
            self.candidateViews = debugPts
            self.debugInfo = dbg
        }

        let enter = touchEnter, exit = touchExit
        let maxF = maxFingers
        let nowTs = frame.timestamp
        let flipXNow = flipX, flipYNow = flipY
        let uu = simd_dot(planeU, planeU), vv = simd_dot(planeV, planeV)

        var touches: [(key: String, world: simd_float3, x: Float, y: Float)] = []
        var newTracked: [String: Tracked] = [:]
        let allKeys = Set(tracked.keys).union(candMap.keys)
        for key in allKeys {
            let prev = tracked[key]
            let cand = candMap[key]
            let ema: simd_float3
            if let c = cand {
                if let p = prev {
                    ema = p.ema * 0.5 + c.world * 0.5
                } else {
                    ema = c.world
                }
            } else {
                ema = prev?.ema ?? simd_float3(0, 0, 0)
            }
            let lastDown = prev?.lastDown ?? false
            var rawDown = false
            if let c = cand {
                let dist = abs(simd_dot(c.world - planeOrigin, planeN))
                rawDown = lastDown ? dist < exit : dist < enter
            } else {
                rawDown = false   // 本帧没检测到这只手/指尖 → 只有持续 50ms 才真正抬起
            }
            // 50ms 去抖：原始状态稳定保持 50ms 才生效
            var effDown = lastDown
            var pendRaw = prev?.pendingRaw
            var pendSince = prev?.pendingSince ?? 0
            // 双击优化：距上一次“有效单击”很近（<0.35s 且位置接近）时，按下确认时间缩短到 25ms，保证双击不被去抖拖慢
            var threshold: TimeInterval = 0.050
            if rawDown && !lastDown, let c = cand {
                if nowTs - lastTapEnd < 0.35 && simd_length(c.world - lastTapPos) < 0.06 {
                    threshold = 0.025
                }
            }
            if rawDown == lastDown {
                pendRaw = nil
            } else if pendRaw != rawDown {
                pendRaw = rawDown
                pendSince = nowTs
            } else if nowTs - pendSince >= threshold {
                effDown = rawDown
                pendRaw = nil
            }
            var sx = prev?.sx ?? 0
            var sy = prev?.sy ?? 0
            if let c = cand, effDown {
                let a = min(max(simd_dot(ema - planeOrigin, planeU) / uu, 0), 1)
                let b = min(max(simd_dot(ema - planeOrigin, planeV) / vv, 0), 1)
                sx = (prev?.sx ?? a) * 0.4 + a * 0.6
                sy = (prev?.sy ?? b) * 0.4 + b * 0.6
            }
            var fx = sx, fy = sy
            if flipXNow { fx = 1 - fx }
            if flipYNow { fy = 1 - fy }
            // 记录按下起点/判定单击（短按且几乎没移动）
            var downSince = prev?.downSince ?? 0
            var downPos = prev?.downPos ?? ema
            if effDown && !lastDown {
                downSince = nowTs
                downPos = ema
            }
            if !effDown && lastDown {
                let duration = nowTs - downSince
                let moved = simd_length(ema - downPos)
                if duration < 0.45 && moved < 0.05 {
                    lastTapEnd = nowTs
                    lastTapPos = downPos
                }
            }
            if effDown {
                touches.append((key, ema, fx, fy))
            }
            // 清理超过 0.6s 没再出现且已抬起的轨迹
            let seen = (cand != nil) ? nowTs : (prev?.lastSeen ?? nowTs)
            if effDown || (cand != nil) || (nowTs - seen < 0.6) {
                newTracked[key] = Tracked(ema: ema, lastDown: effDown, sx: sx, sy: sy,
                                          pendingRaw: pendRaw, pendingSince: pendSince, lastSeen: seen,
                                          downSince: downSince, downPos: downPos)
            }
        }
        tracked = newTracked

        touches.sort { $0.x < $1.x }
        if touches.count > maxF { touches = Array(touches.prefix(maxF)) }

        var usedIds = Set<Int>()
        var out: [TouchFinger] = []
        var newDown: [Int: (x: Float, y: Float, world: simd_float3)] = [:]
        for t in touches {
            var bestId: Int? = nil
            var bestDist: Float = 0.08
            for (id, old) in downFingers where !usedIds.contains(id) {
                let d = simd_length(old.world - t.world)
                if d < bestDist { bestDist = d; bestId = id }
            }
            let id: Int
            if let b = bestId {
                id = b
            } else {
                id = nextId
                nextId = (nextId + 1) % 10000
            }
            usedIds.insert(id)
            // 屏幕点反投影到预览位置用于画圈
            let worldScreen = planeOrigin + planeU * t.x + planeV * t.y
            let vp = projectToView(worldScreen, frame: frame, viewSize: size) ?? .zero
            out.append(TouchFinger(id: id, x: t.x, y: t.y, down: true, vx: vp.x, vy: vp.y))
            newDown[id] = (t.x, t.y, t.world)
        }
        downFingers = newDown
        emit(fingers: out)
    }

    func enterDebug() -> Float { max(touchEnter, 0.001) }

    func emit(fingers: [TouchFinger]) {
        DispatchQueue.main.async {
            self.fingers = fingers
            self.updateFingerNodes()
        }
        var arr: [[String: Any]] = []
        for f in fingers {
            arr.append(["id": f.id, "x": Double(f.x), "y": Double(f.y), "down": true])
        }
        let payload: [String: Any] = [
            "t": Int(Date().timeIntervalSince1970 * 1000),
            "fingers": arr
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            udp.send(data, host: host, port: UInt16(port))
        }
    }
}

/// 小圆球节点
func makeDot(radius: CGFloat, color: UIColor) -> SCNNode {
    let g = SCNSphere(radius: radius)
    let m = SCNMaterial()
    m.diffuse.contents = color
    m.lightingModel = .constant
    g.materials = [m]
    return SCNNode(geometry: g)
}
