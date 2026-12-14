import Foundation
import ARKit
import SceneKit
import SwiftUI
import simd

enum ViewMode: CaseIterable {
    case orbit, free, firstPerson

    var title: String {
        switch self {
        case .orbit: return "Орбита"
        case .free: return "Свободный"
        case .firstPerson: return "От первого лица"
        }
    }

    var symbol: String {
        switch self {
        case .orbit: return "arrow.trianglehead.2.clockwise.rotate.90"
        case .free: return "hand.draw"
        case .firstPerson: return "viewfinder"
        }
    }
}

@MainActor
final class ScannerController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var isScanning = false
    @Published var status = "ГОТОВ"
    @Published var fps = "—"
    @Published var anchorCount = 0
    @Published var faceCount = 0
    @Published var elapsedText = "00:00"
    @Published var viewMode: ViewMode = .orbit
    @Published var showAlert = false
    @Published var alertMessage = ""

    let scene = SCNScene()
    private let session = ARSession()
    private weak var sceneView: SCNView?
    private var meshNodes: [UUID: SCNNode] = [:]
    private var anchors: [UUID: ARMeshAnchor] = [:]
    private var startDate: Date?
    private var elapsedBeforePause: TimeInterval = 0
    private var frameCounter = 0
    private var lastFPSDate = Date()
    private var latestCameraTransform = matrix_identity_float4x4
    private var hasStarted = false

    func checkSupport() {
        guard ARWorldTrackingConfiguration.isSupported else {
            showError("Это устройство не поддерживает ARKit World Tracking.")
            return
        }
        guard ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) else {
            showError("Полигональное сканирование LiDAR на этом устройстве недоступно.")
            return
        }
        status = "ГОТОВ К СКАНИРОВАНИЮ"
    }

    func attach(sceneView: SCNView) {
        self.sceneView = sceneView
        if !scene.rootNode.childNodes.contains(where: { $0.camera != nil }) {
            let cameraNode = SCNNode()
            cameraNode.camera = SCNCamera()
            cameraNode.camera?.zFar = 100
            cameraNode.position = SCNVector3(0, 0, 1.8)
            scene.rootNode.addChildNode(cameraNode)
        }
        session.delegate = self
    }

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let configuration = ARWorldTrackingConfiguration()
        configuration.sceneReconstruction = .mesh
        configuration.planeDetection = [.horizontal, .vertical]
        configuration.worldAlignment = .gravity
        return configuration
    }

    func toggleScanning() {
        if isScanning {
            pauseScanning()
        } else {
            startScanning()
        }
    }

    private func startScanning() {
        guard ARWorldTrackingConfiguration.isSupported,
              ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) else {
            showError("LiDAR Mesh недоступен на этом устройстве.")
            return
        }

        if !hasStarted {
            elapsedBeforePause = 0
            hasStarted = true
        }
        startDate = Date()
        session.delegate = self
        session.run(makeConfiguration(), options: [])
        isScanning = true
        status = "СКАНИРОВАНИЕ"
    }

    private func pauseScanning() {
        session.pause()
        stopElapsedClock()
        isScanning = false
        status = "ПАУЗА"
        updateElapsed()

        if !anchors.isEmpty {
            saveOBJ(showConfirmation: false)
        }
    }

    private func stopElapsedClock() {
        if let startDate {
            elapsedBeforePause += Date().timeIntervalSince(startDate)
            self.startDate = nil
        }
    }

    func clearScan() {
        let shouldResumeScanning = isScanning
        session.pause()
        stopElapsedClock()

        meshNodes.values.forEach { $0.removeFromParentNode() }
        meshNodes.removeAll()
        anchors.removeAll()
        anchorCount = 0
        faceCount = 0
        elapsedBeforePause = 0
        startDate = nil
        hasStarted = false
        updateElapsed()

        if shouldResumeScanning {
            hasStarted = true
            startDate = Date()
            session.run(
                makeConfiguration(),
                options: [.resetTracking, .removeExistingAnchors]
            )
            isScanning = true
            status = "СКАНИРОВАНИЕ"
        } else {
            isScanning = false
            status = "ОЧИЩЕНО"
        }
    }

    func cycleViewMode() {
        let all = ViewMode.allCases
        let index = all.firstIndex(of: viewMode) ?? 0
        viewMode = all[(index + 1) % all.count]
        sceneView?.allowsCameraControl = viewMode != .firstPerson
        if viewMode == .firstPerson {
            applyFirstPersonCamera()
        }
    }

    private func applyFirstPersonCamera() {
        guard let cameraNode = scene.rootNode.childNodes.first(where: { $0.camera != nil }) else { return }
        cameraNode.simdTransform = latestCameraTransform
    }

    func saveOBJ() {
        saveOBJ(showConfirmation: true)
    }

    private func saveOBJ(showConfirmation: Bool) {
        guard !anchors.isEmpty else {
            if showConfirmation {
                showError("Пока нечего сохранять. Сначала выполните сканирование.")
            }
            return
        }

        do {
            let url = try OBJExporter.export(anchors: Array(anchors.values))
            if showConfirmation {
                alertMessage = "OBJ сохранён в папку «Файлы» приложения:\n\(url.lastPathComponent)"
                showAlert = true
            }
        } catch {
            if showConfirmation {
                showError("Не удалось сохранить OBJ: \(error.localizedDescription)")
            }
        }
    }

    private func showError(_ message: String) {
        alertMessage = message
        showAlert = true
    }

    private func updateCounts() {
        anchorCount = anchors.count
        faceCount = anchors.values.reduce(0) { $0 + $1.geometry.faces.count }
    }

    private func updateElapsed() {
        let current = elapsedBeforePause + (startDate.map { Date().timeIntervalSince($0) } ?? 0)
        let seconds = max(0, Int(current))
        let updatedText = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        // Avoid publishing an identical value on every AR camera frame.
        guard updatedText != elapsedText else { return }
        elapsedText = updatedText
    }

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        Task { @MainActor in
            self.process(anchors: anchors)
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        Task { @MainActor in
            self.process(anchors: anchors)
        }
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        Task { @MainActor in
            for anchor in anchors {
                if let removed = self.anchors.removeValue(forKey: anchor.identifier) {
                    self.faceCount = max(0, self.faceCount - removed.geometry.faces.count)
                }
                self.meshNodes[anchor.identifier]?.removeFromParentNode()
                self.meshNodes.removeValue(forKey: anchor.identifier)
            }
            self.anchorCount = self.anchors.count
        }
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let transform = frame.camera.transform
        Task { @MainActor in
            self.latestCameraTransform = transform
            self.frameCounter += 1
            let now = Date()
            let delta = now.timeIntervalSince(self.lastFPSDate)
            if delta >= 1 {
                self.fps = "\(Int(Double(self.frameCounter) / delta))"
                self.frameCounter = 0
                self.lastFPSDate = now
            }
            self.updateElapsed()
            if self.viewMode == .firstPerson {
                self.applyFirstPersonCamera()
            }
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            self.stopElapsedClock()
            self.isScanning = false
            self.status = "ОШИБКА СЕССИИ"
            self.updateElapsed()
            self.showError("ARKit не удалось запустить сканирование: \(message)")
        }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor in
            self.stopElapsedClock()
            self.isScanning = false
            self.status = "СЕССИЯ ПРЕРВАНА"
            self.updateElapsed()
        }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        Task { @MainActor in
            self.status = "НАЖМИТЕ «СКАНИРОВАТЬ» ДЛЯ ПРОДОЛЖЕНИЯ"
        }
    }

    @MainActor
    private func process(anchors newAnchors: [ARAnchor]) {
        guard isScanning else { return }
        for item in newAnchors {
            guard let meshAnchor = item as? ARMeshAnchor else { continue }
            if let previous = anchors[meshAnchor.identifier] {
                faceCount = max(0, faceCount - previous.geometry.faces.count)
            }
            anchors[meshAnchor.identifier] = meshAnchor
            faceCount += meshAnchor.geometry.faces.count
            guard let geometry = MeshBuilder.makeGeometry(from: meshAnchor) else { continue }
            let node = MeshBuilder.makeNode(geometry: geometry, transform: meshAnchor.transform)
            meshNodes[meshAnchor.identifier]?.removeFromParentNode()
            scene.rootNode.addChildNode(node)
            meshNodes[meshAnchor.identifier] = node
        }
        anchorCount = anchors.count
    }
}
