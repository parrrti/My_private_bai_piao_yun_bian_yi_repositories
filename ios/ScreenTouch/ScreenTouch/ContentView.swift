import SwiftUI
import simd
import UIKit

/// 异形屏（灵动岛/刘海）上下安全区
func notchTop() -> CGFloat {
    (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first?.safeAreaInsets.top) ?? 0
}
func notchBottom() -> CGFloat {
    (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }.first?.safeAreaInsets.bottom) ?? 0
}

struct ContentView: View {
    @StateObject private var engine = TouchEngine()
    @State private var showSettings = false
    @State private var showDepth = true
    @State private var showCornerPicker = false
    @State private var pinchBase: CGFloat = 1.0

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Group {
                    if engine.useFrontCamera {
                        FrontPreviewView(engine: engine)
                    } else {
                        ARViewContainer(engine: engine)
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(!engine.adjustMode)

                // 调位置：选中角后，在画面上点击/拖动 = 移动该角
                if engine.adjustMode && engine.selectedCorner != nil {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("screen"))
                                .onChanged { v in
                                    if let sel = engine.selectedCorner {
                                        engine.dragCorner(sel, to: v.location)
                                    }
                                }
                                .onEnded { _ in engine.dragEnded() }
                        )
                }

                // 指尖检测调试点（所有检测到的手指尖）
                ForEach(Array(engine.candidateViews.enumerated()), id: \.offset) { _, p in
                    Circle()
                        .fill(Color.yellow.opacity(0.55))
                        .frame(width: 10, height: 10)
                        .position(p)
                        .allowsHitTesting(false)
                }

                // 手指落点反馈
                ForEach(engine.fingers) { f in
                    Circle()
                        .fill(Color.cyan.opacity(0.7))
                        .frame(width: 36, height: 36)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        .position(x: f.vx, y: f.vy)
                        .allowsHitTesting(false)
                }

                // 屏幕四角微调手柄
                if engine.adjustMode && engine.cornerViews.count == 4 {
                    ForEach(0..<4, id: \.self) { i in
                        Circle()
                            .fill(engine.selectedCorner == i ? Color.red.opacity(0.9) : Color.orange.opacity(0.85))
                            .frame(width: 56, height: 56)
                            .overlay(Text("\(i + 1)").foregroundStyle(.white).font(.headline.bold()))
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .position(engine.cornerViews[i])
                            .allowsHitTesting(false)
                    }
                }

