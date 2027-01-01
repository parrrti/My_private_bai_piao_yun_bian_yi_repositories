import Foundation
import Metal
import CoreVideo
import Vision
import simd

/// 手机本地小模型：2 层 MLP（30 特征：14 深度 + 8 RGB + 8 手指识别 → 24 隐藏 → 3 输出：接触概率、屏幕 x、屏幕 y）
/// 训练用 Metal compute shader 在 iPhone GPU 上做 SGD；推理在 CPU 上用同一份权重。
final class LocalAIModel {
    static let F = 30
    static let H = 24
    static let O = 3

    private var device: MTLDevice?
    private var queue: MTLCommandQueue?
    private var pipeline: MTLComputePipelineState?

    var w1: [Float]
    var b1: [Float]
    var w2: [Float]
    var b2: [Float]

    init() {
        w1 = [Float](repeating: 0, count: LocalAIModel.F * LocalAIModel.H)
        b1 = [Float](repeating: 0, count: LocalAIModel.H)
        w2 = [Float](repeating: 0, count: LocalAIModel.H * LocalAIModel.O)
        b2 = [Float](repeating: 0, count: LocalAIModel.O)
        // 固定种子小随机初始化
        var seed: UInt32 = 123456789
        func rnd() -> Float {
            seed = seed &* 1664525 &+ 1013904223
            return (Float(seed & 0xFFFF) / 65535.0 - 0.5) * 0.6
        }
        for i in 0..<w1.count { w1[i] = rnd() }
        for i in 0..<b1.count { b1[i] = 0 }
        for i in 0..<w2.count { w2[i] = rnd() }
        for i in 0..<b2.count { b2[i] = 0 }
        loadWeights()
        setupMetal()
    }

    private func setupMetal() {
        guard let dev = MTLCreateSystemDefaultDevice(), let q = dev.makeCommandQueue() else { return }
        device = dev
        queue = q
        let src = LocalAIModel.metalSource
        guard let lib = try? dev.makeLibrary(source: src, options: nil),
              let fn = lib.makeFunction(name: "train_kernel") else { return }
        pipeline = try? dev.makeComputePipelineState(function: fn)
    }

    var hasMetal: Bool { pipeline != nil }

