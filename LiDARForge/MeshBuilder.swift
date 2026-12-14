import Foundation
import ARKit
import SceneKit
import UIKit
import simd

enum MeshBuilder {
    static func makeGeometry(from anchor: ARMeshAnchor) -> SCNGeometry? {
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

            insertEdge(a, b, into: &uniqueEdges)
            insertEdge(b, c, into: &uniqueEdges)
            insertEdge(c, a, into: &uniqueEdges)
        }

        guard !uniqueEdges.isEmpty else { return nil }

        // Suppress very short triangle edges: they create a dense, noisy
        // appearance. Keep a bounded, deterministic subset for large anchors.
        let minimumEdgeLengthSquared: Float = 0.0004 // 2 cm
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

        let sortedEdges = uniqueEdges.sorted()
        var visibleEdges: [UInt64] = []
        visibleEdges.reserveCapacity(min(sortedEdges.count, 9_000))
        for edge in sortedEdges {
            let a = UInt32(edge >> 32)
            let b = UInt32(edge & 0xFFFF_FFFF)
            let delta = vertexPosition(a) - vertexPosition(b)
            if simd_length_squared(delta) >= minimumEdgeLengthSquared {
                visibleEdges.append(edge)
            }
        }

        // If a very dense scan has too many edges, thin them evenly rather
        // than letting one anchor dominate the viewport.
        let maximumEdges = 9_000
        let edgeStep = max(1, Int(ceil(Double(visibleEdges.count) / Double(maximumEdges))))
        var lineIndices: [UInt32] = []
        lineIndices.reserveCapacity(min(visibleEdges.count, maximumEdges) * 2)
        for edge in visibleEdges.enumerated() where edge.offset % edgeStep == 0 {
            lineIndices.append(UInt32(edge.element >> 32))
            lineIndices.append(UInt32(edge.element & 0xFFFF_FFFF))
        }

        let lineElement = SCNGeometryElement(
            indices: lineIndices,
            primitiveType: .line
        )

        // Two point layers create a restrained neon-like halo without
        // allocating a separate SceneKit node for every vertex.
        let pointStep = max(1, Int(ceil(Double(vertices.count) / 2_500.0)))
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

        let geometry = SCNGeometry(
            sources: [vertexSource],
            elements: [lineElement, haloElement, coreElement]
        )

        let lineMaterial = SCNMaterial()
        lineMaterial.diffuse.contents = UIColor.white.withAlphaComponent(0.58)
        lineMaterial.emission.contents = UIColor.white.withAlphaComponent(0.72)
        lineMaterial.lightingModel = .constant
        lineMaterial.isDoubleSided = true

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

        geometry.materials = [lineMaterial, haloMaterial, coreMaterial]
        return geometry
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