                VStack(spacing: 8) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(engine.status)
                                .font(.footnote)
                                .padding(8)
                                .background(.black.opacity(0.6))
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            if engine.calibrated {
                                Button("自动定位") { engine.autoLocate() }
                                    .font(.caption)
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 6) {
                            Text(String(format: "%.0f fps", engine.fps))
                                .font(.footnote)
                                .padding(6)
                                .background(.black.opacity(0.6))
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            if showDepth, let d = engine.depthImage {
                                Image(uiImage: d)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 96, height: 72)
                                    .clipped()
                                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.6), lineWidth: 1))
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .onTapGesture { showDepth = false }
                            } else {
                                Text("深度")
                                    .font(.footnote)
                                    .padding(4)
                                    .background(.black.opacity(0.6))
                                    .foregroundStyle(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .onTapGesture { showDepth = true }
                            }
                        }
                    }
                    .padding(.horizontal, 12)

                    // 连接状态
                    HStack(spacing: 6) {
                        Circle().fill(engine.connected ? Color.green : Color.red).frame(width: 8, height: 8)
                        Text(engine.linkInfo)
                            .font(.caption2)
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.black.opacity(0.6))
                    .clipShape(Capsule())

                    if engine.calibrated && !engine.debugInfo.isEmpty {
                        Text(engine.debugInfo)
                            .font(.caption2)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.55))
                            .foregroundStyle(.yellow)
                            .clipShape(Capsule())
                    }

                    if engine.calibProgress > 0 && !engine.calibrated {
                        Text("标定 \(engine.calibProgress)/4")
                            .font(.caption)
                            .padding(6)
                            .background(.black.opacity(0.6))
                            .foregroundStyle(.yellow)
                            .clipShape(Capsule())
                    }

                    Spacer()

                    if engine.adjustMode && engine.selectedCorner == nil && engine.calibrated {
                        Text("点下方「选择」选角，再在画面上点/拖定位，或用下方 ± 偏移")
                            .font(.caption2)
                            .padding(6)
                            .background(.black.opacity(0.65))
                            .foregroundStyle(.yellow)
                            .clipShape(Capsule())
                    }

                    // 选中角的 XYZ 偏移微调
                    if engine.adjustMode, let sel = engine.selectedCorner, sel < engine.nudgeOffsets.count {
                        VStack(spacing: 4) {
                            Text("已选 角\(sel + 1) · 偏移微调").font(.caption2.bold()).foregroundStyle(.yellow)
                            ForEach(0..<3, id: \.self) { axis in
                                HStack(spacing: 6) {
                                    Text(["X", "Y", "Z"][axis]).font(.caption.bold()).foregroundStyle(.white).frame(width: 16)
                                    Text(String(format: "%+.0f mm", valueMM(engine.nudgeOffsets[sel], axis)))
                                        .font(.caption.monospacedDigit()).foregroundStyle(.yellow).frame(width: 60)
                                    Button("-10") { engine.nudgeSelectedCorner(axis: axis, deltaMeters: -0.01) }
                                    Button("-1") { engine.nudgeSelectedCorner(axis: axis, deltaMeters: -0.001) }
                                    Button("+1") { engine.nudgeSelectedCorner(axis: axis, deltaMeters: 0.001) }
                                    Button("+10") { engine.nudgeSelectedCorner(axis: axis, deltaMeters: 0.01) }
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                            }
                            Button("复原此角") { engine.resetSelectedCorner() }
                                .font(.caption2)
                                .buttonStyle(.bordered)
                        }
                        .padding(8)
                        .background(.black.opacity(0.65))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    // 原生相机缩放
                    HStack(spacing: 8) {
                        Text(String(format: "x%.1f", engine.nativeZoom))
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                        Slider(value: $engine.nativeZoom, in: 1.0...3.0, step: 0.1)
                            .frame(width: 160)
                        Button("1x") { engine.nativeZoom = 1.0 }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    }
                    .padding(8)
                    .background(.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    // 底部控制条
                    HStack(spacing: 10) {
                        Button(engine.useFrontCamera ? (engine.calibrated ? "重新标定" : "标定屏幕") : (engine.calibrated ? "重新标定" : "标定屏幕")) {
                            engine.beginCalibration()
                        }
                        .buttonStyle(.borderedProminent)

                        if engine.calibrated {
                            Button(engine.adjustMode ? "完成调整" : "调位置") {
                                engine.toggleAdjustMode()
                            }
                            .buttonStyle(.bordered)
                        }
                        if engine.adjustMode {
                            Button("选择") { showCornerPicker = true }
                                .buttonStyle(.borderedProminent)
                        }
                        if (engine.calibProgress > 0 && !engine.calibrated) || engine.frontJointActive {
                            Button("取消") {
                                if engine.frontJointActive { engine.cancelJointCalibration() } else { engine.cancelCalibration() }
                            }
                            .buttonStyle(.bordered)
                        }

                        Button(engine.sendEnabled ? "暂停" : "继续") {
                            engine.sendEnabled.toggle()
                        }
                        .buttonStyle(.bordered)

                        Button("设置") { showSettings.toggle() }
                            .buttonStyle(.bordered)
                    }
                    .padding(.bottom, 12)
                }
                .padding(.top, notchTop() + 6)
                .padding(.bottom, notchBottom())
                .ignoresSafeArea(.keyboard)
                .allowsHitTesting(!engine.blackedOut)

                if engine.blackedOut {
                    Color.black
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .coordinateSpace(name: "screen")
            .confirmationDialog("选择要调整的角", isPresented: $showCornerPicker, titleVisibility: .visible) {
                Button("选择角一（左上）") { engine.selectCorner(0) }
                Button("选择角二（右上）") { engine.selectCorner(1) }
                Button("选择角三（左下）") { engine.selectCorner(2) }
                Button("选择角四（右下）") { engine.selectCorner(3) }
                Button("取消", role: .cancel) {}
            }
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { v in
                        engine.nativeZoom = min(max(pinchBase * v, 1.0), 3.0)
                    }
                    .onEnded { _ in
                        pinchBase = engine.nativeZoom
                    }
            )
            .onAppear { pinchBase = engine.nativeZoom }
        }
        .ignoresSafeArea()
        .statusBarHidden(engine.blackedOut)
        .persistentSystemOverlays(engine.blackedOut ? .hidden : .automatic)
        .sheet(isPresented: $showSettings) {
            SettingsView(engine: engine)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            engine.start()
        }
    }
}

func valueMM(_ v: simd_float3, _ axis: Int) -> Float {
    switch axis {
    case 0: return v.x * 1000
    case 1: return v.y * 1000
    default: return v.z * 1000
    }
}

