import SwiftUI
import SceneKit
import UIKit
import ARKit
import AVFoundation

private enum DiagnosticState {
    case pending
    case success
    case warning
    case failure

    var color: Color {
        switch self {
        case .pending: return .gray
        case .success: return .green
        case .warning: return .orange
        case .failure: return .red
        }
    }

    var symbol: String {
        switch self {
        case .pending: return "circle.dashed"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .pending: return "ОЖИДАНИЕ"
        case .success: return "ГОТОВО"
        case .warning: return "ОЖИДАЕТ"
        case .failure: return "ОШИБКА"
        }
    }
}

private struct DiagnosticCheck: Identifiable {
    let id: String
    let title: String
    var detail: String
    var state: DiagnosticState = .pending
}

@MainActor
private final class StartupDiagnostics: ObservableObject {
    @Published var checks: [DiagnosticCheck] = [
        DiagnosticCheck(id: "ui", title: "SwiftUI · интерфейс", detail: "Подготовка главного экрана"),
        DiagnosticCheck(id: "scene", title: "SceneKit · 3D-движок", detail: "Подготовка трёхмерной сцены"),
        DiagnosticCheck(id: "tracking", title: "ARKit · World Tracking", detail: "Проверка поддержки отслеживания"),
        DiagnosticCheck(id: "lidar", title: "LiDAR · Mesh Reconstruction", detail: "Проверка сканирования геометрии"),
        DiagnosticCheck(id: "camera", title: "Камера · доступ", detail: "Проверка разрешения камеры"),
        DiagnosticCheck(id: "storage", title: "OBJ · хранилище", detail: "Проверка записи файлов"),
        DiagnosticCheck(id: "session", title: "AR-сессия · запуск", detail: "Будет проверена при начале сканирования")
    ]
    @Published var isVisible = true
    @Published var isFinished = false
    private var hasRun = false

    var completedCount: Int {
        checks.filter { $0.state != .pending }.count
    }

    var failureCount: Int {
        checks.filter { $0.state == .failure }.count
    }

    func dismiss() {
        withAnimation(.easeInOut(duration: 0.3)) {
            isVisible = false
        }
    }

    func run() async {
        guard !hasRun else { return }
        hasRun = true

        await update(0, .success, "Главный экран и диагностическая панель загружены")
        await update(1, .success, "SceneKit доступен; 3D-сцена подготовлена")

        let trackingSupported = ARWorldTrackingConfiguration.isSupported
        await update(
            2,
            trackingSupported ? .success : .failure,
            trackingSupported ? "ARKit World Tracking поддерживается устройством" : "Устройство не поддерживает ARKit World Tracking"
        )

        let lidarSupported = trackingSupported && ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        await update(
            3,
            lidarSupported ? .success : .failure,
            lidarSupported ? "Режим построения LiDAR-сетки доступен" : "LiDAR Mesh недоступен на этом устройстве"
        )

        let cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let cameraAllowed: Bool
        if cameraStatus == .authorized {
            cameraAllowed = true
        } else if cameraStatus == .notDetermined {
            cameraAllowed = await AVCaptureDevice.requestAccess(for: .video)
        } else {
            cameraAllowed = false
        }
        await update(
            4,
            cameraAllowed ? .success : .failure,
            cameraAllowed ? "Доступ к камере разрешён" : "Нет доступа. Разреши камеру в Настройки → Конфиденциальность"
        )

        let testURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lidarforge-check-\(UUID().uuidString).tmp")
        let storageWorks: Bool
        do {
            try Data("LiDARForge".utf8).write(to: testURL, options: .atomic)
            try FileManager.default.removeItem(at: testURL)
            storageWorks = true
        } catch {
            storageWorks = false
        }
        await update(
            5,
            storageWorks ? .success : .failure,
            storageWorks ? "Тестовая запись и удаление файла прошли успешно" : "Не удалось записать тестовый файл"
        )

        await update(6, .warning, "Сессия стартует после нажатия кнопки «Сканировать»")
        isFinished = true
    }

    private func update(_ index: Int, _ state: DiagnosticState, _ detail: String) async {
        try? await Task.sleep(nanoseconds: 280_000_000)
        withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) {
            checks[index].state = state
            checks[index].detail = detail
        }
    }
}

