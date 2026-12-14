import Foundation
import ARKit
import simd

enum OBJExportError: Error {
    case noGeometry
    case unsupportedIndexSize(Int)
}

enum OBJExporter {
    static func export(anchors: [ARMeshAnchor]) throws -> URL {
        var output = "# LiDARForge OBJ export\n# Geometry reconstructed by Apple ARKit\n"
        var vertexOffset = 1
        var exportedVertexCount = 0

        // Reserve a useful starting capacity and append to one buffer instead
        // of repeatedly reallocating the complete OBJ string.
        let totalVertices = anchors.reduce(0) { $0 + $1.geometry.vertices.count }
        let totalFaces = anchors.reduce(0) { $0 + $1.geometry.faces.count }
        output.reserveCapacity(totalVertices * 48 + totalFaces * 36 + 256)

        for (anchorIndex, anchor) in anchors.enumerated() {
            let geometry = anchor.geometry
            let vertices = geometry.vertices
            let faces = geometry.faces

            guard faces.bytesPerIndex == 2 || faces.bytesPerIndex == 4 else {
                throw OBJExportError.unsupportedIndexSize(faces.bytesPerIndex)
            }

            output += "\no mesh_\(anchorIndex)\n"
            let vertexBase = vertices.buffer.contents()

            for index in 0..<vertices.count {
                let address = vertexBase.advanced(by: vertices.offset + index * vertices.stride)
                let x = address.loadUnaligned(as: Float.self)
                let y = address.advanced(by: MemoryLayout<Float>.size).loadUnaligned(as: Float.self)
                let z = address.advanced(by: MemoryLayout<Float>.size * 2).loadUnaligned(as: Float.self)
                let world = anchor.transform * SIMD4<Float>(x, y, z, 1)
                output += String(
                    format: "v %.6f %.6f %.6f\n",
                    locale: Locale(identifier: "en_US_POSIX"),
                    world.x, world.y, world.z
                )
            }

            let faceBase = faces.buffer.contents()
            for faceIndex in 0..<faces.count {
                let first = faceIndex * faces.indexCountPerPrimitive
                guard faces.indexCountPerPrimitive == 3 else { continue }

                var a = 0
                var b = 0
                var c = 0
                for corner in 0..<3 {
                    let byteOffset = (first + corner) * faces.bytesPerIndex
                    let pointer = faceBase.advanced(by: byteOffset)
                    let localIndex: Int
                    if faces.bytesPerIndex == 2 {
                        localIndex = Int(pointer.assumingMemoryBound(to: UInt16.self).pointee)
                    } else {
                        localIndex = Int(pointer.assumingMemoryBound(to: UInt32.self).pointee)
                    }

                    switch corner {
                    case 0: a = localIndex + vertexOffset
                    case 1: b = localIndex + vertexOffset
                    default: c = localIndex + vertexOffset
                    }
                }
                output += "f \(a) \(b) \(c)\n"
            }

            vertexOffset += vertices.count
            exportedVertexCount += vertices.count
        }

        guard exportedVertexCount > 0 else { throw OBJExportError.noGeometry }

        let filename = "LiDARForge_\(Int(Date().timeIntervalSince1970)).obj"
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = documents.appendingPathComponent(filename)
        try output.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
