import SwiftUI

struct ContentView: View {
    @StateObject private var engine = TouchEngine()
    @State private var showSettings = false
    @State private var showDepth = true

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ARViewContainer(engine: engine)
                    .scaleEffect(engine.zoom)
                    .clipped()
                    .ignoresSafeArea()

                // 手指落点反馈（换算到缩放后的显示坐标）
                ForEach(engine.fingers) { f in
                    let zx = (CGFloat(f.x) - 0.5) * engine.zoom + 0.5
                    let zy = (CGFloat(f.y) - 0.5) * engine.zoom + 0.5
                    Circle()
                        .fill(Color.cyan.opacity(0.7))
                        .frame(width: 36, height: 36)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        .position(x: zx * geo.size.width, y: zy * geo.size.height)
                        .allowsHitTesting(false)
                }

                VStack(spacing: 8) {
                    HStack(alignment: .top) {
                        Text(engine.status)
                            .font(.footnote)
                            .padding(8)
                            .background(.black.opacity(0.6))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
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

                    if engine.calibProgress > 0 && !engine.calibrated {
                        Text("标定 \(engine.calibProgress)/4")
                            .font(.caption)
                            .padding(6)
                            .background(.black.opacity(0.6))
                            .foregroundStyle(.yellow)
                            .clipShape(Capsule())
                    }

                    Spacer()

                    // 相机缩放
                    HStack(spacing: 8) {
                        Text(String(format: "x%.1f", engine.zoom))
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                        Slider(value: $engine.zoom, in: 1.0...3.0, step: 0.1)
                            .frame(width: 160)
                        Button("1x") { engine.zoom = 1.0 }
                            .font(.caption)
                            .buttonStyle(.bordered)
                    }
                    .padding(8)
                    .background(.black.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                    // 底部控制条
                    HStack(spacing: 12) {
                        Button(engine.calibrated ? "重新标定" : "标定屏幕") {
                            engine.beginCalibration()
                        }
                        .buttonStyle(.borderedProminent)

                        if engine.calibProgress > 0 && !engine.calibrated {
                            Button("取消") { engine.cancelCalibration() }
                                .buttonStyle(.bordered)
                        }

                        Button(engine.sendEnabled ? "暂停" : "继续") {
                            engine.sendEnabled.toggle()
                        }
                        .buttonStyle(.bordered)

                        Button("设置") { showSettings.toggle() }
                            .buttonStyle(.bordered)
                    }
                    .padding(.bottom, 24)
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(engine: engine)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            engine.start()
        }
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
                Section("触摸") {
                    Stepper("最多同时 \(engine.maxFingers) 根手指", value: $engine.maxFingers, in: 1...10)
                    HStack {
                        Text(String(format: "碰到阈值 %.0f mm", engine.touchEnter * 1000))
                        Slider(value: $engine.touchEnter, in: 0.005...0.05, step: 0.001)
                    }
                    HStack {
                        Text(String(format: "离开阈值 %.0f mm", engine.touchExit * 1000))
                        Slider(value: $engine.touchExit, in: 0.01...0.08, step: 0.001)
                    }
                }
                Section {
                    Text("触摸阈值是手指尖到屏幕平面的距离。屏幕大、站得远就调大一点。")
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
