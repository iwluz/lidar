import Foundation
import ARKit
import SceneKit
import SwiftUI
import simd
import UIKit
import Darwin
import AVFoundation
import CoreVideo
import CoreLocation
import CoreImage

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
private struct DepthVoxelKey: Hashable { let x: Int; let y: Int; let z: Int }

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
final class ScannerController: NSObject, ObservableObject, ARSessionDelegate, CLLocationManagerDelegate {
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
    @Published var isDarknessMode = false
    @Published var depthPointCount = 0
    @Published var compassHeading = "КОМПАС: ВЫКЛ"
    @Published var isCompassEnabled = false
    @Published var isPhotoTextureEnabled = true
    @Published var showAlert = false
    @Published var alertMessage = ""
    @Published var exportedOBJ: ExportedOBJ?

    let scene = SCNScene()
    private let session = ARSession()
    private let locationManager = CLLocationManager()
    private let ciContext = CIContext()
    private var latestCameraImage: CGImage?
    private var latestCameraImageTime: TimeInterval = 0
    private var latestTextureCameraTransform = matrix_identity_float4x4
    private var latestTextureIntrinsics = matrix_identity_float3x3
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
    private var didApplyDefaultCompassState = false
    private var previousCPUTime: Double?
    private var previousMetricTime: TimeInterval?
    private var previousFaceCount = 0
    private var scanGeneration: UInt64 = 0
    private var anchorBuildRevision: [UUID: UInt64] = [:]
    private var depthVoxels: [DepthVoxelKey: SIMD3<Float>] = [:]
    private var depthPointNode: SCNNode?
    private var lastDepthUpdate: TimeInterval = 0
    private let depthVoxelSize: Float = 0.008
    private let maximumDepthVoxels = 100_000

    func checkSupport() {
        guard ARWorldTrackingConfiguration.isSupported else {
            showError("Это устройство не поддерживает ARKit World Tracking.")
            return
        }
        guard ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) else {
            showError("Полигональное сканирование LiDAR на этом устройстве недоступно.")
            return
        }
        locationManager.delegate = self
        status = "ГОТОВ К СКАНИРОВАНИЮ"

