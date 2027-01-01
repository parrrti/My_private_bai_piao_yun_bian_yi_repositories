import Foundation
import AVFoundation
import Vision
import CoreVideo
import CoreImage
import UIKit
import SwiftUI
import simd

/// 前置原深感 CV 模式：AVCaptureSession（彩色+深度）+ Vision 手部关键点，全程在相机坐标系里算，
/// 不依赖 ARKit 的前置 AR（ARFaceTracking 需要人脸、且没有后置那种世界追踪）。
extension TouchEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDepthDataOutputDelegate {

    // MARK: - 启动 / 停止

    func startFrontCV() {
        session.pause()
        clearPlanePreview()
        cornerWorld = []
        calibProgress = 0
        calibrated = false
        adjustMode = false

        guard AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front) != nil
                || AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil else {
            status = "没有前置摄像头"
            return
        }
        if capSession.isRunning { capSession.stopRunning() }
        capSession.beginConfiguration()
        for input in capSession.inputs { capSession.removeInput(input) }
        for output in capSession.outputs { capSession.removeOutput(output) }

        let deviceOpt = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        guard let device = deviceOpt,
              let input = try? AVCaptureDeviceInput(device: device) else {
            capSession.commitConfiguration()
            status = "前置摄像头打不开"
            return
        }
        // 选一个支持深度数据的格式
        var chosenFormat: AVCaptureDevice.Format?
        var chosenDepth: AVCaptureDevice.Format?
        for fmt in device.formats {
            if let df = fmt.supportedDepthDataFormats.first(where: { f in
                CMVideoFormatDescriptionGetDimensions(f.formatDescription).width <= 640
            }) ?? fmt.supportedDepthDataFormats.first {
                chosenFormat = fmt
                chosenDepth = df
                // 优先 4:3 640x480 左右
                let dim = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                if dim.width >= 640 && dim.height >= 480 { break }
            }
        }
        if let f = chosenFormat, let d = chosenDepth,
           (try? device.lockForConfiguration()) != nil {
            device.activeFormat = f
            device.activeDepthDataFormat = d
            device.unlockForConfiguration()
        }
        if capSession.canAddInput(input) { capSession.addInput(input) }

        let vout = AVCaptureVideoDataOutput()
        vout.alwaysDiscardsLateVideoFrames = true
        vout.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        vout.setSampleBufferDelegate(self, queue: frontVideoQueue)
        if capSession.canAddOutput(vout) { capSession.addOutput(vout) }

        let dout = AVCaptureDepthDataOutput()
        dout.isFilteringEnabled = false
        dout.setDelegate(self, callbackQueue: frontDepthQueue)
        if capSession.canAddOutput(dout) { capSession.addOutput(dout) }

        // 不旋转视频/深度缓冲：保持传感器原始方向（两者完全对齐，内参矩阵才可直接用）
        if let conn = vout.connection(with: .video) {
            if conn.isVideoMirroringSupported { conn.isVideoMirrored = false }
        }
        if let dconn = dout.connection(with: .depthData) {
            if dconn.isVideoMirroringSupported { dconn.isVideoMirrored = false }
        }

        frontVideoOut = vout
        frontDepthOut = dout
        capSession.commitConfiguration()

