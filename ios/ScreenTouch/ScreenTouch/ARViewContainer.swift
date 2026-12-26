import SwiftUI
import ARKit
import SceneKit

struct ARViewContainer: UIViewRepresentable {
    @ObservedObject var engine: TouchEngine

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = engine.session
        view.automaticallyUpdatesLighting = false
        view.scene = SCNScene()
        view.rendersContinuously = true
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        context.coordinator.view = view
        engine.attach(view: view)
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(engine: engine) }

    final class Coordinator: NSObject {
        let engine: TouchEngine
        weak var view: ARSCNView?
        init(engine: TouchEngine) { self.engine = engine }

        @objc func handleTap(_ g: UITapGestureRecognizer) {
            guard let v = view else { return }
            engine.addCalibrationTap(viewPoint: g.location(in: v), viewSize: v.bounds.size)
        }
    }
}
