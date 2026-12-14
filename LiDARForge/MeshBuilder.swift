import Foundation
import ARKit
import SceneKit
import UIKit

enum MeshBuilder {
    static func makeGeometry(from anchor: ARMeshAnchor) -> SCNGeometry? {
        let mesh = anchor.geometry
        let vertices = mesh.vertices
        let faces = mesh.faces

        guard vertices.count > 0, faces.count > 0 else { return nil }

        // Copy only the buffers needed by SceneKit. ARKit may reuse its source
        // buffers after the delegate callback returns.
        let vertexLength = vertices.count * vertices.stride
        let faceLength = faces.count * faces.bytesPerIndex * faces.indexCountPerPrimitive
        let vertexData = Data(
            bytes: vertices.buffer.contents(),
            count: vertexLength
        )
        let indexData = Data(
            bytes: faces.buffer.contents(),
            count: faceLength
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

        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: faces.count,
            bytesPerIndex: faces.bytesPerIndex
        )

        let geometry = SCNGeometry(sources: [vertexSource], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor.white.withAlphaComponent(0.18)
        material.lightingModel = .constant
        material.isDoubleSided = true
        material.fillMode = .fill
        geometry.firstMaterial = material
        return geometry
    }

    static func makeNode(geometry: SCNGeometry, transform: simd_float4x4) -> SCNNode {
        let node = SCNNode(geometry: geometry)
        node.simdTransform = transform
        return node
    }
}