struct ContentView: View {
    @StateObject private var scanner = ScannerController()
    @StateObject private var diagnostics = StartupDiagnostics()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                header

                MeshSceneView(scanner: scanner)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                statsPanel
                controls
            }
            .padding(.top, 8)
        }
        .onAppear {
            scanner.checkSupport()
            Task { await diagnostics.run() }
        }
        .overlay {
            if diagnostics.isVisible {
                StartupDiagnosticsOverlay(diagnostics: diagnostics)
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .alert("LiDARForge", isPresented: $scanner.showAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(scanner.alertMessage)
        }
        .sheet(item: $scanner.exportedOBJ) { exported in
            ActivityView(activityItems: [exported.url])
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("LiDARForge")
                    .font(.system(size: 25, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("3D-СКАНЕР ПРОСТРАНСТВА")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(.gray)
            }
            Spacer()
            Circle()
                .fill(scanner.isScanning ? Color.green : Color.gray)
                .frame(width: 9, height: 9)
            Text(scanner.status)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 4)
    }

    private var statsPanel: some View {
        VStack(spacing: 7) {
            HStack(spacing: 0) {
                stat("FPS", scanner.fps)
                stat("ЯКОРЯ", "\(scanner.anchorCount)")
                stat("ПОЛИГОНЫ", scanner.faceCount.formatted())
                stat("ВРЕМЯ", scanner.elapsedText)
            }
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            HStack(spacing: 0) {
                stat("ПАМЯТЬ", scanner.memoryUsage)
                stat("CPU", scanner.cpuUsage)
                stat("СКАН", scanner.scanRate)
            }
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
            HStack(spacing: 0) {
                stat("DEPTH POINTS", scanner.depthPointCount.formatted())
                stat("КОМПАС", scanner.compassHeading.replacingOccurrences(of: "КОМПАС: ", with: ""))
                stat("ТЕКСТУРА", scanner.isPhotoTextureEnabled ? "ВКЛ" : "ВЫКЛ")
            }
        }
        .padding(.vertical, 8)
        .background(Color.white.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.system(size: 7, weight: .bold))
                .tracking(1)
                .foregroundStyle(.gray)
        }
        .frame(maxWidth: .infinity)
    }

    private var controls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                Button {
                    scanner.toggleScanning()
                } label: {
                    Label(scanner.isScanning ? "Пауза" : "Сканировать",
                          systemImage: scanner.isScanning ? "pause.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())

                Button {
                    scanner.saveOBJ()
                } label: {
                    Label("Сохранить OBJ", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(scanner.anchorCount == 0)
            }

            HStack(spacing: 9) {
                Button {
                    scanner.cycleViewMode()
                } label: {
                    Label(scanner.viewMode.title, systemImage: scanner.viewMode.symbol)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())

                Button {
                    scanner.toggleColorMode()
                } label: {
                    Label(scanner.isColorModeEnabled ? "Цвет" : "Монохром",
                          systemImage: scanner.isColorModeEnabled ? "paintpalette.fill" : "circle.lefthalf.filled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
            }

            HStack(spacing: 9) {
                Button {
                    scanner.toggleDarknessMode()
                } label: {
                    Label(scanner.isDarknessMode ? "Тьма ВКЛ" : "Кромешная тьма",
                          systemImage: "moon.stars.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())

                Button {
                    scanner.toggleTorch()
                } label: {
                    Label(scanner.isTorchOn ? "Фонарик выкл." : "Фонарик",
                          systemImage: scanner.isTorchOn ? "flashlight.off.fill" : "flashlight.on.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
            }

            HStack(spacing: 7) {
                Button {
                    scanner.togglePhotoTexture()
                } label: {
                    Label(scanner.isPhotoTextureEnabled ? "Текстура ВКЛ" : "Текстура ВЫКЛ",
                          systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())

                Button {
                    scanner.toggleCompass()
                } label: {
                    Label(scanner.isCompassEnabled ? "Компас ВКЛ" : "Компас",
                          systemImage: "location.north.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())

                Button(role: .destructive) {
                    scanner.clearScan()
                } label: {
                    Label("Очистить", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(12)
        .padding(.bottom, 4)
    }
}

private struct StartupDiagnosticsOverlay: View {
    @ObservedObject var diagnostics: StartupDiagnostics

    private var allClear: Bool {
        diagnostics.failureCount == 0
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.94).ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 15)
                            .fill(Color.cyan.opacity(0.13))
                            .frame(width: 48, height: 48)
                        Image(systemName: "viewfinder")
                            .font(.system(size: 23, weight: .medium))
                            .foregroundStyle(.cyan)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("LiDARForge")
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("ПОСТРОЧНАЯ ДИАГНОСТИКА СИСТЕМЫ")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .tracking(1.2)
                            .foregroundStyle(.gray)
                    }
                    Spacer()
                    if !diagnostics.isFinished {
                        ProgressView()
                            .tint(.cyan)
                    }
                }
                .padding(.bottom, 22)

                HStack {
                    Text("ПРОВЕРКА КОМПОНЕНТОВ")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .tracking(1)
                        .foregroundStyle(.gray)
                    Spacer()
                    Text("\(diagnostics.completedCount)/\(diagnostics.checks.count)")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.cyan)
                }
                .padding(.bottom, 8)

                ProgressView(value: Double(diagnostics.completedCount), total: Double(diagnostics.checks.count))
                    .tint(.cyan)
                    .scaleEffect(x: 1, y: 1.5, anchor: .center)
                    .padding(.bottom, 17)

                VStack(spacing: 9) {
                    ForEach(diagnostics.checks) { check in
                        DiagnosticCheckRow(check: check)
                    }
                }

                Spacer(minLength: 18)

                if diagnostics.isFinished {
                    HStack(spacing: 8) {
                        Image(systemName: allClear ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        Text(allClear ? "ПРОВЕРКА ЗАВЕРШЕНА · ГОТОВО К РАБОТЕ" : "ПРОВЕРКА ЗАВЕРШЕНА · ЕСТЬ ПРОБЛЕМЫ")
                    }
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(allClear ? Color.green : Color.red)
                    .padding(.bottom, 13)

                    Button {
                        diagnostics.dismiss()
                    } label: {
                        HStack {
                            Text("ОТКРЫТЬ ПРИЛОЖЕНИЕ")
                            Spacer()
                            Image(systemName: "arrow.right")
                        }
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 16)
                        .background(Color.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                    }
                } else {
                    Text("ИНИЦИАЛИЗАЦИЯ · НЕ ЗАКРЫВАЙТЕ ПРИЛОЖЕНИЕ")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.gray)
                }
            }
            .padding(22)
            .frame(maxWidth: 520)
            .background(
                RoundedRectangle(cornerRadius: 24)
                    .fill(Color(red: 0.055, green: 0.075, blue: 0.095))
                    .overlay(
                        RoundedRectangle(cornerRadius: 24)
                            .stroke(Color.cyan.opacity(0.2), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 18)
        }
    }
}

private struct DiagnosticCheckRow: View {
    let check: DiagnosticCheck

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: check.state.symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(check.state.color)
                .frame(width: 22)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(check.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                    Spacer(minLength: 4)
                    Text(check.state.label)
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundStyle(check.state.color)
                }
                Text(check.detail)
                    .font(.system(size: 9))
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(check.state == .pending ? 0.025 : 0.055))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(check.state.color.opacity(check.state == .pending ? 0.08 : 0.22), lineWidth: 1)
        )
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: check.state)
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.vertical, 14)
            .background(Color.white.opacity(configuration.isPressed ? 0.72 : 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.white)
            .padding(.vertical, 13)
            .background(Color.white.opacity(configuration.isPressed ? 0.15 : 0.08))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.12)))
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct MeshSceneView: UIViewRepresentable {
    @ObservedObject var scanner: ScannerController

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.scene = scanner.scene
        view.backgroundColor = .black
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .none
        view.isPlaying = true
        view.preferredFramesPerSecond = 60
        scanner.attach(sceneView: view)
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        if uiView.scene !== scanner.scene {
            uiView.scene = scanner.scene
        }
    }
}