        // Compass starts automatically on first launch. If iOS has not asked
        // for permission yet, request it once; denied access never blocks scanning.
        if !didApplyDefaultCompassState {
            didApplyDefaultCompassState = true
            enableCompass(showErrorIfUnavailable: false)
        }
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
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            configuration.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
        }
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
        depthVoxels.removeAll()
        depthPointNode?.removeFromParentNode()
        depthPointNode = nil
        depthPointCount = 0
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
        // Use the same background rebuild path as photo texturing. This keeps
        // the two rendering modes composable and avoids blocking the UI thread.
        enqueueMeshBuilds(Array(anchors.values))
    }



    func togglePhotoTexture() {
        isPhotoTextureEnabled.toggle()
        // Rebuild existing anchors immediately so the switch affects the scan
        // already on screen, not only anchors ARKit happens to update later.
        enqueueMeshBuilds(Array(anchors.values))
        if isPhotoTextureEnabled {
            status = latestCameraImage == nil
                ? "ФОТОТЕКСТУРА · ОЖИДАНИЕ КАДРА"
                : "ФОТОТЕКСТУРА ВКЛ"
        } else {
            status = "ФОТОТЕКСТУРА ВЫКЛ"
        }
    }

    func toggleCompass() {
        if isCompassEnabled {
            locationManager.stopUpdatingHeading()
            isCompassEnabled = false
            compassHeading = "КОМПАС: ВЫКЛ"
            return
        }
        enableCompass(showErrorIfUnavailable: true)
    }

    private func enableCompass(showErrorIfUnavailable: Bool) {
        guard CLLocationManager.headingAvailable() else {
            isCompassEnabled = false
            compassHeading = "КОМПАС: НЕДОСТУПЕН"
            if showErrorIfUnavailable {
                showError("Магнитный компас недоступен на этом устройстве.")
            }
            return
        }

        isCompassEnabled = true
        compassHeading = "КОМПАС: ПОИСК"
        locationManager.delegate = self
        locationManager.headingFilter = 2
        locationManager.headingOrientation = .portrait

        switch locationManager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            locationManager.startUpdatingHeading()
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            isCompassEnabled = false
            compassHeading = "КОМПАС: НЕТ ДОСТУПА"
            if showErrorIfUnavailable {
                showError("Разрешите доступ к геопозиции в настройках iOS, чтобы использовать компас.")
            }
        @unknown default:
            isCompassEnabled = false
            compassHeading = "КОМПАС: НЕДОСТУПЕН"
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard isCompassEnabled else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            manager.startUpdatingHeading()
        case .denied, .restricted:
            manager.stopUpdatingHeading()
            isCompassEnabled = false
            compassHeading = "КОМПАС: НЕТ ДОСТУПА"
        case .notDetermined: break
        @unknown default: break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.headingAccuracy >= 0 else {
            compassHeading = "КОМПАС: КАЛИБРОВКА"
            return
        }
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        guard heading >= 0 else { return }
        compassHeading = String(format: "КОМПАС: %.0f°", heading)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard isCompassEnabled else { return }
        compassHeading = "КОМПАС: НЕТ СИГНАЛА"
    }

    func toggleDarknessMode() {
        isDarknessMode.toggle()
        status = isDarknessMode ? (isScanning ? "КРОМЕШНАЯ ТЕМНОТА · LiDAR" : "РЕЖИМ ТЕМНОТЫ ГОТОВ") : (isScanning ? "СКАНИРОВАНИЕ" : "ГОТОВ К СКАНИРОВАНИЮ")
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
        let photoTexture = isPhotoTextureEnabled ? latestCameraImage : nil
        let cameraTransform = latestTextureCameraTransform
        let cameraIntrinsics = latestTextureIntrinsics
        let generation = scanGeneration
        // Keep only the newest queued build for each anchor. High-detail geometry
        // can take time to convert, so stale results must never overwrite newer data.
        for item in incoming {
            guard let meshAnchor = item as? ARMeshAnchor else { continue }
            let identifier = meshAnchor.identifier
            let revision = (anchorBuildRevision[identifier] ?? 0) &+ 1
            anchorBuildRevision[identifier] = revision
            meshBuildQueue.async { [weak self] in
                let geometry = MeshBuilder.makeGeometry(from: meshAnchor, colored: colored, cameraImage: photoTexture, cameraTransform: cameraTransform, cameraIntrinsics: cameraIntrinsics)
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
        guard generation == scanGeneration,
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
        let capturedImage = frame.capturedImage
        let frameTimestamp = frame.timestamp
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.updateDepthCloud(from: frame)
            if self.isPhotoTextureEnabled && frameTimestamp - self.latestCameraImageTime >= 0.45 {
                let image = CIImage(cvPixelBuffer: capturedImage)
                self.latestCameraImage = self.ciContext.createCGImage(image, from: image.extent)
                self.latestCameraImageTime = frameTimestamp
                self.latestTextureCameraTransform = camera.transform
                self.latestTextureIntrinsics = camera.intrinsics
            }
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


    // Fuse per-frame LiDAR depth into a world-space voxel cloud. ARKit's camera
    // transform already incorporates visual-inertial tracking (gyro + accelerometer).
    // We deliberately do not integrate raw IMU readings a second time.
    private func updateDepthCloud(from frame: ARFrame) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDepthUpdate >= 0.18 else { return }
        lastDepthUpdate = now

        guard let depth = frame.smoothedSceneDepth ?? frame.sceneDepth else { return }
        let depthMap = depth.depthMap
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        guard width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddress(depthMap) else { return }
        let rowBytes = CVPixelBufferGetBytesPerRow(depthMap)
        let intrinsics = frame.camera.intrinsics
        let imageResolution = frame.camera.imageResolution
        let sx = Float(width) / Float(imageResolution.width)
        let sy = Float(height) / Float(imageResolution.height)
        let fx = intrinsics.columns.0.x * sx
        let fy = intrinsics.columns.1.y * sy
        let cx = intrinsics.columns.2.x * sx
        let cy = intrinsics.columns.2.y * sy
        guard fx > 0, fy > 0 else { return }

        let confidenceBase: UnsafeMutableRawPointer? = depth.confidenceMap.flatMap {
            CVPixelBufferLockBaseAddress($0, .readOnly)
            return CVPixelBufferGetBaseAddress($0)
        }
        defer {
            if let confidence = depth.confidenceMap, confidenceBase != nil {
                CVPixelBufferUnlockBaseAddress(confidence, .readOnly)
            }
        }
        let confidenceWidth = depth.confidenceMap.map { CVPixelBufferGetWidth($0) } ?? width
        let confidenceHeight = depth.confidenceMap.map { CVPixelBufferGetHeight($0) } ?? height
        let confidenceRowBytes = depth.confidenceMap.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        let cameraTransform = frame.camera.transform
        let sampleStep = max(3, max(width, height) / 72)
        var inserted = 0
        for y in Swift.stride(from: 0, to: height, by: sampleStep) {
            for x in Swift.stride(from: 0, to: width, by: sampleStep) {
                if let confidenceBase {
                    let cxp = min(confidenceWidth - 1, x * confidenceWidth / width)
                    let cyp = min(confidenceHeight - 1, y * confidenceHeight / height)
                    let confidence = confidenceBase.advanced(by: cyp * confidenceRowBytes + cxp).load(as: UInt8.self)
                    if confidence < 2 { continue }
                }
                let z = base.advanced(by: y * rowBytes + x * MemoryLayout<Float>.size).load(as: Float.self)
                guard z.isFinite, z >= 0.15, z <= 5.0 else { continue }
                let local = SIMD4<Float>((Float(x) - cx) * z / fx,
                                         -(Float(y) - cy) * z / fy,
                                         -z, 1)
                let world4 = cameraTransform * local
                let world = SIMD3<Float>(world4.x, world4.y, world4.z)
                let key = DepthVoxelKey(
                    x: Int(floor(world.x / depthVoxelSize)),
                    y: Int(floor(world.y / depthVoxelSize)),
                    z: Int(floor(world.z / depthVoxelSize))
                )
                if depthVoxels[key] == nil {
                    if depthVoxels.count >= maximumDepthVoxels { continue }
                    depthVoxels[key] = world
                    inserted += 1
                }
            }
        }
        guard inserted > 0 else { return }
        depthPointCount = depthVoxels.count
        rebuildDepthPointNode()
    }

    private func rebuildDepthPointNode() {
        let points = Array(depthVoxels.values)
        guard !points.isEmpty else { return }
        var vertices = points.map { SCNVector3($0.x, $0.y, $0.z) }
        let source = SCNGeometrySource(vertices: vertices)
        let indices = Array(UInt32(0)..<UInt32(vertices.count))
        let indexData = indices.withUnsafeBufferPointer { buffer in
            Data(bytes: buffer.baseAddress!, count: buffer.count * MemoryLayout<UInt32>.size)
        }
        let element = SCNGeometryElement(data: indexData,
                                         primitiveType: .point,
                                         primitiveCount: indices.count,
                                         bytesPerIndex: MemoryLayout<UInt32>.size)
        let geometry = SCNGeometry(sources: [source], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor(red: 0.1, green: 0.9, blue: 1.0, alpha: 1)
        material.emission.contents = UIColor(red: 0.05, green: 0.45, blue: 0.65, alpha: 1)
        material.lightingModel = .constant
        material.isDoubleSided = true
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        depthPointNode?.removeFromParentNode()
        scene.rootNode.addChildNode(node)
        depthPointNode = node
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
