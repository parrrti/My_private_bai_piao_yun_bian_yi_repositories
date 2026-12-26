import Foundation
import ARKit
import Vision
import CoreVideo
import simd
import Combine

/// 一根手指（屏幕归一化坐标，0..1，左上角为原点）
struct TouchFinger: Identifiable, Equatable {
    let id: Int
    var x: Float
    var y: Float
    var down: Bool
}

final class TouchEngine: NSObject, ObservableObject, ARSessionDelegate {

    // MARK: - 设置（可在界面里改，存 UserDefaults）
    @Published var status: String = "点「标定屏幕」，然后依次点屏幕四角"
    @Published var calibrating: Bool = false
    @Published var calibProgress: Int = 0
    @Published var calibrated: Bool = false
    @Published var fingers: [TouchFinger] = []
    @Published var fps: Double = 0
    @Published var maxFingers: Int = 2 {
        didSet { UserDefaults.standard.set(maxFingers, forKey: "maxFingers") }
    }
    @Published var touchEnter: Float = 0.015   // 判定“碰到”的距离阈值（米）
    @Published var touchExit: Float = 0.035    // 判定“离开”的距离阈值（米）
    @Published var sendEnabled: Bool = true

    let session = ARSession()

    private var host: String {
        didSet { UserDefaults.standard.set(host, forKey: "host") }
    }
    private var port: Int {
        didSet { UserDefaults.standard.set(port, forKey: "port") }
    }

    // 标定平面
    private var cornerWorld: [simd_float3] = []
    private var planeOrigin: simd_float3 = .zero
    private var planeU: simd_float3 = .zero
    private var planeV: simd_float3 = .zero
    private var planeN: simd_float3 = .zero

    // 手指跟踪
    private struct Tracked { var pos: simd_float3; var ema: simd_float3; var lastDown: Bool; var lastSeen: Int }
    private var tracked: [String: Tracked] = [:]   // key: "handIdx:tipslot"
    private var nextId = 0
    private var downFingers: [Int: (x: Float, y: Float, world: simd_float3)] = [:]

    // 每帧图像分辨率（landscape）
    private var lastFrame: ARFrame?
    private var frameCount = 0
    private var lastFpsTime = Date()
    private let visionQueue = DispatchQueue(label: "screentouch.vision")
    private var processing = false
    private var udp = UDPClient()

    override init() {
        let d = UserDefaults.standard
        host = d.string(forKey: "host") ?? "192.168.1.186"
        port = d.integer(forKey: "port") == 0 ? 5055 : d.integer(forKey: "port")
        super.init()
        maxFingers = d.integer(forKey: "maxFingers") == 0 ? 2 : d.integer(forKey: "maxFingers")
    }

    func setHost(_ h: String) { host = h }
    func setPort(_ p: Int) { port = p }
    func currentHost() -> String { host }
    func currentPort() -> Int { port }

    // MARK: - 会话

