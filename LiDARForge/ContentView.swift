import SwiftUI
import SceneKit
import UIKit

struct ContentView: View {
    @StateObject private var scanner = ScannerController()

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
        .onAppear { scanner.checkSupport() }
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
        HStack(spacing: 0) {
            stat("FPS", scanner.fps)
            stat("ЯКОРЯ", "\(scanner.anchorCount)")
            stat("ПОЛИГОНЫ", scanner.faceCount.formatted())
            stat("ВРЕМЯ", scanner.elapsedText)
        }
        .padding(.vertical, 12)
        .background(Color.white.opacity(0.055))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .padding(.top, 10)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(title)
                .font(.system(size: 8, weight: .bold))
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
        view.isPlaying = false
        scanner.attach(sceneView: view)
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        if uiView.scene !== scanner.scene {
            uiView.scene = scanner.scene
        }
    }
}