    /// 训练；返回最后平均 loss
    func train(xs: [[Float]], targets: [[Float]], epochs: Int) -> Float {
        let n = min(xs.count, targets.count)
        guard n > 0 else { return -1 }
        if let dev = device, let queue = queue, let pipeline = pipeline {
            var xFlat = [Float](repeating: 0, count: n * LocalAIModel.F)
            var yFlat = [Float](repeating: 0, count: n * LocalAIModel.O)
            for i in 0..<n {
                for j in 0..<LocalAIModel.F { xFlat[i * LocalAIModel.F + j] = xs[i].count > j ? xs[i][j] : 0 }
                for j in 0..<LocalAIModel.O { yFlat[i * LocalAIModel.O + j] = targets[i].count > j ? targets[i][j] : 0 }
            }
            let xBuf = dev.makeBuffer(bytes: xFlat, length: xFlat.count * 4, options: .storageModeShared)!
            let yBuf = dev.makeBuffer(bytes: yFlat, length: yFlat.count * 4, options: .storageModeShared)!
            let w1Buf = dev.makeBuffer(bytes: w1, length: w1.count * 4, options: .storageModeShared)!
            let b1Buf = dev.makeBuffer(bytes: b1, length: b1.count * 4, options: .storageModeShared)!
            let w2Buf = dev.makeBuffer(bytes: w2, length: w2.count * 4, options: .storageModeShared)!
            let b2Buf = dev.makeBuffer(bytes: b2, length: b2.count * 4, options: .storageModeShared)!
            var nn: Int32 = Int32(n)
            var ep: Int32 = Int32(max(10, epochs))
            var lr: Float = 0.06
            let outBuf = dev.makeBuffer(length: 4, options: .storageModeShared)!
            guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else { return -1 }
            enc.setComputePipelineState(pipeline)
            enc.setBuffer(xBuf, offset: 0, index: 0)
            enc.setBuffer(yBuf, offset: 0, index: 1)
            enc.setBuffer(w1Buf, offset: 0, index: 2)
            enc.setBuffer(b1Buf, offset: 0, index: 3)
            enc.setBuffer(w2Buf, offset: 0, index: 4)
            enc.setBuffer(b2Buf, offset: 0, index: 5)
            enc.setBytes(&nn, length: 4, index: 6)
            enc.setBytes(&ep, length: 4, index: 7)
            enc.setBytes(&lr, length: 4, index: 8)
            enc.setBuffer(outBuf, offset: 0, index: 9)
            enc.dispatchThreads(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            enc.endEncoding()
            cmd.commit()
            cmd.waitUntilCompleted()
            let p1 = w1Buf.contents().bindMemory(to: Float.self, capacity: w1.count)
            let p2 = b1Buf.contents().bindMemory(to: Float.self, capacity: b1.count)
            let p3 = w2Buf.contents().bindMemory(to: Float.self, capacity: w2.count)
            let p4 = b2Buf.contents().bindMemory(to: Float.self, capacity: b2.count)
            for i in 0..<w1.count { w1[i] = p1[i] }
            for i in 0..<b1.count { b1[i] = p2[i] }
            for i in 0..<w2.count { w2[i] = p3[i] }
            for i in 0..<b2.count { b2[i] = p4[i] }
            let loss = outBuf.contents().load(as: Float.self)
            saveWeights()
            return loss
        }
        // Metal 不可用时退回 CPU SGD
        return trainCPU(xs: xs, targets: targets, epochs: epochs)
    }

    private func trainCPU(xs: [[Float]], targets: [[Float]], epochs: Int) -> Float {
        let n = min(xs.count, targets.count)
        let lr: Float = 0.05
        var lastLoss: Float = 0
        for _ in 0..<max(10, epochs) {
            var epochLoss: Float = 0
            for s in 0..<n {
                let x = xs[s]
                let y = targets[s]
                var h = [Float](repeating: 0, count: LocalAIModel.H)
                for j in 0..<LocalAIModel.H {
                    var sum = b1[j]
                    for i in 0..<LocalAIModel.F { sum += (x.count > i ? x[i] : 0) * w1[i * LocalAIModel.H + j] }
                    h[j] = max(0, sum)
                }
                var oz = [Float](repeating: 0, count: 3)
                for k in 0..<3 {
                    var sum = b2[k]
                    for j in 0..<LocalAIModel.H { sum += h[j] * w2[j * 3 + k] }
                    oz[k] = sum
                }
                let p = 1 / (1 + exp(-oz[0]))
                let at = y.count > 1 ? y[1] : 0.5
                let bt = y.count > 2 ? y[2] : 0.5
                let yt = y.count > 0 ? y[0] : 0
                let w: Float = yt > 0.5 ? 3 : 1
                var g = [Float](repeating: 0, count: 3)
                g[0] = (p - yt) * w
                g[1] = yt > 0.5 ? (oz[1] - at) * 2 : 0
                g[2] = yt > 0.5 ? (oz[2] - bt) * 2 : 0
                epochLoss += -((yt > 0.5 ? log(max(p, 1e-5)) : log(max(1 - p, 1e-5))))
                var dh = [Float](repeating: 0, count: LocalAIModel.H)
                for j in 0..<LocalAIModel.H {
                    for k in 0..<3 { dh[j] += w2[j * 3 + k] * g[k] }
                }
                for j in 0..<LocalAIModel.H {
                    for k in 0..<3 { w2[j * 3 + k] -= lr * h[j] * g[k] }
                    b2[0] -= lr * g[0]; b2[1] -= lr * g[1]; b2[2] -= lr * g[2]
                }
                for j in 0..<LocalAIModel.H {
                    if h[j] <= 0 { continue }
                    for i in 0..<LocalAIModel.F { w1[i * LocalAIModel.H + j] -= lr * (x.count > i ? x[i] : 0) * dh[j] }
                    b1[j] -= lr * dh[j]
                }
            }
            lastLoss = epochLoss / Float(max(1, n))
        }
        saveWeights()
        return lastLoss
    }

    func predict(_ x: [Float]) -> (p: Float, x: Float, y: Float) {
        var h = [Float](repeating: 0, count: LocalAIModel.H)
        for j in 0..<LocalAIModel.H {
            var sum = b1[j]
            for i in 0..<LocalAIModel.F { sum += (x.count > i ? x[i] : 0) * w1[i * LocalAIModel.H + j] }
            h[j] = max(0, sum)
        }
        var oz = [Float](repeating: 0, count: 3)
        for k in 0..<3 {
            var sum = b2[k]
            for j in 0..<LocalAIModel.H { sum += h[j] * w2[j * 3 + k] }
            oz[k] = sum
        }
        let p = 1 / (1 + exp(-max(-30, min(30, oz[0]))))
        return (p, min(max(oz[1], 0), 1), min(max(oz[2], 0), 1))
    }

    private func saveWeights() {
        let d = UserDefaults.standard
        d.set(w1, forKey: "ai_w1"); d.set(b1, forKey: "ai_b1")
        d.set(w2, forKey: "ai_w2"); d.set(b2, forKey: "ai_b2")
        d.set(true, forKey: "ai_has_weights")
    }

    private func loadWeights() {
        let d = UserDefaults.standard
        guard d.bool(forKey: "ai_has_weights") else { return }
        if let a = d.array(forKey: "ai_w1") as? [Float], a.count == w1.count { w1 = a }
        if let a = d.array(forKey: "ai_b1") as? [Float], a.count == b1.count { b1 = a }
        if let a = d.array(forKey: "ai_w2") as? [Float], a.count == w2.count { w2 = a }
        if let a = d.array(forKey: "ai_b2") as? [Float], a.count == b2.count { b2 = a }
    }

    static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;
    constant int F = 30;
    constant int HID = 24;
    kernel void train_kernel(device const float* X [[buffer(0)]],
                             device const float* Y [[buffer(1)]],
                             device float* W1 [[buffer(2)]],
                             device float* B1 [[buffer(3)]],
                             device float* W2 [[buffer(4)]],
                             device float* B2 [[buffer(5)]],
                             constant int& N [[buffer(6)]],
                             constant int& EPOCHS [[buffer(7)]],
                             constant float& LR [[buffer(8)]],
                             device float* OUT [[buffer(9)]],
                             uint tid [[thread_position_in_grid]]) {
        if (tid != 0) return;
        float x[F];
        float h[HID];
        float dh[HID];
        float g[3];
        float lastLoss = 0.0f;
        for (int ep = 0; ep < EPOCHS; ep++) {
            float epochLoss = 0.0f;
            for (int n = 0; n < N; n++) {
                for (int i = 0; i < F; i++) x[i] = X[n * F + i];
                for (int j = 0; j < HID; j++) {
                    float s = B1[j];
                    for (int i = 0; i < F; i++) s += x[i] * W1[i * HID + j];
                    h[j] = s > 0.0f ? s : 0.0f;
                    dh[j] = 0.0f;
                }
                float oz0 = B2[0], oz1 = B2[1], oz2 = B2[2];
                for (int j = 0; j < HID; j++) {
                    oz0 += h[j] * W2[j * 3 + 0];
                    oz1 += h[j] * W2[j * 3 + 1];
                    oz2 += h[j] * W2[j * 3 + 2];
                }
                float p = 1.0f / (1.0f + exp(-clamp(oz0, -30.0f, 30.0f)));
                float yt = Y[n * 3 + 0];
                float at = Y[n * 3 + 1];
                float bt = Y[n * 3 + 2];
                float w = yt > 0.5f ? 3.0f : 1.0f;
                g[0] = (p - yt) * w;
                g[1] = yt > 0.5f ? (oz1 - at) * 2.0f : 0.0f;
                g[2] = yt > 0.5f ? (oz2 - bt) * 2.0f : 0.0f;
                epochLoss += -log(max(yt > 0.5f ? p : (1.0f - p), 1e-5f));
                for (int j = 0; j < HID; j++) {
                    dh[j] = W2[j * 3 + 0] * g[0] + W2[j * 3 + 1] * g[1] + W2[j * 3 + 2] * g[2];
                }
                for (int k = 0; k < 3; k++) {
                    for (int j = 0; j < HID; j++) W2[j * 3 + k] -= LR * h[j] * g[k];
                    B2[k] -= LR * g[k];
                }
                for (int j = 0; j < HID; j++) {
                    if (h[j] <= 0.0f) continue;
                    for (int i = 0; i < F; i++) W1[i * HID + j] -= LR * x[i] * dh[j];
                    B1[j] -= LR * dh[j];
                }
            }
            lastLoss = epochLoss / float(max(N, 1));
        }
        OUT[0] = lastLoss;
    }
    """
}

// MARK: - TouchEngine 的 AI 功能

extension TouchEngine {
    static let aiFeatureDim = LocalAIModel.F

    /// 从当前深度图 + RGB 彩色图 + Vision 手指关键点提取 30 维特征（用 PC 同步来的屏幕平面 + 镜像坐标）
    func aiExtractFeatures(depthMap: CVPixelBuffer, colorMap: CVPixelBuffer? = nil) -> [Float] {
        var f = [Float](repeating: 0, count: LocalAIModel.F)
        f[5] = 0.5; f[6] = 0.5
        guard let pl = aiPlane else { return f }
        let dw = CVPixelBufferGetWidth(depthMap), dh = CVPixelBufferGetHeight(depthMap)
        guard dw > 0 else { return f }
        if frontSize == .zero { frontSize = CGSize(width: dw, height: dh) }
        if frontIntrinsics.cx == 0 { frontSetupIntrinsics(width: dw, height: dh) }
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return f }
        let bpr = CVPixelBufferGetBytesPerRow(depthMap)
        let step = 5
        let gw = max(1, dw / step), gh = max(1, dh / step)
        var mask = [Bool](repeating: false, count: gw * gh)
        var sds = [Float](repeating: 0, count: gw * gh)
        var ds = [Float](repeating: 0, count: gw * gh)
        for gy in 0..<gh {
            let py = min(dh - 1, gy * step + step / 2)
            let ny = (Float(py) + 0.5) / Float(dh)
            for gx in 0..<gw {
                let px = min(dw - 1, gx * step + step / 2)
                let p = base.advanced(by: py * bpr + px * 4).assumingMemoryBound(to: Float32.self)
                let d = p.pointee
                if !d.isFinite || d < 0.05 || d > 3.0 { continue }
                let nx = (Float(px) + 0.5) / Float(dw)
                let raw = frontUnproject(nx: nx, ny: ny, d: d)
                let w = simd_float3(-raw.x, raw.y, raw.z)  // 与服务端镜像坐标一致
                let rel = w - pl.o
                let sd = simd_dot(rel, pl.n) * pl.camSide
                if sd <= pl.enter || sd >= pl.enter + pl.zone { continue }
                let a = simd_dot(rel, pl.u) / pl.uu
                let b = simd_dot(rel, pl.v) / pl.vv
                if a < -0.03 || a > 1.03 || b < -0.03 || b > 1.03 { continue }
                let idx = gy * gw + gx
                mask[idx] = true
                sds[idx] = sd
                ds[idx] = d
            }
        }
        // 取最大连通团
        var visited = [Bool](repeating: false, count: gw * gh)
        var best: [Int] = []
        for i in 0..<(gw * gh) where mask[i] && !visited[i] {
            var stack = [i]
            visited[i] = true
            var comp: [Int] = []
            while let cur = stack.popLast() {
                comp.append(cur)
                let cy = cur / gw, cx = cur % gw
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let xx = cx + dx, yy = cy + dy
                    if xx < 0 || xx >= gw || yy < 0 || yy >= gh { continue }
                    let ni = yy * gw + xx
                    if mask[ni] && !visited[ni] { visited[ni] = true; stack.append(ni) }
                }
            }
            if comp.count > best.count { best = comp }
        }
        guard !best.isEmpty else { return f }
        var sumSd: Float = 0, minSd: Float = 9, maxSd: Float = -9
        var sumA: Float = 0, sumB: Float = 0
        var sumCnx: Float = 0, sumCny: Float = 0
        var minA: Float = 9, maxA: Float = -9, minB: Float = 9, maxB: Float = -9
        var sumD: Float = 0, sumD2: Float = 0
        for idx in best {
            let gy = idx / gw, gx = idx % gw
            let px = min(dw - 1, gx * step + step / 2)
            let py = min(dh - 1, gy * step + step / 2)
            let nx = (Float(px) + 0.5) / Float(dw)
            let ny = (Float(py) + 0.5) / Float(dh)
            sumCnx += nx; sumCny += ny
            let w = simd_float3(-frontUnproject(nx: nx, ny: ny, d: ds[idx]).x,
                                frontUnproject(nx: nx, ny: ny, d: ds[idx]).y, ds[idx])
            let rel = w - pl.o
            let a = simd_dot(rel, pl.u) / pl.uu
            let b = simd_dot(rel, pl.v) / pl.vv
            let sd = sds[idx]
            sumSd += sd; minSd = min(minSd, sd); maxSd = max(maxSd, sd)
            sumA += a; sumB += b
            minA = min(minA, a); maxA = max(maxA, a)
            minB = min(minB, b); maxB = max(maxB, b)
            sumD += ds[idx]; sumD2 += ds[idx] * ds[idx]
        }
        let cnt = Float(best.count)
        let a = sumA / cnt, b = sumB / cnt
        let fx = pl.flipX ? 1 - a : a
        let fy = pl.flipY ? 1 - b : b
        let fx0 = pl.flipX ? 1 - maxA : minA
        let fx1 = pl.flipX ? 1 - minA : maxA
        let fy0 = pl.flipY ? 1 - maxB : minB
        let fy1 = pl.flipY ? 1 - minB : maxB
        let meanD = sumD / cnt
        let varD = max(0, sumD2 / cnt - meanD * meanD)
        let bw = fx1 - fx0, bh = fy1 - fy0
        f[0] = 1
        f[1] = min(cnt, 200) / 200
        f[2] = min(max(minSd / 0.02, -4), 4)
        f[3] = min(max((sumSd / cnt) / 0.02, -4), 4)
        f[4] = min(max(maxSd / 0.02, -4), 4)
        f[5] = fx
        f[6] = fy
        f[7] = bw
        f[8] = bh
        f[9] = meanD
        f[10] = sqrt(varD)
        f[11] = bw / max(bh, 0.001)
        f[12] = fx0
        f[13] = fy1
        // RGB 颜色特征（深度团中心附近的彩色块均值/方差）
        if let cm = colorMap {
            let vw = CVPixelBufferGetWidth(cm), vh = CVPixelBufferGetHeight(cm)
            if vw > 0 && vh > 0 {
                CVPixelBufferLockBaseAddress(cm, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(cm, .readOnly) }
                if let cbase = CVPixelBufferGetBaseAddress(cm) {
                    let cbpr = CVPixelBufferGetBytesPerRow(cm)
                    let cnx = sumCnx / cnt, cny = sumCny / cnt
                    let cx = min(vw - 1, max(0, Int(cnx * Float(vw))))
                    let cy = min(vh - 1, max(0, Int(cny * Float(vh))))
                    let rad = 6
                    var mr: Float = 0, mg: Float = 0, mb: Float = 0
                    var sr: Float = 0, sg: Float = 0, sb: Float = 0
                    var sl: Float = 0, sl2: Float = 0
                    var n = 0
                    for dy in -rad...rad {
                        let yy = cy + dy
                        if yy < 0 || yy >= vh { continue }
                        let row = cbase.advanced(by: yy * cbpr)
                        for dx in -rad...rad {
                            let xx = cx + dx
                            if xx < 0 || xx >= vw { continue }
                            let px4 = row.advanced(by: xx * 4).assumingMemoryBound(to: UInt8.self)
                            let b = Float(px4[0]) / 255, g = Float(px4[1]) / 255, r = Float(px4[2]) / 255
                            mr += r; mg += g; mb += b
                            sr += r * r; sg += g * g; sb += b * b
                            let lum = 0.299 * r + 0.587 * g + 0.114 * b
                            sl += lum; sl2 += lum * lum
                            n += 1
                        }
                    }
                    if n > 0 {
                        let fn = Float(n)
                        f[14] = mr / fn; f[15] = mg / fn; f[16] = mb / fn
                        f[17] = sqrt(max(0, sr / fn - (mr / fn) * (mr / fn)))
                        f[18] = sqrt(max(0, sg / fn - (mg / fn) * (mg / fn)))
                        f[19] = sqrt(max(0, sb / fn - (mb / fn) * (mb / fn)))
                        f[20] = sl / fn
                        f[21] = sqrt(max(0, sl2 / fn - (sl / fn) * (sl / fn)))
                    }
                }
            }
        }
        // 手指关键点特征（Vision 手部关键点 → 深度采样 → 平面距离/坐标）
        if aiTipHas && aiTipConf > 0.2 {
            f[22] = 1
            f[23] = aiTipNx
            f[24] = aiTipNy
            f[29] = aiTipConf
            if let d = sampleFrontDepth(depthMap: depthMap, nx: aiTipNx, ny: aiTipNy) {
                f[25] = min(max(d / 3.0, 0), 1)
                let raw = frontUnproject(nx: aiTipNx, ny: aiTipNy, d: d)
                let w = simd_float3(-raw.x, raw.y, raw.z)
                let rel = w - pl.o
                let sd = simd_dot(rel, pl.n) * pl.camSide
                f[26] = min(max(sd / 0.02, -4), 4)
                let a = simd_dot(rel, pl.u) / pl.uu
                let b = simd_dot(rel, pl.v) / pl.vv
                f[27] = pl.flipX ? 1 - min(max(a, 0), 1) : min(max(a, 0), 1)
                f[28] = pl.flipY ? 1 - min(max(b, 0), 1) : min(max(b, 0), 1)
            }
        }
        return f
    }

    /// 运行 Vision 手部关键点，记录食指指尖（失败则取置信度最高的指尖）
    func updateAITip(pixelBuffer: CVPixelBuffer) {
        if aiTipBusy { return }
        aiTipBusy = true
        let buf = pixelBuffer
        visionQueue.async { [weak self] in
            defer { self?.aiTipBusy = false }
            let req = VNDetectHumanHandPoseRequest()
            req.maximumHandCount = 1
            let handler = VNImageRequestHandler(cvPixelBuffer: buf, orientation: .up, options: [:])
            do { try handler.perform([req]) } catch {
                DispatchQueue.main.async { self?.aiTipHas = false }
                return
            }
            guard let obs = req.results?.first,
                  let pts = try? obs.recognizedPoints(.all) else {
                DispatchQueue.main.async { self?.aiTipHas = false }
                return
            }
            let tips: [VNHumanHandPoseObservation.JointName] = [.indexTip, .thumbTip, .middleTip, .ringTip, .littleTip]
            var best: (x: Float, y: Float, conf: Float)? = nil
            if let p = pts[.indexTip], Float(p.confidence) > 0.2 {
                best = (Float(p.location.x), 1 - Float(p.location.y), Float(p.confidence))
            } else {
                for t in tips {
                    if let p = pts[t], Float(p.confidence) > 0.2 {
                        let c = Float(p.confidence)
                        if best == nil || c > (best?.conf ?? 0) {
                            best = (Float(p.location.x), 1 - Float(p.location.y), c)
                        }
                    }
                }
            }
            DispatchQueue.main.async {
                if let b = best {
                    self?.aiTipHas = true
                    self?.aiTipNx = b.x
                    self?.aiTipNy = b.y
                    self?.aiTipConf = b.conf
                } else {
                    self?.aiTipHas = false
                }
            }
        }
    }

    func handleAIMessage(_ obj: [String: Any]) {
        guard let cmd = obj["cmd"] as? String else { return }
        func vec3(_ key: String) -> simd_float3? {
            guard let arr = obj[key] as? [Any], arr.count >= 3 else { return nil }
            let x = (arr[0] as? NSNumber)?.floatValue ?? 0
            let y = (arr[1] as? NSNumber)?.floatValue ?? 0
            let z = (arr[2] as? NSNumber)?.floatValue ?? 0
            return simd_float3(x, y, z)
        }
        switch cmd {
        case "plane":
            guard let o = vec3("o"), let u = vec3("u"), let v = vec3("v"), let n = vec3("n") else { return }
            let nn = simd_normalize(n)
            let enter = (obj["enter"] as? NSNumber)?.floatValue ?? 0.005
            let zone = (obj["zone"] as? NSNumber)?.floatValue ?? 0.02
            let camSide: Float = simd_dot(-o, nn) >= 0 ? 1 : -1
            aiPlane = AIPlane(o: o, u: u, v: v, n: nn,
                              uu: simd_dot(u, u), vv: simd_dot(v, v), camSide: camSide,
                              flipX: (obj["flipX"] as? Bool) ?? false,
                              flipY: (obj["flipY"] as? Bool) ?? true,
                              enter: enter, zone: zone)
            status = "屏幕平面已同步到手机"
        case "aistart":
            aiCollecting = true
            aiInferOn = false
            aiReady = false
            aiDown = false
            aiXs = []; aiYs = []
            aiStatus = "采集模式：把手指放到电脑屏幕目标位置后按空格"
            sendAIStatus(state: "collecting", msg: "开始采集：手指放到屏幕目标位置后按空格（不需要马上训练）")
            sendModelMode(false)
        case "sample":
            guard aiPlane != nil, let depth = frontDepthMap else {
                sendAIStatus(state: "error", msg: "还没同步屏幕平面或没有深度")
                return
            }
            let x = (obj["x"] as? NSNumber)?.floatValue ?? 0.5
            let y = (obj["y"] as? NSNumber)?.floatValue ?? 0.5
            let feat = aiExtractFeatures(depthMap: depth, colorMap: aiColorBuffer)
            aiXs.append(feat)
            aiYs.append([1, x, y])
            aiStatus = "已采集 \(aiXs.filter { ($0.first ?? 0) > 0.5 }.count) 个正样本"
            sendAIStatus(state: "collecting", samples: aiXs.count, msg: "已采集样本 \(aiXs.count)（正样本 \(aiXs.filter { ($0.first ?? 0) > 0.5 }.count)）")
        case "aitrain":
            guard aiXs.count >= 6 else {
                sendAIStatus(state: "error", msg: "样本太少（至少点几次再训练）")
                return
            }
            aiCollecting = false
            if aiTrainBusy { return }
            aiTrainBusy = true
            aiStatus = "Metal 训练中（\(aiEpochs) 轮）…"
            sendAIStatus(state: "training", msg: "手机 Metal 训练中（\(aiEpochs) 轮，样本 \(aiXs.count)）…")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                let loss = self.aiModel.train(xs: self.aiXs, targets: self.aiYs, epochs: self.aiEpochs)
                DispatchQueue.main.async {
                    self.aiTrainBusy = false
                    self.aiReady = true
                    self.aiInferOn = true
                    self.aiDown = false
                    self.aiStatus = String(format: "训练完成 loss %.3f", loss)
                    self.sendModelMode(true)
                    self.sendAIStatus(state: "ready", ready: 1, msg: String(format: "训练完成（%d 样本，loss %.3f），点「AI推理：开」开始用", self.aiXs.count, loss))
                }
            }
        case "aiinfer":
            let on = (obj["on"] as? Bool) ?? true
            aiInferOn = on
            aiDown = false
            sendModelMode(on)
            sendAIStatus(state: on ? "infer" : "idle", ready: aiReady ? 1 : 0, msg: on ? "AI 推理已开启" : "AI 推理已关闭")
        default:
            break
        }
    }

    func sendAIStatus(state: String, ready: Int = 0, samples: Int? = nil, msg: String) {
        var p: [String: Any] = ["t": Int(Date().timeIntervalSince1970 * 1000), "cmd": "aistatus", "state": state, "ready": ready, "msg": msg]
        if let s = samples { p["samples"] = s }
        if let d = try? JSONSerialization.data(withJSONObject: p) {
            udp.send(d, host: host, port: UInt16(port))
        }
    }

    func sendModelMode(_ on: Bool) {
        let p: [String: Any] = ["t": Int(Date().timeIntervalSince1970 * 1000), "cmd": "model", "on": on]
        if let d = try? JSONSerialization.data(withJSONObject: p) {
            udp.send(d, host: host, port: UInt16(port))
        }
    }

    /// 视频帧回调里跑推理：输出单击/按住坐标
    func processAIInference(depthMap: CVPixelBuffer, colorMap: CVPixelBuffer?) {
        let feat = aiExtractFeatures(depthMap: depthMap, colorMap: colorMap)
        let r = aiModel.predict(feat)
        let p = r.p
        if !aiDown && p > 0.55 {
            aiDown = true
            aiSX = r.x; aiSY = r.y
        } else if aiDown && p < 0.45 {
            aiDown = false
        }
        if aiDown {
            aiSX = aiSX * 0.45 + r.x * 0.55
            aiSY = aiSY * 0.45 + r.y * 0.55
            let f = TouchFinger(id: 0, x: aiSX, y: aiSY, down: true, vx: 0, vy: 0)
            emit(fingers: [f])
        } else {
            emit(fingers: [])
        }
        let outX = aiSX, outY = aiSY, downNow = aiDown
        DispatchQueue.main.async {
            self.debugInfo = String(format: "AI p=%.2f (%.2f, %.2f)%@", p, outX, outY, downNow ? " 按下" : "")
        }
    }
}
