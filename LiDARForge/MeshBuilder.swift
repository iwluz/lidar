import Foundation
import ARKit
import SceneKit
import UIKit
import simd

enum MeshBuilder {
    static func makeGeometry(from anchor: ARMeshAnchor, colored: Bool = false, cameraImage: CGImage? = nil, cameraTransform: simd_float4x4 = matrix_identity_float4x4, cameraIntrinsics: simd_float3x3 = matrix_identity_float3x3) -> SCNGeometry? {
        let mesh = anchor.geometry
        let vertices = mesh.vertices
        let faces = mesh.faces

        guard vertices.count > 0,
              faces.count > 0,
              faces.indexCountPerPrimitive == 3,
              faces.bytesPerIndex == 2 || faces.bytesPerIndex == 4,
              vertices.count <= Int(UInt32.max) else {
            return nil
        }

        // ARKit owns these buffers. Copy the full buffers so their original
        // offsets and strides remain valid after the callback returns.
        let vertexData = Data(
            bytes: vertices.buffer.contents(),
            count: vertices.buffer.length
        )

        let vertexSource = SCNGeometrySource(
            data: vertexData,
            semantic: .vertex,
            vectorCount: vertices.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: vertices.offset,
            dataStride: vertices.stride
        )

        // Convert triangle faces into a deduplicated wireframe edge list.
        // Each undirected edge is emitted once per ARMeshAnchor.
        let faceBase = faces.buffer.contents()
        let vertexCount = UInt32(vertices.count)
        var uniqueEdges = Set<UInt64>()
        uniqueEdges.reserveCapacity(faces.count * 3)
        var triangleIndices: [UInt32] = []
        triangleIndices.reserveCapacity(faces.count * 3)
        var edgeClassifications: [UInt64: ARMeshClassification] = [:]
        if colored { edgeClassifications.reserveCapacity(faces.count * 3) }

        func readIndex(_ offset: Int) -> UInt32 {
            let pointer = faceBase.advanced(by: offset * faces.bytesPerIndex)
            if faces.bytesPerIndex == 2 {
                return UInt32(pointer.loadUnaligned(as: UInt16.self))
            }
            return pointer.loadUnaligned(as: UInt32.self)
        }

        for faceIndex in 0..<faces.count {
            let first = faceIndex * 3
            let a = readIndex(first)
            let b = readIndex(first + 1)
            let c = readIndex(first + 2)

            guard a < vertexCount, b < vertexCount, c < vertexCount else {
                continue
            }

            triangleIndices.append(contentsOf: [a, b, c])
            insertEdge(a, b, into: &uniqueEdges)
            insertEdge(b, c, into: &uniqueEdges)
            insertEdge(c, a, into: &uniqueEdges)

            if colored {
                let classification: ARMeshClassification
                if let source = mesh.classification {
                    let address = source.buffer.contents().advanced(by: faceIndex * source.stride)
                    let rawValue = Int(address.loadUnaligned(as: UInt8.self))
                    classification = ARMeshClassification(rawValue: rawValue) ?? .none
                } else {
                    classification = .none
                }
                edgeClassifications[edgeKey(a, b)] = classification
                edgeClassifications[edgeKey(b, c)] = classification
                edgeClassifications[edgeKey(c, a)] = classification
            }
        }

        guard !uniqueEdges.isEmpty else { return nil }

        // Preserve short edges: they carry small geometric details. The previous
        // 2 cm cutoff visibly erased fine features from the wireframe.
        let vertexBase = vertices.buffer.contents()
        func vertexPosition(_ index: UInt32) -> SIMD3<Float> {
            let address = vertexBase.advanced(
                by: vertices.offset + Int(index) * vertices.stride
            )
            // Read the three packed Float components individually. SIMD3<Float>
            // may occupy 16 bytes, while ARKit vertex strides can be 12 bytes.
            let x = address.loadUnaligned(as: Float.self)
            let y = address.advanced(by: MemoryLayout<Float>.size).loadUnaligned(as: Float.self)
            let z = address.advanced(by: MemoryLayout<Float>.size * 2).loadUnaligned(as: Float.self)
            return SIMD3<Float>(x, y, z)
        }

        // Render every reconstructed edge. Do not decimate the wireframe:
        // the user explicitly prefers detail over frame rate.
        let visibleEdges = uniqueEdges.sorted()
        let edgeStep = 1
        var lineIndices: [UInt32] = []
        lineIndices.reserveCapacity(visibleEdges.count * 2)
        for edge in visibleEdges {
            lineIndices.append(UInt32(edge >> 32))
            lineIndices.append(UInt32(edge & 0xFFFF_FFFF))
        }

        let lineElements: [SCNGeometryElement]
        let lineMaterials: [SCNMaterial]
        if colored {
            let classifications = Array(Set(visibleEdges.map { edgeClassifications[$0] ?? .none }))
                .sorted { $0.rawValue < $1.rawValue }
            var elements: [SCNGeometryElement] = []
            var materials: [SCNMaterial] = []
            for classification in classifications {
                let indices = visibleEdges.enumerated().compactMap { offset, edge -> [UInt32]? in
                    guard offset % edgeStep == 0,
                          (edgeClassifications[edge] ?? .none) == classification else { return nil }
                    return [UInt32(edge >> 32), UInt32(edge & 0xFFFF_FFFF)]
                }.flatMap { $0 }
                guard !indices.isEmpty else { continue }
                elements.append(SCNGeometryElement(indices: indices, primitiveType: .line))
                let material = SCNMaterial()
                let color = colorForClassification(classification)
                material.diffuse.contents = color.withAlphaComponent(0.82)
                material.emission.contents = color.withAlphaComponent(0.9)
                material.lightingModel = .constant
                material.isDoubleSided = true
                materials.append(material)
            }
            lineElements = elements
            lineMaterials = materials
        } else {
            lineElements = [SCNGeometryElement(indices: lineIndices, primitiveType: .line)]
            let material = SCNMaterial()
            material.diffuse.contents = UIColor.white.withAlphaComponent(0.58)
            material.emission.contents = UIColor.white.withAlphaComponent(0.72)
            material.lightingModel = .constant
            material.isDoubleSided = true
            lineMaterials = [material]
        }

        // Two point layers create a restrained neon-like halo without
        // allocating a separate SceneKit node for every vertex.
        let pointStep = max(1, Int(ceil(Double(vertices.count) / 20_000.0)))
        let pointIndices = stride(from: 0, to: vertices.count, by: pointStep).map { UInt32($0) }

        let haloElement = SCNGeometryElement(
            indices: pointIndices,
            primitiveType: .point
        )
        haloElement.pointSize = 0.006
        haloElement.minimumPointScreenSpaceRadius = 1.8
        haloElement.maximumPointScreenSpaceRadius = 3.8

        let coreElement = SCNGeometryElement(
            indices: pointIndices,
            primitiveType: .point
        )
        coreElement.pointSize = 0.003
        coreElement.minimumPointScreenSpaceRadius = 0.9
        coreElement.maximumPointScreenSpaceRadius = 1.8

        // Depth-only triangle prepass: write the nearest reconstructed
        // surface into the depth buffer without drawing filled polygons.
        // Subsequent wireframe edges and points behind that surface are hidden.
        let depthElement = SCNGeometryElement(
            indices: triangleIndices,
            primitiveType: .triangles
        )
        let depthMaterial = SCNMaterial()
        depthMaterial.lightingModel = .constant
        depthMaterial.colorBufferWriteMask = []
        depthMaterial.writesToDepthBuffer = true
        depthMaterial.readsFromDepthBuffer = true
        depthMaterial.isDoubleSided = true

        var sources = [vertexSource]
        if let cameraImage {
            let inverseCamera = simd_inverse(cameraTransform)
            let fx = cameraIntrinsics.columns.0.x
            let fy = cameraIntrinsics.columns.1.y
            let cx = cameraIntrinsics.columns.2.x
            let cy = cameraIntrinsics.columns.2.y
            var uv: [CGPoint] = []
            uv.reserveCapacity(vertices.count)
            for index in 0..<vertices.count {
                let local = vertexPosition(UInt32(index))
                let world = anchor.transform * SIMD4<Float>(local.x, local.y, local.z, 1)
                let point = inverseCamera * world
                let depth = -point.z
                if depth > 0.05 {
                    // Project camera-space vertices into the captured sensor image.
                    // U is mirrored for SceneKit's image convention; V must also
                    // be inverted because projected pixel Y starts at the top,
                    // while SceneKit texture V starts at the bottom.
                    let px = fx * point.x / depth + cx
                    let py = cy - fy * point.y / depth
                    let u = 1 - px / Float(cameraImage.width)
                    let v = 1 - py / Float(cameraImage.height)
                    uv.append(CGPoint(x: CGFloat(u), y: CGFloat(v)))
                } else {
                    uv.append(.zero)
                }
            }
            sources.append(SCNGeometrySource(textureCoordinates: uv))
            depthMaterial.colorBufferWriteMask = .all
            depthMaterial.diffuse.contents = cameraImage
            depthMaterial.lightingModel = .constant
            depthMaterial.isDoubleSided = true
            depthMaterial.diffuse.wrapS = .clamp
            depthMaterial.diffuse.wrapT = .clamp
        }
        let geometry = SCNGeometry(
            sources: sources,
            elements: [depthElement] + lineElements + [haloElement, coreElement]
        )

        let haloMaterial = SCNMaterial()
        haloMaterial.diffuse.contents = UIColor.white.withAlphaComponent(0.07)
        haloMaterial.emission.contents = UIColor.white.withAlphaComponent(0.12)
        haloMaterial.lightingModel = .constant
        haloMaterial.isDoubleSided = true
        haloMaterial.blendMode = .add

        let coreMaterial = SCNMaterial()
        coreMaterial.diffuse.contents = UIColor.white
        coreMaterial.emission.contents = UIColor.white
        coreMaterial.lightingModel = .constant
        coreMaterial.isDoubleSided = true

        geometry.materials = [depthMaterial] + lineMaterials + [haloMaterial, coreMaterial]
        return geometry
    }

