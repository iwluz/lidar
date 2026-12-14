import Foundation
import ARKit
import simd

enum OBJExportError: Error {
    case noGeometry
}

enum OBJExporter {
    static func export(anchors: [ARMeshAnchor]) throws -> URL {
        var output = "# LiDARForge OBJ export\n"
        output += "# Geometry reconstructed by Apple ARKit\n"
        var vertexOffset = 1

        for (anchorIndex, anchor) in anchors.enumerated() {
            let geometry = anchor.geometry
            let vertices = geometry.vertices
            let faces = geometry.faces
            output += "\no mesh_\(anchorIndex)\n"

            let base = vertices.buffer.contents()
            for index in 0..<vertices.count {
                let address = base.advanced(by: vertices.offset + index * vertices.stride)
                let vertex = address.assumingMemoryBound(to: SIMD3<Float>.self).pointee
                let world = anchor.transform * SIMD4<Float>(vertex.x, vertex.y, vertex.z, 1)
                output += String(format: "v %.6f %.6f %.6f\n", world.x, world.y, world.z)
            }

            let faceBase = faces.buffer.contents()
            for faceIndex in 0..<faces.count {
                var indices: [Int] = []
                for corner in 0..<faces.indexCountPerPrimitive {
                    let indexPosition = (faceIndex * faces.indexCountPerPrimitive + corner) * faces.bytesPerIndex
                    let pointer = faceBase.advanced(by: indexPosition)
                    let value: UInt32
                    if faces.bytesPerIndex == 2 {
                        value = UInt32(pointer.assumingMemoryBound(to: UInt16.self).pointee)
                    } else {
                        value = pointer.assumingMemoryBound(to: UInt32.self).pointee
                    }
                    indices.append(Int(value) + vertexOffset)
                }
                if indices.count == 3 {
                    output += "f \(indices[0]) \(indices[1]) \(indices[2])\n"
                }
            }
            vertexOffset += vertices.count
        }

        guard vertexOffset > 1 else { throw OBJExportError.noGeometry }
        let filename = "LiDARForge_\(Int(Date().timeIntervalSince1970)).obj"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(filename)
        try output.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
