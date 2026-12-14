import Foundation
import ARKit
import SceneKit
import SwiftUI
import simd
import UIKit
import Darwin
import AVFoundation

enum ViewMode: CaseIterable {
    // Follow the live ARKit camera by default; orbit/free remain available for inspection.
    case firstPerson, orbit, free

    var title: String {
        switch self {
        case .orbit: return "Орбита"
        case .free: return "Свободный"
        case .firstPerson: return "По iPhone"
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

struct ExportedOBJ: Identifiable {
    let id = UUID()
    let url: URL
}

// ARKit can deliver camera frames at 30–60 Hz. Keep counting every frame,
// but schedule UI work only when it can produce a visible update.
private struct FrameCallbackUpdate: Sendable {
    let shouldUpdateCamera: Bool
    let fps: Int?
}

private final class FrameCallbackGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastCameraUpdate: TimeInterval = 0
    private var lastFPSUpdate: TimeInterval = 0
    private var frameCount = 0

    func recordFrame(at now: TimeInterval) -> FrameCallbackUpdate {
        lock.lock()
        defer { lock.unlock() }

        frameCount += 1

        let shouldUpdateCamera = lastCameraUpdate == 0 || now - lastCameraUpdate >= 0.05
        if shouldUpdateCamera {
            lastCameraUpdate = now
        }

        var measuredFPS: Int?
        if lastFPSUpdate == 0 {
            lastFPSUpdate = now
        } else if now - lastFPSUpdate >= 1 {
            let interval = now - lastFPSUpdate
            measuredFPS = Int((Double(frameCount) / interval).rounded())
            frameCount = 0
            lastFPSUpdate = now
        }

        return FrameCallbackUpdate(
            shouldUpdateCamera: shouldUpdateCamera,
            fps: measuredFPS
        )
    }
}

@MainActor
final class ScannerController: NSObject, ObservableObject, ARSessionDelegate {
    @Published var isScanning = false
    @Published var status = "ГОТОВ"
    @Published var fps = "—"
    @Published var memoryUsage = "—"
    @Published var cpuUsage = "—"
    @Published var scanRate = "—"
    @Published var anchorCount = 0
    @Published var faceCount = 0
    @Published var elapsedText = "00:00"
    @Published var viewMode: ViewMode = .firstPerson
    @Published var isColorModeEnabled = false
    @Published var isTorchOn = false
    @Published var showAlert = false
    @Published var alertMessage = ""
    @Published var exportedOBJ: ExportedOBJ?

    let scene = SCNScene()
    private let session = ARSession()
    nonisolated private let frameCallbackGate = FrameCallbackGate()
    // Mesh conversion is CPU-heavy; serialize it off the main thread so SceneKit/SwiftUI stay responsive.
    nonisolated private let meshBuildQueue = DispatchQueue(label: "com.lidarforge.mesh-build", qos: .userInitiated)
    private weak var sceneView: SCNView?
    private weak var cameraNode: SCNNode?
    private var meshNodes: [UUID: SCNNode] = [:]
    private var anchors: [UUID: ARMeshAnchor] = [:]
    private var startDate: Date?
    private var elapsedBeforePause: TimeInterval = 0
    private var latestCameraTransform = matrix_identity_float4x4
    private var hasStarted = false
    private var previousCPUTime: Double?
    private var previousMetricTime: TimeInterval?
    private var previousFaceCount = 0
    private var scanGeneration: UInt64 = 0
    private var anchorBuildRevision: [UUID: UInt64] = [:]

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
        if let existingCamera = scene.rootNode.childNodes.first(where: { $0.camera != nil }) {
            cameraNode = existingCamera
        } else {
            let newCamera = SCNNode()
            newCamera.camera = SCNCamera()
            newCamera.camera?.zNear = 0.01
            newCamera.camera?.zFar = 100
            newCamera.simdTransform = latestCameraTransform
            scene.rootNode.addChildNode(newCamera)
            cameraNode = newCamera
        }
        sceneView.pointOfView = cameraNode
        sceneView.allowsCameraControl = viewMode != .firstPerson
        sceneView.cameraControlConfiguration.allowsTranslation = viewMode == .free
        session.delegate = self
    }

    private func makeConfiguration() -> ARWorldTrackingConfiguration {
        let configuration = ARWorldTrackingConfiguration()
        configuration.sceneReconstruction = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) ? .meshWithClassification : .mesh
        configuration.worldAlignment = .gravity
        // Plane detection is not used by this app; leaving it disabled avoids
        // doing extra ARKit work while reconstructing the mesh.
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
        // During scanning, keep the viewport aligned with the live iPhone pose.
        viewMode = .firstPerson
        sceneView?.allowsCameraControl = false
        applyFirstPersonCamera()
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

        // Pausing intentionally creates a recovery/export copy of the scan.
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

        scanGeneration &+= 1
        anchorBuildRevision.removeAll()
        meshNodes.values.forEach { $0.removeFromParentNode() }
        meshNodes.removeAll()
        anchors.removeAll()
        anchorCount = 0
        faceCount = 0
        elapsedBeforePause = 0
        startDate = nil
        hasStarted = false
        fps = "—"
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

    func toggleColorMode() {
        isColorModeEnabled.toggle()
        for (identifier, meshAnchor) in anchors {
            guard let geometry = MeshBuilder.makeGeometry(from: meshAnchor, colored: isColorModeEnabled) else { continue }
            let node = MeshBuilder.makeNode(geometry: geometry, transform: meshAnchor.transform)
            meshNodes[identifier]?.removeFromParentNode()
            scene.rootNode.addChildNode(node)
            meshNodes[identifier] = node
        }
    }


    func toggleTorch() {
        guard let device = AVCaptureDevice.default(
            .builtInWideAngleCamera,
            for: .video,
            position: .back
        ), device.hasTorch else {
            showError("Фонарик недоступен на этом устройстве.")
            return
        }

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            if isTorchOn {
                device.torchMode = .off
                isTorchOn = false
            } else {
                try device.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel)
                isTorchOn = true
            }
        } catch {
            showError("Не удалось переключить фонарик: \(error.localizedDescription)")
        }
    }

    func cycleViewMode() {
        let all = ViewMode.allCases
        let index = all.firstIndex(of: viewMode) ?? 0
        viewMode = all[(index + 1) % all.count]

        if viewMode == .firstPerson {
            sceneView?.allowsCameraControl = false
            applyFirstPersonCamera()
        } else {
            sceneView?.allowsCameraControl = true
            sceneView?.cameraControlConfiguration.allowsTranslation = viewMode == .free
        }
    }

    private func applyFirstPersonCamera() {
        guard let cameraNode else { return }
        cameraNode.simdTransform = latestCameraTransform
        sceneView?.pointOfView = cameraNode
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
                exportedOBJ = ExportedOBJ(url: url)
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

    private func updateElapsed() {
        let current = elapsedBeforePause + (startDate.map { Date().timeIntervalSince($0) } ?? 0)
        let seconds = max(0, Int(current))
        let updatedText = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        guard updatedText != elapsedText else { return }
        elapsedText = updatedText
    }

    nonisolated func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        Task { @MainActor [weak self] in self?.enqueueMeshBuilds(anchors) }
    }

    nonisolated func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        Task { @MainActor [weak self] in self?.enqueueMeshBuilds(anchors) }
    }

    private func enqueueMeshBuilds(_ incoming: [ARAnchor]) {
        let colored = isColorModeEnabled
        let generation = scanGeneration
        // Keep only the newest queued build for each anchor. High-detail geometry
        // can take time to convert, so stale results must never overwrite newer data.
        for item in incoming {
            guard let meshAnchor = item as? ARMeshAnchor else { continue }
            let identifier = meshAnchor.identifier
            let revision = (anchorBuildRevision[identifier] ?? 0) &+ 1
            anchorBuildRevision[identifier] = revision
            meshBuildQueue.async { [weak self] in
                let geometry = MeshBuilder.makeGeometry(from: meshAnchor, colored: colored)
                Task { @MainActor [weak self] in
                    self?.applyBuiltMesh(
                        geometry,
                        for: meshAnchor,
                        generation: generation,
                        revision: revision
                    )
                }
            }
        }
    }

    private func applyBuiltMesh(
        _ geometry: SCNGeometry?,
        for meshAnchor: ARMeshAnchor,
        generation: UInt64,
        revision: UInt64
    ) {
        guard isScanning,
              generation == scanGeneration,
              anchorBuildRevision[meshAnchor.identifier] == revision else { return }
        if let previous = anchors[meshAnchor.identifier] {
            faceCount = max(0, faceCount - previous.geometry.faces.count)
        }
        anchors[meshAnchor.identifier] = meshAnchor
        faceCount += meshAnchor.geometry.faces.count
        guard let geometry else {
            meshNodes[meshAnchor.identifier]?.removeFromParentNode()
            meshNodes.removeValue(forKey: meshAnchor.identifier)
            anchorCount = anchors.count
            return
        }
        let node = MeshBuilder.makeNode(geometry: geometry, transform: meshAnchor.transform)
        meshNodes[meshAnchor.identifier]?.removeFromParentNode()
        scene.rootNode.addChildNode(node)
        meshNodes[meshAnchor.identifier] = node
        anchorCount = anchors.count
    }

    nonisolated func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for anchor in anchors {
                self.anchorBuildRevision.removeValue(forKey: anchor.identifier)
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
        let update = frameCallbackGate.recordFrame(
            at: ProcessInfo.processInfo.systemUptime
        )
        guard update.shouldUpdateCamera || update.fps != nil else { return }

        let camera = frame.camera
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let measuredFPS = update.fps {
                self.fps = String(measuredFPS)
                self.updateResourceMetrics()
            }
            if update.shouldUpdateCamera {
                let orientation = self.sceneView?.window?.windowScene?.interfaceOrientation ?? .portrait
                self.latestCameraTransform = simd_inverse(camera.viewMatrix(for: orientation))
                self.updateElapsed()
                if self.viewMode == .firstPerson {
                    self.applyFirstPersonCamera()
                }
            }
        }
    }

    private func updateResourceMetrics() {
        let now = ProcessInfo.processInfo.systemUptime

        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if result == KERN_SUCCESS {
            let megabytes = Double(info.resident_size) / 1_048_576
            memoryUsage = String(format: "%.0f MB", megabytes)
        }

        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            let cpuSeconds = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
                + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
            if let previousCPUTime, let previousMetricTime {
                let elapsed = max(0.001, now - previousMetricTime)
                let cpuDelta = max(0, cpuSeconds - previousCPUTime)
                cpuUsage = String(format: "%.0f%%", min(999, cpuDelta / elapsed * 100))
                let faceDelta = max(0, faceCount - previousFaceCount)
                scanRate = "\(Int(Double(faceDelta) / elapsed)) тр./с"
            }
            previousCPUTime = cpuSeconds
            previousMetricTime = now
            previousFaceCount = faceCount
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopElapsedClock()
            self.isScanning = false
            self.status = "ОШИБКА СЕССИИ"
            self.updateElapsed()
            self.showError("ARKit не удалось запустить сканирование: \(message)")
        }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.stopElapsedClock()
            self.isScanning = false
            self.status = "СЕССИЯ ПРЕРВАНА"
            self.updateElapsed()
        }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        Task { @MainActor [weak self] in
            self?.status = "НАЖМИТЕ «СКАНИРОВАТЬ» ДЛЯ ПРОДОЛЖЕНИЯ"
        }
    }

}