struct SettingsView: View {
    @ObservedObject var engine: TouchEngine
    @Environment(\.dismiss) var dismiss
    @State private var host = ""
    @State private var port = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("电脑地址") {
                    TextField("IP", text: $host)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("端口", text: $port)
                        .keyboardType(.numberPad)
                }
                Section("相机") {
                    Toggle("前置原深感摄像头（放屏幕侧面，深度触控区域）", isOn: $engine.useFrontCamera)
                    Toggle("高精度深度（平滑深度图）", isOn: $engine.highPrecision)
                        .disabled(engine.useFrontCamera)
                        .opacity(engine.useFrontCamera ? 0.4 : 1)
                    Text("后置 = 广角+LiDAR。前置 = 手机对准屏幕固定，实时把相机画面发到电脑；电脑浏览器打开 http://<电脑IP>:8766 ，直接在画面上依次点屏幕四角（左上→右上→左下→右下）确认，手机会按深度自动算出四角 3D 位置锁定；之后屏幕前检测区域里出现物体就算触控。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("识别（仅后置手指识别）") {
                    HStack {
                        Text(String(format: "指尖置信度阈值 %.2f", engine.minConfidence))
                        Slider(value: $engine.minConfidence, in: 0.15...0.80, step: 0.05)
                    }
                    .disabled(engine.useFrontCamera)
                    .opacity(engine.useFrontCamera ? 0.4 : 1)
                    Text("调高更不容易误触，调低更容易识别到手指（默认 0.40）。前置模式不用手指识别，此项无效。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("快捷操作") {
                    Text("三指同时轻点屏幕：全屏纯黑（再点一次恢复）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("电脑屏幕分辨率（决定矩形比例）") {
                    TextField("宽", value: $engine.screenW, format: .number)
                        .keyboardType(.numberPad)
                    TextField("高", value: $engine.screenH, format: .number)
                        .keyboardType(.numberPad)
                    Text(String(format: "比例 %.2f : 1，拟合矩形会保持这个比例等比例缩放", Double(engine.screenW) / Double(max(engine.screenH, 1))))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("坐标方向") {
                    Toggle("左右翻转 X", isOn: $engine.flipX)
                    Toggle("上下翻转 Y", isOn: $engine.flipY)
                    Text("手在右上角鼠标跑到左下角时，X 和 Y 都翻转即可。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("AI 本地训练（前置）") {
                    Stepper("训练轮数：\(engine.aiEpochs) 轮（无上限，越多越准也越慢）", value: $engine.aiEpochs, in: 50...100000000, step: 50)
                    Text(engine.aiStatus)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text("训练在 iPhone 的 Metal GPU 上做，推理也在 iPhone 本地；电脑网页点「开始采集」后，把手指放到屏幕目标位置再按电脑空格确认，采集完点「训练」。模型输入为 14 维深度 + 8 维 RGB + 8 维 Vision 手指关键点特征（共 30 维），先只做单指点击。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("触摸") {
                    Stepper("最多同时 \(engine.maxFingers) 根手指", value: $engine.maxFingers, in: 1...10)
                    HStack {
                        Text(String(format: "碰到阈值 %.0f mm", engine.touchEnter * 1000))
                        Slider(value: $engine.touchEnter, in: engine.useFrontCamera ? 0.0005...0.01 : 0.005...0.12, step: 0.0005)
                    }
                    HStack {
                        Text(String(format: "离开阈值 %.0f mm", engine.touchExit * 1000))
                        Slider(value: $engine.touchExit, in: 0.01...0.20, step: 0.001)
                    }
                    .disabled(engine.useFrontCamera)
                    .opacity(engine.useFrontCamera ? 0.4 : 1)
                    if engine.useFrontCamera {
                        HStack {
                            Text(String(format: "检测区域厚度 %.0f mm", engine.frontZoneDepth * 1000))
                            Slider(value: $engine.frontZoneDepth, in: 0.002...0.35, step: 0.001)
                        }
                    }
                }
                Section {
                    Text("后置 LiDAR：阈值是指尖到屏幕平面的距离。前置模式：手机放屏幕侧面，标定时在电脑屏幕上依次点四角；之后屏幕前方 起点~起点+厚度 的空间里出现物体就算触控。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("设置")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        engine.setHost(host.trimmingCharacters(in: .whitespaces))
                        if let p = Int(port) { engine.setPort(p) }
                        dismiss()
                    }
                }
            }
            .onAppear {
                host = engine.currentHost()
                port = String(engine.currentPort())
            }
        }
    }
}