    private static func edgeKey(_ first: UInt32, _ second: UInt32) -> UInt64 {
        let low = min(first, second)
        let high = max(first, second)
        return (UInt64(low) << 32) | UInt64(high)
    }

    private static func colorForClassification(_ classification: ARMeshClassification) -> UIColor {
        switch classification {
        case .wall: return UIColor(red: 0.20, green: 0.72, blue: 1.00, alpha: 1)
        case .floor: return UIColor(red: 0.25, green: 0.92, blue: 0.62, alpha: 1)
        case .ceiling: return UIColor(red: 0.72, green: 0.52, blue: 1.00, alpha: 1)
        case .table: return UIColor(red: 1.00, green: 0.66, blue: 0.25, alpha: 1)
        case .seat: return UIColor(red: 1.00, green: 0.42, blue: 0.56, alpha: 1)
        case .window: return UIColor(red: 0.35, green: 0.88, blue: 1.00, alpha: 1)
        case .door: return UIColor(red: 1.00, green: 0.84, blue: 0.30, alpha: 1)
        case .none: return UIColor(white: 0.78, alpha: 1)
        @unknown default: return UIColor(white: 0.78, alpha: 1)
        }
    }

    private static func insertEdge(
        _ first: UInt32,
        _ second: UInt32,
        into edges: inout Set<UInt64>
    ) {
        guard first != second else { return }
        let low = min(first, second)
        let high = max(first, second)
        let key = (UInt64(low) << 32) | UInt64(high)
        edges.insert(key)
    }

    static func makeNode(geometry: SCNGeometry, transform: simd_float4x4) -> SCNNode {
        let node = SCNNode(geometry: geometry)
        node.simdTransform = transform
        return node
    }
}