    func start() {
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            status = "这台设备不支持 LiDAR 深度（需要 Pro 机型）"
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = [.sceneDepth]
        config.planeDetection = []
        config.worldAlignment = .gravity
        session.delegate = self
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    func pause() { session.pause() }

    // MARK: - 标定

    func beginCalibration() {
        cornerWorld = []
        calibProgress = 0
        calibrating = true
        calibrated = false
        status = "依次点屏幕四角：左上 → 右上 → 左下 → 右下"
    }

    /// 把 AR 视图上的点击点转成世界坐标，存为屏幕角点
    func addCalibrationTap(viewPoint: CGPoint, viewSize: CGSize) {
        guard calibrating, cornerWorld.count < 4 else { return }
        guard let frame = lastFrame, let depth = frame.sceneDepth else {
            status = "还没拿到深度，等一下再点"
            return
        }
        // viewport 点 → 相机图像归一化坐标
        let t = frame.displayTransform(for: .portrait, viewportSize: viewSize).inverted()
        let norm = viewPoint.applying(t)
        guard norm.x.isFinite, norm.y.isFinite, norm.x >= 0, norm.x <= 1, norm.y >= 0, norm.y <= 1 else {
            status = "点到屏幕外了，重试"
            return
        }
        guard let p = worldPoint(frame: frame,
                                 depth: depth,
                                 imageNormX: Float(norm.x),
                                 imageNormY: Float(norm.y)) else {
            status = "这个点深度读数无效，换个位置点"
            return
        }
        cornerWorld.append(p)
        calibProgress = cornerWorld.count
        status = "已记录 \(calibProgress)/4"
        if cornerWorld.count == 4 {
            finishCalibration()
        }
    }

    private func finishCalibration() {
        let tl = cornerWorld[0], tr = cornerWorld[1], bl = cornerWorld[2], br = cornerWorld[3]
        let u = tr - tl
        let v = bl - tl
        let n = simd_cross(u, v)
        let lu = simd_length(u), lv = simd_length(v), ln = simd_length(n)
        guard lu > 0.05, lv > 0.05, ln > 0.0001 else {
            status = "四角太近或没点对，重新标定"
            calibrating = false
            return
        }
        planeOrigin = tl
        planeU = u
        planeV = v
        planeN = n / ln
        // 校验：右下角应该几乎在平面上（1cm 内）
        let check = abs(simd_dot(br - tl, planeN))
        calibrating = false
        calibrated = true
        status = String(format: "已标定，屏幕约 %.0f×%.0f cm，右下误差 %.1f cm", lu * 100, lv * 100, check * 100)
        tracked.removeAll()
    }

    // MARK: - 深度采样 / 反投影

    private func sampleDepth(depth: ARDepthData, nx: Float, ny: Float) -> Float? {
        let buf = depth.depthMap
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard let base = CVPixelBufferGetBaseAddress(buf) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        let cx = Int(nx * Float(w))
        let cy = Int(ny * Float(h))
        var vals: [Float] = []
        for dy in -1...1 {
            for dx in -1...1 {
                let x = cx + dx, y = cy + dy
                guard x >= 0, x < w, y >= 0, y < h else { continue }
                let p = base.advanced(by: y * bpr + x * 4).assumingMemoryBound(to: Float32.self)
                let d = p.pointee
                if d.isFinite, d > 0.05, d < 10 { vals.append(d) }
            }
        }
        guard !vals.isEmpty else { return nil }
        vals.sort()
        return vals[vals.count / 2]
    }

    /// 相机图像归一化坐标（landscape，左上原点）→ 世界坐标
    private func worldPoint(frame: ARFrame, depth: ARDepthData, imageNormX nx: Float, imageNormY ny: Float) -> simd_float3? {
        guard let d = sampleDepth(depth: depth, nx: nx, ny: ny) else { return nil }
        let res = frame.camera.imageResolution
        let px = nx * Float(res.width)
        let py = ny * Float(res.height)
        let k = frame.camera.intrinsics
        let fx = k[0][0], fy = k[1][1], cx = k[2][0], cy = k[2][1]
        let xc = (px - cx) / fx * d
        let yc = -(py - cy) / fy * d
        let zc = -d
        let world = frame.camera.transform * simd_float4(xc, yc, zc, 1)
        return simd_float3(world.x, world.y, world.z)
    }

    // MARK: - 帧回调

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        lastFrame = frame
        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastFpsTime) >= 1.0 {
            fps = Double(frameCount) / now.timeIntervalSince(lastFpsTime)
            frameCount = 0
            lastFpsTime = now
        }
        guard calibrated, sendEnabled, let depth = frame.sceneDepth else { return }
        if processing { return }
        processing = true
        let pixelBuffer = frame.capturedImage
        visionQueue.async { [weak self] in
            defer { self?.processing = false }
            self?.processHands(frame: frame, depth: depth, pixelBuffer: pixelBuffer)
        }
    }

    private func processHands(frame: ARFrame, depth: ARDepthData, pixelBuffer: CVPixelBuffer) {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .right, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return
        }
        guard let results = request.results, !results.isEmpty else {
            DispatchQueue.main.async {
                self.tracked.removeAll()
                self.emit(fingers: [])
            }
            return
        }

        let tips: [VNHumanHandPoseObservation.JointName] = [.indexTip, .middleTip, .ringTip, .littleTip, .thumbTip]
        var candidates: [(key: String, world: simd_float3, conf: Float)] = []
        for (hi, obs) in results.enumerated() {
            guard let pts = try? obs.recognizedPoints(.all) else { continue }
            for (ti, tip) in tips.enumerated() {
                guard let p = pts[tip], p.confidence > 0.3 else { continue }
                // Vision 归一化坐标（portrait，左下原点）→ 相机图像（landscape，左上原点）
                let vx = Float(p.location.x), vy = Float(p.location.y)
                let nx = 1 - vy
                let ny = 1 - vx
                guard let w = worldPoint(frame: frame, depth: depth, imageNormX: nx, imageNormY: ny) else { continue }
                candidates.append((key: "\(hi):\(ti)", world: w, conf: Float(p.confidence)))
            }
        }

        let enter = touchEnter, exit = touchExit
        let maxF = maxFingers

        // 计算每根指尖到屏幕平面的距离，做迟滞判定
        var touches: [(key: String, world: simd_float3, x: Float, y: Float)] = []
        var newTracked: [String: Tracked] = [:]
        for c in candidates {
            let rel = c.world - planeOrigin
            let dist = abs(simd_dot(rel, planeN))
            let prev = tracked[c.key]
            let ema = prev.map { $0.ema * 0.5 + c.world * 0.5 } ?? c.world
            let wasDown = prev?.lastDown ?? false
            let isDown = wasDown ? dist < exit : dist < enter
            newTracked[c.key] = Tracked(pos: c.world, ema: ema, lastDown: isDown, lastSeen: 0)
            if isDown {
                let uu = simd_dot(planeU, planeU), vv = simd_dot(planeV, planeV)
                let a = simd_dot(ema - planeOrigin, planeU) / uu
                let b = simd_dot(ema - planeOrigin, planeV) / vv
                if a >= -0.05, a <= 1.05, b >= -0.05, b <= 1.05 {
                    touches.append((c.key, ema, min(max(a, 0), 1), min(max(b, 0), 1)))
                }
            }
        }
        tracked = newTracked

        // 按 x 排序，最多 maxFingers 根
        touches.sort { $0.x < $1.x }
        if touches.count > maxF { touches = Array(touches.prefix(maxF)) }

        // 稳定 id：按上一帧最近位置匹配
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
            out.append(TouchFinger(id: id, x: t.x, y: t.y, down: true))
            newDown[id] = (t.x, t.y, t.world)
        }
        downFingers = newDown
        emit(fingers: out)
    }

    private func emit(fingers: [TouchFinger]) {
        DispatchQueue.main.async {
            self.fingers = fingers
        }
        // 发 UDP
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
