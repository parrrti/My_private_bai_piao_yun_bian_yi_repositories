import SwiftUI

struct ContentView: View {
    @StateObject private var engine = TouchEngine()
    @State private var hostText: String = ""
    @State private var portText: String = ""
    @State private var showSettings = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ARViewContainer(engine: engine)
                    .ignoresSafeArea()

                // 手指落点反馈
                ForEach(engine.fingers) { f in
                    Circle()
                        .fill(Color.cyan.opacity(0.7))
                        .frame(width: 36, height: 36)
                        .overlay(Circle().stroke(Color.white, lineWidth: 2))
                        .position(x: CGFloat(f.x) * geo.size.width,
                                  y: CGFloat(f.y) * geo.size.height)
                        .allowsHitTesting(false)
                }

                VStack {
                    // 顶部状态
                    HStack {
                        Text(engine.status)
                            .font(.footnote)
                            .padding(8)
                            .background(.black.opacity(0.6))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Spacer()
                        Text(String(format: "%.0f fps", engine.fps))
                            .font(.footnote)
                            .padding(8)
                            .background(.black.opacity(0.6))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .padding(.horizontal, 12)
                    Spacer()
                    // 底部控制条
                    HStack(spacing: 12) {
                        Button(engine.calibrated ? "重新标定" : "标定屏幕") {
                            engine.beginCalibration()
                        }
                        .buttonStyle(.borderedProminent)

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
            hostText = engine.currentHost()
            portText = String(engine.currentPort())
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
