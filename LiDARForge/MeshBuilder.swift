import Foundation
import ARKit
import SceneKit
import UIKit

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
        uniqueEdges.reserveCapacity(faces.count * 2)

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

        var lineIndices: [UInt32] = []
        lineIndices.reserveCapacity(uniqueEdges.count * 2)
        for edge in uniqueEdges {
            lineIndices.append(UInt32(edge >> 32))
            lineIndices.append(UInt32(edge & 0xFFFF_FFFF))
        }

        let lineElement = SCNGeometryElement(
            indices: lineIndices,
            primitiveType: .line
        )

        // Render every measured vertex as a small camera-facing point.
        let pointIndices = (0..<vertices.count).map { UInt32($0) }
        let pointElement = SCNGeometryElement(
            indices: pointIndices,
            primitiveType: .point
        )
        pointElement.pointSize = 0.008
        pointElement.minimumPointScreenSpaceRadius = 1.4
        pointElement.maximumPointScreenSpaceRadius = 3.2

        let geometry = SCNGeometry(
            sources: [vertexSource],
            elements: [lineElement, pointElement]
        )

        let lineMaterial = SCNMaterial()
        lineMaterial.diffuse.contents = UIColor.white.withAlphaComponent(0.72)
        lineMaterial.emission.contents = UIColor.white.withAlphaComponent(0.72)
        lineMaterial.lightingModel = .constant
        lineMaterial.isDoubleSided = true

        let pointMaterial = SCNMaterial()
        pointMaterial.diffuse.contents = UIColor.white
        pointMaterial.emission.contents = UIColor.white
        pointMaterial.lightingModel = .constant
        pointMaterial.isDoubleSided = true

        geometry.materials = [lineMaterial, pointMaterial]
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