        // 相机内参：用水平视场角估算
        let hfov = Float(device.activeFormat.videoFieldOfView) * .pi / 180
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let longSide = Float(max(dims.width, dims.height))
        let fx = (longSide / 2) / max(tan(hfov / 2), 0.01)
        frontBaseFx = fx
        frontIntrinsics = (fx, fx, 0, 0) // cx/cy 拿到首帧尺寸后填
        frontSize = .zero
        frontDevice = device
        // 应用保存的缩放
        let startZoom = min(max(CGFloat(camZoom), 1.0), 3.0)
        do {
            try device.lockForConfiguration()
            let maxZ = min(3.0, device.activeFormat.videoMaxZoomFactor)
            device.videoZoomFactor = min(max(startZoom, device.minAvailableVideoZoomFactor), maxZ)
            device.unlockForConfiguration()
            frontIntrinsics.fx = fx * Float(startZoom)
            frontIntrinsics.fy = fx * Float(startZoom)
        } catch {}
        frontRunning = true
        aiInferOn = false
        aiDown = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.capSession.startRunning()
        }
        status = "前置流模式：画面+深度已发电脑，电脑浏览器打开 http://<电脑IP>:8766 选屏幕"
        if touchEnter < 0.002 || touchEnter > 0.05 { touchEnter = 0.005 }
        if touchExit < touchEnter { touchExit = touchEnter * 2 }
    }

    func stopFrontCV() {
        frontRunning = false
        if capSession.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.capSession.stopRunning()
            }
        }
    }

    // MARK: - 代理回调

    public func depthDataOutput(_ output: AVCaptureDepthDataOutput,
                                didOutput depthData: AVDepthData,
                                timestamp: CMTime,
                                connection: AVCaptureConnection) {
        let conv = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let buf = conv.depthDataMap
        let dw = CVPixelBufferGetWidth(buf), dh = CVPixelBufferGetHeight(buf)
        frontSize = CGSize(width: dw, height: dh)
        if let calib = depthData.cameraCalibrationData {
            let m = calib.intrinsicMatrix
            let ref = calib.intrinsicMatrixReferenceDimensions
            let refW = Float(ref.width), refH = Float(ref.height)
            let bfx: Float, bfy: Float, bcx: Float, bcy: Float
            if refW > 0 && refH > 0 && ((dw > dh) != (ref.width > ref.height)) {
                // 深度图缓冲方向与标定参考方向相差 90°：转置内参并分别按宽高缩放，避免约 2 倍拉伸
                bfx = m.columns.1.y * (Float(dw) / refH)
                bfy = m.columns.0.x * (Float(dh) / refW)
                var cx2 = m.columns.2.y * (Float(dw) / refH)
                var cy2 = m.columns.2.x * (Float(dh) / refW)
                if cx2 < 0 || cx2 > Float(dw) { cx2 = Float(dw) - cx2 }
                if cy2 < 0 || cy2 > Float(dh) { cy2 = Float(dh) - cy2 }
                bcx = cx2; bcy = cy2
            } else {
                let sx = refW > 0 ? Float(dw) / refW : 1
                let sy = refH > 0 ? Float(dh) / refH : 1
                bfx = m.columns.0.x * sx
                bfy = m.columns.1.y * sy
                bcx = m.columns.2.x * sx
                bcy = m.columns.2.y * sy
            }
            frontBaseFx = bfx
            let z = Float(camZoom)
            frontIntrinsics = (bfx * z, bfy * z, bcx, bcy)
        } else if frontIntrinsics.cx == 0 {
            frontSetupIntrinsics(width: dw, height: dh)
        }
        frontDepthMap = buf
        updateDepthPreview(buf)
    }

    public func captureOutput(_ output: AVCaptureOutput,
                              didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        guard frontRunning else { return }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let now = CACurrentMediaTime()
        if frontJointActive {
            guard let depth = frontDepthMap else { return }
            if now - frontJointLastTry >= 0.08 {
                frontJointLastTry = now
                processGuidedCorner(pixelBuffer: pixelBuffer, depthMap: depth, now: now)
            }
            return
        }
        guard let depth = frontDepthMap else { return }
        aiColorBuffer = pixelBuffer
        if (aiCollecting || (aiReady && aiInferOn)) && aiPlane != nil && now - aiLastTipRun >= 0.07 {
            aiLastTipRun = now
            updateAITip(pixelBuffer: pixelBuffer)
        }
        // AI 推理模式：本地模型判断是否点击和位置，直接发触摸帧给电脑
        if aiReady && aiInferOn && aiPlane != nil {
            processAIInference(depthMap: depth, colorMap: pixelBuffer)
            return
        }
        // 采集模式：自动收集无手指负样本
        if aiCollecting && aiPlane != nil && now - aiLastNeg >= 0.4 {
            aiLastNeg = now
            let feat = aiExtractFeatures(depthMap: depth, colorMap: pixelBuffer)
            if feat[0] < 0.5 {
                let posCount = aiXs.filter { ($0.first ?? 0) > 0.5 }.count
                let negCount = aiXs.count - posCount
                if negCount < posCount * 2 + 30 && aiXs.count < 400 {
                    aiXs.append(feat)
                    aiYs.append([0, 0.5, 0.5])
                }
            }
        }
        // 持续给电脑发实时画面（约每 0.45 秒一帧）+ 降采样深度网格（约每 0.25 秒一帧）
        // 选屏幕、检测区域、触点计算全部在电脑端（Python 服务端）完成
        if now - lastPreviewSent >= 0.45 {
            lastPreviewSent = now
            sendPreviewFrame(pixelBuffer: pixelBuffer)
        }
        if now - lastDepthSent >= 0.25 {
            lastDepthSent = now
            sendDepthFrame(depthMap: depth)
        }
    }

    /// 把深度图降采样成 60x45 网格（Float32，无效=0）连同内参发给电脑
    func sendDepthFrame(depthMap: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        let dw = CVPixelBufferGetWidth(depthMap)
        let dh = CVPixelBufferGetHeight(depthMap)
        guard let base = CVPixelBufferGetBaseAddress(depthMap), dw > 0 else { return }
        let dbpr = CVPixelBufferGetBytesPerRow(depthMap)
        let gw = 60, gh = 45
        var raw = Data()
        raw.reserveCapacity(gw * gh * 4)
        for gy in 0..<gh {
            let ny = (Float(gy) + 0.5) / Float(gh)
            let py = min(dh - 1, max(0, Int(ny * Float(dh))))
            for gx in 0..<gw {
                let nx = (Float(gx) + 0.5) / Float(gw)
                let px = min(dw - 1, max(0, Int(nx * Float(dw))))
                let dp = base.advanced(by: py * dbpr + px * 4).assumingMemoryBound(to: Float32.self)
                var v = dp.pointee
                if !v.isFinite || v < 0.05 || v > 3.0 { v = 0 }
                withUnsafeBytes(of: &v) { raw.append(contentsOf: $0) }
            }
        }
        let fid = (depthFrameId + 1) % 100000
        depthFrameId = fid
        let chunkSize = 640
        let total = (raw.count + chunkSize - 1) / chunkSize
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        raw.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            for i in 0..<total {
                let start = i * chunkSize
                let end = min(raw.count, start + chunkSize)
                let part = Data(buf[start..<end])
                let payload: [String: Any] = [
                    "t": ts,
                    "cmd": "depth",
                    "id": fid,
                    "seq": i,
                    "total": total,
                    "gw": gw, "gh": gh,
                    "dw": dw, "dh": dh,
                    "fx": frontIntrinsics.fx,
                    "fy": frontIntrinsics.fy,
                    "cx": frontIntrinsics.cx,
                    "cy": frontIntrinsics.cy,
                    "flipX": flipX,
                    "flipY": flipY,
                    "data": part.base64EncodedString()
                ]
                if let jd = try? JSONSerialization.data(withJSONObject: payload) {
                    udp.send(jd, host: host, port: UInt16(port))
                }
            }
        }
    }

    /// 把相机画面缩到 240 宽 JPEG，分片 UDP 发给电脑，电脑网页上直接点四角
    func sendPreviewFrame(pixelBuffer: CVPixelBuffer) {
        let ciBase = CIImage(cvPixelBuffer: pixelBuffer)
        let ci = ciBase.oriented(.right)   // 原始横向画面顺时针转 90° 成竖屏
        let maxSide = max(ci.extent.width, ci.extent.height)
        guard maxSide > 1 else { return }
        let s = 240.0 / maxSide
        let small = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let ctx = CIContext(options: nil)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let jpeg = ctx.jpegRepresentation(of: small, colorSpace: cs,
                                                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.45]) else { return }
        let fid = (previewFrameId + 1) % 100000
        previewFrameId = fid
        let chunkSize = 640
        let total = (jpeg.count + chunkSize - 1) / chunkSize
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        jpeg.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            for i in 0..<total {
                let start = i * chunkSize
                let end = min(jpeg.count, start + chunkSize)
                let part = Data(buf[start..<end])
                let payload: [String: Any] = [
                    "t": ts,
                    "cmd": "preview",
                    "id": fid,
                    "seq": i,
                    "total": total,
                    "vw": Int(small.extent.width),
                    "vh": Int(small.extent.height),
                    "data": part.base64EncodedString()
                ]
                if let jd = try? JSONSerialization.data(withJSONObject: payload) {
                    udp.send(jd, host: host, port: UInt16(port))
                }
            }
        }
    }

    /// 采集彩色+深度点云，16 字节/点 (x,y,z Float32 + RGB UInt32)，分片 UDP 发给电脑，16 字节/点 (x,y,z Float32 + RGB UInt32)，分片 UDP 发给电脑
    func sendPointCloud(pixelBuffer: CVPixelBuffer, depthMap: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        }
        let vw = CVPixelBufferGetWidth(pixelBuffer)
        let vh = CVPixelBufferGetHeight(pixelBuffer)
        let dw = CVPixelBufferGetWidth(depthMap)
        let dh = CVPixelBufferGetHeight(depthMap)
        guard let vbase = CVPixelBufferGetBaseAddress(pixelBuffer),
              let dbase = CVPixelBufferGetBaseAddress(depthMap) else { return }
        if frontSize == .zero { frontSize = CGSize(width: dw, height: dh) }
        if frontIntrinsics.cx == 0 { frontSetupIntrinsics(width: dw, height: dh) }
        let vbpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dbpr = CVPixelBufferGetBytesPerRow(depthMap)
        var raw = Data()
        raw.reserveCapacity(16 * 3000)
        let step = max(6, min(vw, vh) / 55)
        var gy = step / 2
        var count = 0
        while gy < vh && count < 3200 {
            let row = vbase.advanced(by: gy * vbpr)
            var gx = step / 2
            while gx < vw && count < 3200 {
                let nx = (Float(gx) + 0.5) / Float(vw)
                let ny = (Float(gy) + 0.5) / Float(vh)
                let dx = min(dw - 1, Int(nx * Float(dw)))
                let dy = min(dh - 1, Int(ny * Float(dh)))
                let dp = dbase.advanced(by: dy * dbpr + dx * 4).assumingMemoryBound(to: Float32.self)
                let d = dp.pointee
                if d.isFinite && d > 0.08 && d < 3.0 {
                    let p = frontUnproject(nx: nx, ny: ny, d: d)
                    let px = row.advanced(by: gx * 4).assumingMemoryBound(to: UInt8.self)
                    let r = UInt32(px[2]), g = UInt32(px[1]), b = UInt32(px[0])
                    var color = (r << 16) | (g << 8) | b
                    var x = p.x, y = p.y, z = p.z
                    withUnsafeBytes(of: &x) { raw.append(contentsOf: $0) }
                    withUnsafeBytes(of: &y) { raw.append(contentsOf: $0) }
                    withUnsafeBytes(of: &z) { raw.append(contentsOf: $0) }
                    withUnsafeBytes(of: &color) { raw.append(contentsOf: $0) }
                    count += 1
                }
                gx += step
            }
            gy += step
        }
        guard count > 10 else { return }
        cloudFrameId = (cloudFrameId + 1) % 100000
        let fid = cloudFrameId
        let chunkSize = 640
        let total = (raw.count + chunkSize - 1) / chunkSize
        let ts = Int(Date().timeIntervalSince1970 * 1000)
        raw.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            for i in 0..<total {
                let start = i * chunkSize
                let end = min(raw.count, start + chunkSize)
                let part = Data(buf[start..<end])
                let payload: [String: Any] = [
                    "t": ts,
                    "cmd": "cloud",
                    "id": fid,
                    "seq": i,
                    "total": total,
                    "data": part.base64EncodedString()
                ]
                if let jd = try? JSONSerialization.data(withJSONObject: payload) {
                    udp.send(jd, host: host, port: UInt16(port))
                }
            }
        }
    }

    // MARK: - 前置「类红外触控」：只看深度，不检测手指

    /// 逐像素把深度图反投影到相机空间，找出“紧贴屏幕平面那一小层”的像素团（像红外框只有碰到屏幕才响应），
    /// 团心就是触点；完全不依赖 Vision 手指识别。
    func processFrontDepthTouches(depthMap: CVPixelBuffer) {
        if frontSize == .zero {
            frontSize = CGSize(width: CVPixelBufferGetWidth(depthMap), height: CVPixelBufferGetHeight(depthMap))
        }
        if frontIntrinsics.cx == 0 {
            frontSetupIntrinsics(width: Int(frontSize.width), height: Int(frontSize.height))
        }
        guard planeN != .zero else { return }
        // 相机在平面哪一侧
        let camSide: Float = simd_dot(-planeOrigin, planeN) >= 0 ? 1 : -1
        let enter = max(touchEnter, 0.0008)
        let bandTop = enter + max(frontZoneDepth, 0.002)  // 检测区域：屏幕平面前 enter~enter+zone 厚度的空间
        let uu = simd_dot(planeU, planeU), vv = simd_dot(planeV, planeV)

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        let dw = CVPixelBufferGetWidth(depthMap)
        let dh = CVPixelBufferGetHeight(depthMap)
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return }
        let bpr = CVPixelBufferGetBytesPerRow(depthMap)
        let step = 5
        let gw = max(1, dw / step)
        let gh = max(1, dh / step)
        var mask = [Bool](repeating: false, count: gw * gh)
        for gy in 0..<gh {
            let y = min(dh - 1, gy * step + step / 2)
            for gx in 0..<gw {
                let x = min(dw - 1, gx * step + step / 2)
                let p = base.advanced(by: y * bpr + x * 4).assumingMemoryBound(to: Float32.self)
                let d = p.pointee
                guard d.isFinite, d > 0.05, d < 5 else { continue }
                let nx = (Float(x) + 0.5) / Float(dw)
                let ny = (Float(y) + 0.5) / Float(dh)
                let w = frontUnproject(nx: nx, ny: ny, d: d)
                let s = simd_dot(w - planeOrigin, planeN) * camSide
                if s > enter && s < bandTop {
                    let a0 = simd_dot(w - planeOrigin, planeU) / uu
                    let b0 = simd_dot(w - planeOrigin, planeV) / vv
                    if a0 > -0.03 && a0 < 1.03 && b0 > -0.03 && b0 < 1.03 {
                        mask[gy * gw + gx] = true
                    }
                }
            }
        }
        // 连通域（4 邻域）
        var visited = [Bool](repeating: false, count: gw * gh)
        struct Blob { var world: simd_float3; var x: Float; var y: Float; var area: Int }
        var blobs: [Blob] = []
        for start in 0..<(gw * gh) where mask[start] && !visited[start] {
            var stack = [start]
            visited[start] = true
            var sumW = simd_float3(0, 0, 0)
            var sumA: Float = 0, sumB: Float = 0
            var area = 0
            while let cur = stack.popLast() {
                area += 1
                let cy = cur / gw, cx = cur % gw
                let px = min(dw - 1, cx * step + step / 2)
                let py = min(dh - 1, cy * step + step / 2)
                let p = base.advanced(by: py * bpr + px * 4).assumingMemoryBound(to: Float32.self)
                let d = p.pointee
                if d.isFinite, d > 0.05, d < 5 {
                    let nx = (Float(px) + 0.5) / Float(dw)
                    let ny = (Float(py) + 0.5) / Float(dh)
                    let w = frontUnproject(nx: nx, ny: ny, d: d)
                    sumW += w
                    sumA += simd_dot(w - planeOrigin, planeU) / uu
                    sumB += simd_dot(w - planeOrigin, planeV) / vv
                }
                for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nx2 = cx + dx, ny2 = cy + dy
                    guard nx2 >= 0, nx2 < gw, ny2 >= 0, ny2 < gh else { continue }
                    let ni = ny2 * gw + nx2
                    if mask[ni] && !visited[ni] { visited[ni] = true; stack.append(ni) }
                }
            }
            guard area >= 2, area <= 700 else { continue }
            let f = Float(area)
            var x = sumA / f, y = sumB / f
            if flipX { x = 1 - x }
            if flipY { y = 1 - y }
            blobs.append(Blob(world: sumW / f, x: min(max(x, 0), 1), y: min(max(y, 0), 1), area: area))
        }

        // 跟踪 + 去抖：连续出现 40ms 才算按下，消失 60ms 才算抬起
        let now = CACurrentMediaTime()
        var newTracks = frontTracks
        var used = Set<Int>()
        var active: [(id: Int, blob: Blob)] = []
        for b in blobs {
            var bestId: Int? = nil
            var bestD: Float = 0.05
            for t in frontTracks where !used.contains(t.id) {
                let dd = simd_length(t.world - b.world)
                if dd < bestD { bestD = dd; bestId = t.id }
            }
            if let id = bestId {
                used.insert(id)
                if let idx = newTracks.firstIndex(where: { $0.id == id }) {
                    newTracks[idx].world = newTracks[idx].world * 0.5 + b.world * 0.5
                    newTracks[idx].x = b.x; newTracks[idx].y = b.y
                    newTracks[idx].lastSeen = now
                }
                active.append((id, b))
            } else {
                let id = nextId
                nextId = (nextId + 1) % 10000
                newTracks.append(FrontTrack(id: id, world: b.world, x: b.x, y: b.y,
                                            firstSeen: now, lastSeen: now))
            }
        }
        newTracks.removeAll { now - $0.lastSeen > 0.06 }
        frontTracks = newTracks

        // 只发稳定的（出现 >= 40ms）
        var out: [TouchFinger] = []
        var newDown: [Int: (x: Float, y: Float, world: simd_float3)] = [:]
        for t in newTracks where now - t.firstSeen >= 0.04 && now - t.lastSeen < 0.06 {
            let worldScreen = planeOrigin + planeU * (flipX ? 1 - t.x : t.x) + planeV * (flipY ? 1 - t.y : t.y)
            let vp = frontProjectToView(worldScreen) ?? .zero
            out.append(TouchFinger(id: t.id, x: t.x, y: t.y, down: true, vx: vp.x, vy: vp.y))
            newDown[t.id] = (t.x, t.y, t.world)
        }
        if out.count > maxFingers {
            out = Array(out.sorted { $0.x < $1.x }.prefix(maxFingers))
            newDown = Dictionary(uniqueKeysWithValues: out.map { ($0.id, ($0.x, $0.y, simd_float3(0, 0, 0))) })
        }
        downFingers = newDown
        DispatchQueue.main.async {
            self.candidateViews = []
            self.debugInfo = out.isEmpty ? "深度触控：检测区域内无物体" : "深度触控：\(out.count) 个物体在检测区域"
        }
        emit(fingers: out)
    }

    // MARK: - 几何

    func frontSetupIntrinsics(width: Int, height: Int) {
        let cx = Float(width) / 2, cy = Float(height) / 2
        frontIntrinsics = (frontIntrinsics.fx, frontIntrinsics.fy, cx, cy)
    }

    /// 归一化图像坐标（左上原点）→ 相机空间 3D（x 右，y 下，z 前）
    func frontUnproject(nx: Float, ny: Float, d: Float) -> simd_float3 {
        let px = nx * Float(frontSize.width)
        let py = ny * Float(frontSize.height)
        let fx = frontIntrinsics.fx, fy = frontIntrinsics.fy
        let cx = frontIntrinsics.cx, cy = frontIntrinsics.cy
        return simd_float3((px - cx) / fx * d, (py - cy) / fy * d, d)
    }

    /// 相机空间 3D → 视图坐标（经前置预览层换算）
    private func frontProjectToView(_ p: simd_float3) -> CGPoint? {
        guard p.z > 0.05 else { return nil }
        let fx = frontIntrinsics.fx, fy = frontIntrinsics.fy
        let cx = frontIntrinsics.cx, cy = frontIntrinsics.cy
        let px = fx * p.x / p.z + cx
        let py = fy * p.y / p.z + cy
        let nx = CGFloat(px / Float(frontSize.width))
        let ny = CGFloat(py / Float(frontSize.height))
        if let layer = frontPreviewLayer, layer.bounds.width > 0 {
            return layer.layerPointConverted(fromCaptureDevicePoint: CGPoint(x: nx, y: ny))
        }
        return CGPoint(x: nx * CGFloat(frontSize.width), y: ny * CGFloat(frontSize.height))
    }

    private func frontWorldPoint(nx: Float, ny: Float, depthMap: CVPixelBuffer) -> simd_float3? {
        guard let d = sampleFrontDepth(depthMap: depthMap, nx: nx, ny: ny) else { return nil }
        if frontIntrinsics.cx == 0 { frontSetupIntrinsics(width: Int(frontSize.width), height: Int(frontSize.height)) }
        return frontUnproject(nx: nx, ny: ny, d: d)
    }

    func sampleFrontDepth(depthMap: CVPixelBuffer, nx: Float, ny: Float) -> Float? {
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        let w = CVPixelBufferGetWidth(depthMap)
        let h = CVPixelBufferGetHeight(depthMap)
        guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(depthMap)
        let cx = Int(max(0, min(1, nx)) * Float(w - 1))
        let cy = Int(max(0, min(1, ny)) * Float(h - 1))
        var vals: [Float] = []
        for radius in [2, 6, 14] {
            vals.removeAll()
            for dy in -radius...radius {
                for dx in -radius...radius {
                    let x = cx + dx, y = cy + dy
                    guard x >= 0, x < w, y >= 0, y < h else { continue }
                    let p = base.advanced(by: y * bpr + x * 4).assumingMemoryBound(to: Float32.self)
                    let d = p.pointee
                    if d.isFinite, d > 0.05, d < 10 { vals.append(d) }
                }
            }
            if !vals.isEmpty {
                vals.sort()
                return vals[vals.count / 3]
            }
        }
        return nil
    }

        // MARK: - 电脑屏幕点角标定：电脑显示角白块，用户用手在电脑屏幕上点四角

    var cornerNames: [String] { ["左上", "右上", "左下", "右下"] }

    func sendPattern(on: Bool, corner: Int = -1) {
        var payload: [String: Any] = [
            "t": Int(Date().timeIntervalSince1970 * 1000),
            "cmd": "pattern",
            "on": on
        ]
        if on && corner >= 0 { payload["corner"] = corner }
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            udp.send(data, host: host, port: UInt16(port))
        }
    }

    func startJointCalibration() {
        frontTracks = []
        cornerWorld = []
        calibProgress = 0
        calibrated = false
        adjustMode = false
        clearPlanePreview()
        frontJointActive = true
        frontJointStart = CACurrentMediaTime()
        frontJointLastTry = 0
        frontCornerIndex = 0
        frontMarkerReady = false
        frontMarkerTouchFrames = 0
        let name = cornerNames[0]
        frontCornerPrompt = "请在电脑屏幕上用手点「\(name)」角的白色方块"
        status = "标定 0/4：\(frontCornerPrompt)"
        sendPattern(on: true, corner: 0)
    }

    func cancelJointCalibration() {
        frontJointActive = false
        sendPattern(on: false)
        status = "已取消标定"
    }

    /// 每帧：找白色方块 → 取屏幕基准深度 → 等手指在方块处碰屏幕 → 记下这个角的 3D 位置
    func processGuidedCorner(pixelBuffer: CVPixelBuffer, depthMap: CVPixelBuffer, now: TimeInterval) {
        let dw = CVPixelBufferGetWidth(depthMap)
        let dh = CVPixelBufferGetHeight(depthMap)
        if frontSize == .zero { frontSize = CGSize(width: dw, height: dh) }
        if frontIntrinsics.cx == 0 { frontSetupIntrinsics(width: dw, height: dh) }
        if now - frontJointStart > 40 {
            frontJointActive = false
            sendPattern(on: false)
            DispatchQueue.main.async { self.status = "标定超时，已退出" }
            return
        }
        if !frontMarkerReady {
            // 彩色帧里找白色方块中心
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            let vw = CVPixelBufferGetWidth(pixelBuffer)
            let vh = CVPixelBufferGetHeight(pixelBuffer)
            let vbpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
            var sumX: Float = 0, sumY: Float = 0, cnt = 0
            if let vbase = CVPixelBufferGetBaseAddress(pixelBuffer) {
                var gy = 2
                while gy < vh {
                    let row = vbase.advanced(by: gy * vbpr)
                    var gx = 2
                    while gx < vw {
                        let px = row.advanced(by: gx * 4).assumingMemoryBound(to: UInt8.self)
                        let b = Int(px[0]), g = Int(px[1]), r = Int(px[2])
                        let luma = (r * 299 + g * 587 + b * 114) / 1000
                        let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                        if luma > 180 && mx - mn < 50 {
                            sumX += Float(gx); sumY += Float(gy); cnt += 1
                        }
                        gx += 4
                    }
                    gy += 4
                }
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
            guard cnt >= 8 else {
                DispatchQueue.main.async { self.status = "标定 \(self.frontCornerIndex)/4：没看到白色方块（对准电脑屏幕）" }
                return
            }
            let nx = sumX / Float(cnt) / Float(vw)
            let ny = sumY / Float(cnt) / Float(vh)
            guard let d = sampleFrontDepth(depthMap: depthMap, nx: nx, ny: ny) else { return }
            frontMarkerNx = nx
            frontMarkerNy = ny
            frontMarkerD0 = d
            frontMarkerReady = true
            frontMarkerTouchFrames = 0
            let name = cornerNames[frontCornerIndex]
            DispatchQueue.main.async {
                self.frontCornerPrompt = "请在电脑屏幕上用手点「\(name)」角的白色方块"
                self.status = "标定 \(self.frontCornerIndex)/4：\(self.frontCornerPrompt)"
            }
            return
        }
        // 手指碰到方块：方块像素处深度比屏幕基准近
        guard let dcur = sampleFrontDepth(depthMap: depthMap, nx: frontMarkerNx, ny: frontMarkerNy) else {
            return
        }
        if dcur < frontMarkerD0 - 0.010 {
            frontMarkerTouchFrames += 1
        } else {
            frontMarkerTouchFrames = 0
        }
        guard frontMarkerTouchFrames >= 2 else { return }

        // 屏幕表面角的 3D 点（用基准深度，不用手指深度）
        let p = frontUnproject(nx: frontMarkerNx, ny: frontMarkerNy, d: frontMarkerD0)
        cornerWorld.append(p)
        calibProgress = cornerWorld.count
        frontMarkerReady = false
        frontMarkerTouchFrames = 0
        if frontCornerIndex < 3 {
            frontCornerIndex += 1
            let name = cornerNames[frontCornerIndex]
            sendPattern(on: true, corner: frontCornerIndex)
            DispatchQueue.main.async {
                self.frontCornerPrompt = "请在电脑屏幕上用手点「\(name)」角的白色方块"
                self.status = "标定 \(self.frontCornerIndex)/4：\(self.frontCornerPrompt)"
            }
        } else {
            frontJointActive = false
            sendPattern(on: false)
            DispatchQueue.main.async {
                self.frontCornerPrompt = ""
                self.finishCalibration()
            }
        }
    }

    // MARK: - 前置标定点击    // MARK: - 前置标定点击

    func addFrontCalibrationTap(deviceNorm: CGPoint) {
        guard cornerWorld.count < 4 else { return }
        guard let depth = frontDepthMap else {
            status = "深度还没就绪（需要人脸/物体在 0.2~1m 内），等一下再点"
            return
        }
        if frontSize == .zero {
            frontSize = CGSize(width: CVPixelBufferGetWidth(depth), height: CVPixelBufferGetHeight(depth))
        }
        if frontIntrinsics.cx == 0 {
            frontSetupIntrinsics(width: Int(frontSize.width), height: Int(frontSize.height))
        }
        guard let p = frontWorldPoint(nx: Float(deviceNorm.x), ny: Float(deviceNorm.y), depthMap: depth) else {
            status = "这个点没测到深度，换一下再点"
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

    /// 拖动已选中的角到视图坐标（前置 CV 模式）
    func dragCornerFront(_ index: Int, viewPoint: CGPoint) {
        guard let layer = frontPreviewLayer, let depth = frontDepthMap else { return }
        let dev = layer.captureDevicePointConverted(fromLayerPoint: viewPoint)
        let nx = Float(dev.x), ny = Float(dev.y)
        if frontSize == .zero { frontSize = CGSize(width: CVPixelBufferGetWidth(depth), height: CVPixelBufferGetHeight(depth)) }
        if frontIntrinsics.cx == 0 { frontSetupIntrinsics(width: Int(frontSize.width), height: Int(frontSize.height)) }
        guard let d = sampleFrontDepth(depthMap: depth, nx: nx, ny: ny) else { return }
        let p = frontUnproject(nx: nx, ny: ny, d: d)
        cornerWorld[index] = p
        if adjustBase.count == 4 {
            adjustBase[index] = p
            nudgeOffsets[index] = .zero
        }
        if let frame = lastFrame {
            _ = frame // plane rebuild below is camera-space-agnostic
        }
        rebuildPlane()
        addPlanePreview()
        refreshCornerViews()
    }

    func refreshFrontCornerViews() {
        let pts = cornerWorld.compactMap { frontProjectToView($0) }
        DispatchQueue.main.async { self.cornerViews = pts }
    }

    // MARK: - 手部检测（前置）

    func processFrontHands(pixelBuffer: CVPixelBuffer, depthMap: CVPixelBuffer) {
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])
        do { try handler.perform([request]) } catch { return }

        if frontSize == .zero {
            frontSize = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        }
        if frontIntrinsics.cx == 0 {
            frontSetupIntrinsics(width: Int(frontSize.width), height: Int(frontSize.height))
        }
        if frontDepthMap == nil { frontDepthMap = depthMap }

        let results = request.results ?? []
        let tips: [VNHumanHandPoseObservation.JointName] = [.indexTip, .middleTip, .ringTip, .littleTip, .thumbTip]
        struct Cand { var world: simd_float3; var dist: Float }
        var candMap: [String: Cand] = [:]
        var debugPts: [CGPoint] = []
        var minDist: Float = .greatestFiniteMagnitude
        for (hi, obs) in results.enumerated() {
            guard let pts = try? obs.recognizedPoints(.all) else { continue }
            for (ti, tip) in tips.enumerated() {
                guard let p = pts[tip], Float(p.confidence) > minConfidence else { continue }
                // 前置图像是正向竖屏（未镜像），Vision 原点左下
                let vx = Float(p.location.x), vy = Float(p.location.y)
                let nx = vx
                let ny = 1 - vy
                guard let w = frontWorldPoint(nx: nx, ny: ny, depthMap: depthMap) else { continue }
                let dd = abs(simd_dot(w - planeOrigin, planeN))
                if dd < minDist { minDist = dd }
                candMap["\(hi):\(ti)"] = Cand(world: w, dist: dd)
                if let vp = frontProjectToView(w) { debugPts.append(vp) }
            }
        }
        let dbg = candMap.isEmpty ? "未检测到手" : String(format: "指尖距平面 %.1f cm（阈值 %.1f cm）", minDist * 100, enterDebug())
        DispatchQueue.main.async {
            self.candidateViews = debugPts
            self.debugInfo = dbg
        }

        let enter = touchEnter, exit = touchExit
        let maxF = maxFingers
        let nowTs = CACurrentMediaTime()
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
                if let p = prev { ema = p.ema * 0.5 + c.world * 0.5 } else { ema = c.world }
            } else {
                ema = prev?.ema ?? simd_float3(0, 0, 0)
            }
            let lastDown = prev?.lastDown ?? false
            var rawDown = false
            if let c = cand {
                let dist = abs(simd_dot(c.world - planeOrigin, planeN))
                rawDown = lastDown ? dist < exit : dist < enter
            }
            var effDown = lastDown
            var pendRaw = prev?.pendingRaw
            var pendSince = prev?.pendingSince ?? 0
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
                _ = c
                let a = min(max(simd_dot(ema - planeOrigin, planeU) / uu, 0), 1)
                let b = min(max(simd_dot(ema - planeOrigin, planeV) / vv, 0), 1)
                sx = (prev?.sx ?? a) * 0.4 + a * 0.6
                sy = (prev?.sy ?? b) * 0.4 + b * 0.6
            }
            var fx = sx, fy = sy
            if flipXNow { fx = 1 - fx }
            if flipYNow { fy = 1 - fy }
            var downSince = prev?.downSince ?? 0
            var downPos = prev?.downPos ?? ema
            if effDown && !lastDown { downSince = nowTs; downPos = ema }
            if !effDown && lastDown {
                let duration = nowTs - downSince
                let moved = simd_length(ema - downPos)
                if duration < 0.45 && moved < 0.05 { lastTapEnd = nowTs; lastTapPos = downPos }
            }
            if effDown { touches.append((key, ema, fx, fy)) }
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
            if let b = bestId { id = b } else { id = nextId; nextId = (nextId + 1) % 10000 }
            usedIds.insert(id)
            // 画圈位置：平面坐标反算相机空间点再投影
            let worldScreen = planeOrigin + planeU * (flipXNow ? 1 - t.x : t.x) + planeV * (flipYNow ? 1 - t.y : t.y)
            let vp = frontProjectToView(worldScreen) ?? .zero
            out.append(TouchFinger(id: id, x: t.x, y: t.y, down: true, vx: vp.x, vy: vp.y))
            newDown[id] = (t.x, t.y, t.world)
        }
        downFingers = newDown
        emit(fingers: out)
    }
}

