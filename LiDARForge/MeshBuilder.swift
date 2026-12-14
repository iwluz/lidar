import Foundation
import ARKit
import SceneKit
import UIKit

enum MeshBuilder {
    static func makeGeometry(from anchor: ARMeshAnchor) -> SCNGeometry? {
        let mesh = anchor.geometry
        let vertices = mesh.vertices
        let vertexData = Data(bytes: vertices.buffer.contents(), count: vertices.count * vertices.stride)
        let source = SCNGeometrySource(
            data: vertexData,
            semantic: .vertex,
            vectorCount: vertices.count,
            usesFloatComponents: true,
            componentsPerVector: 3,
            bytesPerComponent: MemoryLayout<Float>.size,
            dataOffset: vertices.offset,
            dataStride: vertices.stride
        )

        let faces = mesh.faces
        let indexCount = faces.count * faces.indexCountPerPrimitive
        let indexData = Data(bytes: faces.buffer.contents(), count: indexCount * faces.bytesPerIndex)
        let element = SCNGeometryElement(
            data: indexData,
            primitiveType: .triangles,
            primitiveCount: faces.count,
            bytesPerIndex: faces.bytesPerIndex
        )

        let geometry = SCNGeometry(sources: [source], elements: [element])

        let fill = SCNMaterial()
        fill.diffuse.contents = UIColor.white.withAlphaComponent(0.13)
        fill.lightingModel = .constant
        fill.isDoubleSided = true
        fill.fillMode = .fill
        geometry.firstMaterial = fill
        return geometry
    }

    static func makeNode(geometry: SCNGeometry, transform: simd_float4x4) -> SCNNode {
        let root = SCNNode()
        root.simdTransform = transform

        let fillNode = SCNNode(geometry: geometry)
        root.addChildNode(fillNode)

        // A second copy renders only triangle edges over the translucent surface.
        if let wireGeometry = geometry.copy() as? SCNGeometry {
            let wire = SCNMaterial()
            wire.diffuse.contents = UIColor.white
            wire.emission.contents = UIColor.white
            wire.lightingModel = .constant
            wire.isDoubleSided = true
            wire.fillMode = .lines
            wireGeometry.firstMaterial = wire
            let wireNode = SCNNode(geometry: wireGeometry)
            root.addChildNode(wireNode)
        }
        return root
    }
}
