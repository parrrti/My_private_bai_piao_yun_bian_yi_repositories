import Foundation
import ARKit
import Vision
import SceneKit
import CoreVideo
import UIKit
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

    // MARK: - 界面状态
    @Published var status: String = "点「标定屏幕」，然后依次点屏幕四角"
    @Published var calibProgress: Int = 0
    @Published var calibrated: Bool = false
    @Published var fingers: [TouchFinger] = []
    @Published var fps: Double = 0
    @Published var depthImage: UIImage?
    @Published var zoom: CGFloat = 1.0 {
        didSet { UserDefaults.standard.set(Double(zoom), forKey: "zoom") }
    }
    @Published var maxFingers: Int = 2 {
        didSet { UserDefaults.standard.set(maxFingers, forKey: "maxFingers") }
    }
    @Published var touchEnter: Float = 0.015
    @Published var touchExit: Float = 0.035
    @Published var sendEnabled: Bool = true

    let session = ARSession()
    weak var arView: ARSCNView?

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

    // 三维预览节点
    private var planeNodes: [SCNNode] = []
    private var fingerNodes: [SCNNode] = []
    private var cornerMarkNodes: [SCNNode] = []

    // 手指跟踪
    private struct Tracked { var ema: simd_float3; var lastDown: Bool }
    private var tracked: [String: Tracked] = [:]
    private var nextId = 0
    private var downFingers: [Int: (x: Float, y: Float, world: simd_float3)] = [:]

    private var lastFrame: ARFrame?
    private var frameCount = 0
    private var lastFpsTime = Date()
    private var lastDepthPreview = Date.distantPast
    private let visionQueue = DispatchQueue(label: "screentouch.vision")
    private var processing = false
    private var udp = UDPClient()

    override init() {
        let d = UserDefaults.standard
        host = d.string(forKey: "host") ?? "192.168.1.186"
        port = d.integer(forKey: "port") == 0 ? 5055 : d.integer(forKey: "port")
        super.init()
        maxFingers = d.integer(forKey: "maxFingers") == 0 ? 2 : d.integer(forKey: "maxFingers")
        let z = d.double(forKey: "zoom")
        zoom = z > 0 ? CGFloat(z) : 1.0
        for _ in 0..<10 {
            let s = makeDot(radius: 0.008, color: UIColor.cyan)
            s.isHidden = true
            fingerNodes.append(s)
        }
    }

    func setHost(_ h: String) { host = h }
    func setPort(_ p: Int) { port = p }
    func currentHost() -> String { host }
    func currentPort() -> Int { port }

    func attach(view: ARSCNView) {
        arView = view
        for n in fingerNodes { view.scene.rootNode.addChildNode(n) }
    }

    // MARK: - 会话

    func start() {
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            status = "这台设备不支持 LiDAR 深度（需要 Pro 机型）"
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = [.sceneDepth]
        config.planeDetection = [.vertical, .horizontal]
        config.worldAlignment = .gravity
        session.delegate = self
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    // MARK: - 标定

    func beginCalibration() {
        cornerWorld = []
        calibProgress = 0
        calibrated = false
        clearPlanePreview()
        status = "依次点屏幕四角：左上 → 右上 → 左下 → 右下"
    }

    func cancelCalibration() {
        cornerWorld = []
        calibProgress = 0
        calibrated = false
        clearPlanePreview()
        status = "已取消标定"
    }

    /// 把 AR 视图上的点击点转成世界坐标，存为屏幕角点
    func addCalibrationTap(viewPoint: CGPoint, viewSize: CGSize) {
        guard cornerWorld.count < 4 else { return }
        // 缩放是 SwiftUI 的 scaleEffect，UIKit 报上来的 viewPoint 已经是在未缩放坐标里的
        let unzoom = viewPoint
        guard let frame = lastFrame else {
            status = "相机还没就绪，等一下再点"
            return
        }

        // 1) 先用 ARKit 射线命中屏幕平面（LiDAR 下不需要先检测到平面）
        var world: simd_float3?
        if let view = arView {
            let alignments: [ARRaycastQuery.TargetAlignment] = [.vertical, .any]
            for al in alignments {
                if let q = session.raycastQuery(from: unzoom, allowing: .estimatedPlane, alignment: al),
                   let hit = session.raycast(q).first {
                    let t = hit.worldTransform
                    world = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
                    break
                }
            }
        }

        // 2) 退路：深度反投影
        if world == nil, let depth = frame.sceneDepth {
            let t = frame.displayTransform(for: .portrait, viewportSize: viewSize).inverted()
            let norm = unzoom.applying(t)
            if norm.x.isFinite, norm.y.isFinite, norm.x >= 0, norm.x <= 1, norm.y >= 0, norm.y <= 1 {
                world = worldPoint(frame: frame, depth: depth,
                                   imageNormX: Float(norm.x), imageNormY: Float(norm.y))
            }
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

    private func finishCalibration() {
        let tl = cornerWorld[0], tr = cornerWorld[1], bl = cornerWorld[2], br = cornerWorld[3]
        let u = tr - tl
        let v = bl - tl
        let n = simd_cross(u, v)
        let lu = simd_length(u), lv = simd_length(v), ln = simd_length(n)
        guard lu > 0.05, lv > 0.05, ln > 0.0001 else {
            status = "四角点得不对（太近或斜了），重新标定"
            cornerWorld = []
            calibProgress = 0
            clearPlanePreview()
            return
        }
        planeOrigin = tl
        planeU = u
        planeV = v
        planeN = n / ln
        let check = abs(simd_dot(br - tl, planeN))
        calibrated = true
        tracked.removeAll()
        addPlanePreview()
        status = String(format: "屏幕已锁定：%.0f×%.0f cm，右下误差 %.1f cm", lu * 100, lv * 100, check * 100)
    }

    // MARK: - 三维预览

    private func addCornerMark(_ p: simd_float3) {
        guard let scene = arView?.scene else { return }
        let node = makeDot(radius: 0.01, color: UIColor.systemYellow)
        node.simdPosition = p
        scene.rootNode.addChildNode(node)
        cornerMarkNodes.append(node)
    }

    private func clearPlanePreview() {
        for n in planeNodes { n.removeFromParentNode() }
        for n in cornerMarkNodes { n.removeFromParentNode() }
        planeNodes.removeAll()
        cornerMarkNodes.removeAll()
    }

    private func addPlanePreview() {
        guard let scene = arView?.scene, cornerWorld.count == 4 else { return }
        clearPlanePreview()
        let tl = cornerWorld[0], tr = cornerWorld[1], bl = cornerWorld[2], br = cornerWorld[3]

        // 半透明屏幕面板
        let vertices: [SCNVector3] = [v3(tl), v3(tr), v3(bl), v3(br)]
        let quad = SCNNode(geometry: quadGeometry(vertices))
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor.cyan.withAlphaComponent(0.22)
        mat.isDoubleSided = true
        mat.lightingModel = .constant
        quad.geometry?.materials = [mat]
        scene.rootNode.addChildNode(quad)
        planeNodes.append(quad)

        // 边框四条线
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

    private func v3(_ p: simd_float3) -> SCNVector3 { SCNVector3(p.x, p.y, p.z) }

    private func quadGeometry(_ verts: [SCNVector3]) -> SCNGeometry {
        let src = SCNGeometrySource(vertices: verts)
        let idx: [Int32] = [0, 1, 2, 1, 3, 2]
        let el = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        return SCNGeometry(sources: [src], elements: [el])
    }

    private func lineGeometry(_ a: SCNVector3, _ b: SCNVector3) -> SCNGeometry {
        let src = SCNGeometrySource(vertices: [a, b])
        let el = SCNGeometryElement(indices: [Int32(0), Int32(1)], primitiveType: .line)
        return SCNGeometry(sources: [src], elements: [el])
    }

    private func updateFingerNodes() {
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

    // MARK: - 深度预览图

    private func updateDepthPreview(_ depth: ARDepthData) {
        let now = Date()
        guard now.timeIntervalSince(lastDepthPreview) > 0.25 else { return }
        lastDepthPreview = now
        let buf = depth.depthMap
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        let w = CVPixelBufferGetWidth(buf)
        let h = CVPixelBufferGetHeight(buf)
        guard let base = CVPixelBufferGetBaseAddress(buf) else {
            CVPixelBufferUnlockBaseAddress(buf, .readOnly)
            return
        }
        let bpr = CVPixelBufferGetBytesPerRow(buf)
        // 转成竖屏小图：竖屏宽 72，高按比例
        let pw = 72
        let ph = Int(Double(pw) * Double(w) / Double(h))
        var pixels = [UInt8](repeating: 0, count: pw * ph)
        for py in 0..<ph {
            for px in 0..<pw {
                // 竖屏像素 → 横向深度图（顺时针转 90°）
                let lx = Int((Double(py) + 0.5) / Double(ph) * Double(w))
                let ly = Int((1.0 - (Double(px) + 0.5) / Double(pw)) * Double(h))
                guard lx >= 0, lx < w, ly >= 0, ly < h else { continue }
                let p = base.advanced(by: ly * bpr + lx * 4).assumingMemoryBound(to: Float32.self)
                let d = p.pointee
                var v: Float
                if d.isFinite, d > 0.05, d < 5 {
                    v = min(max((2.5 - d) / 2.2, 0), 1) * 255
                } else {
                    v = 0
                }
                pixels[py * pw + px] = UInt8(v)
            }
        }
        CVPixelBufferUnlockBaseAddress(buf, .readOnly)
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let cg = CGImage(width: pw, height: ph, bitsPerComponent: 8, bitsPerPixel: 8,
                         bytesPerRow: pw, space: CGColorSpaceCreateDeviceGray(),
                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        if let cg = cg {
            let img = UIImage(cgImage: cg, scale: 1, orientation: .up)
            DispatchQueue.main.async { self.depthImage = img }
        }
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
        guard let depth = frame.sceneDepth else { return }
        updateDepthPreview(depth)
        guard calibrated, sendEnabled else { return }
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
                let vx = Float(p.location.x), vy = Float(p.location.y)
                let nx = 1 - vy
                let ny = 1 - vx
                guard let w = worldPoint(frame: frame, depth: depth, imageNormX: nx, imageNormY: ny) else { continue }
                candidates.append((key: "\(hi):\(ti)", world: w, conf: Float(p.confidence)))
            }
        }

        let enter = touchEnter, exit = touchExit
        let maxF = maxFingers

        var touches: [(key: String, world: simd_float3, x: Float, y: Float)] = []
        var newTracked: [String: Tracked] = [:]
        for c in candidates {
            let rel = c.world - planeOrigin
            let dist = abs(simd_dot(rel, planeN))
            let prev = tracked[c.key]
            let ema = prev.map { $0.ema * 0.5 + c.world * 0.5 } ?? c.world
            let wasDown = prev?.lastDown ?? false
            let isDown = wasDown ? dist < exit : dist < enter
            newTracked[c.key] = Tracked(ema: ema, lastDown: isDown)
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
            out.append(TouchFinger(id: id, x: t.x, y: t.y, down: true))
            newDown[id] = (t.x, t.y, t.world)
        }
        downFingers = newDown
        emit(fingers: out)
    }

    private func emit(fingers: [TouchFinger]) {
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
private func makeDot(radius: CGFloat, color: UIColor) -> SCNNode {
    let g = SCNSphere(radius: radius)
    let m = SCNMaterial()
    m.diffuse.contents = color
    m.lightingModel = .constant
    g.materials = [m]
    return SCNNode(geometry: g)
}