/// 前置 CV 模式预览（AVCaptureVideoPreviewLayer）
struct FrontPreviewView: UIViewRepresentable {
    let engine: TouchEngine

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let v = PreviewUIView(frame: .zero)
        v.previewLayer.session = engine.capSession
        v.previewLayer.videoGravity = .resizeAspectFill
        if let conn = v.previewLayer.connection {
            if conn.isVideoOrientationSupported { conn.videoOrientation = .portrait }
            if conn.isVideoMirroringSupported { conn.isVideoMirrored = false }
        }
        engine.frontPreviewLayer = v.previewLayer

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        v.addGestureRecognizer(tap)
        let three = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleThree(_:)))
        three.numberOfTouchesRequired = 3
        three.cancelsTouchesInView = false
        v.addGestureRecognizer(three)
        context.coordinator.view = v
        return v
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(engine: engine) }

    final class Coordinator: NSObject {
        let engine: TouchEngine
        weak var view: PreviewUIView?
        init(engine: TouchEngine) { self.engine = engine }

        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            let p = g.location(in: v)
            let dev = v.previewLayer.captureDevicePointConverted(fromLayerPoint: p)
            if engine.calibrated && engine.adjustMode {
                // 调整模式：点/拖由上层拖动手势处理，这里不做事
                return
            }
            engine.addFrontCalibrationTap(deviceNorm: dev)
        }

        @objc func handleThree(_ g: UITapGestureRecognizer) {
            if g.state == .ended { engine.toggleBlackout() }
        }
    }
}
