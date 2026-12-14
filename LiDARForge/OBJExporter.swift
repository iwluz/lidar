import Foundation
import ARKit
import simd

enum OBJExportError: LocalizedError {
    case noGeometry
    case unsupportedIndexSize(Int)
    case unsupportedPrimitiveSize(Int)
    case invalidVertexIndex(face: Int, index: Int, vertexCount: Int)

    var errorDescription: String? {
        switch self {
        case .noGeometry:
            return "В скане нет экспортируемых полигонов."
        case .unsupportedIndexSize(let size):
            return "Неподдерживаемый размер индекса: \(size) байт."
        case .unsupportedPrimitiveSize(let size):
            return "Ожидались треугольники, но размер полигона равен \(size)."
        case .invalidVertexIndex(let face, let index, let count):
            return "Полигон \(face) ссылается на вершину \(index), хотя вершин всего \(count)."
        }
    }
}

enum OBJExporter {
    static func export(anchors: [ARMeshAnchor]) throws -> URL {
        let totalVertices = anchors.reduce(0) { $0 + $1.geometry.vertices.count }
        let totalFaces = anchors.reduce(0) { $0 + $1.geometry.faces.count }

        var output = "# LiDARForge OBJ export\n# Geometry reconstructed by Apple ARKit\n"
        output.reserveCapacity(totalVertices * 64 + totalFaces * 32 + 256)

        var vertexOffset = 1
        var exportedVertexCount = 0
        var exportedFaceCount = 0

        for (anchorIndex, anchor) in anchors.enumerated() {
            let geometry = anchor.geometry
            let vertices = geometry.vertices
            let faces = geometry.faces

            guard vertices.count > 0, faces.count > 0 else { continue }
            guard faces.bytesPerIndex == 2 || faces.bytesPerIndex == 4 else {
                throw OBJExportError.unsupportedIndexSize(faces.bytesPerIndex)
            }
            guard faces.indexCountPerPrimitive == 3 else {
                throw OBJExportError.unsupportedPrimitiveSize(faces.indexCountPerPrimitive)
            }

            output += "\no mesh_\(anchorIndex)\n"
            let vertexBase = vertices.buffer.contents()

            for index in 0..<vertices.count {
                let address = vertexBase.advanced(by: vertices.offset + index * vertices.stride)
                let x = address.loadUnaligned(as: Float.self)
                let y = address.advanced(by: MemoryLayout<Float>.size).loadUnaligned(as: Float.self)
                let z = address.advanced(by: MemoryLayout<Float>.size * 2).loadUnaligned(as: Float.self)
                let world = anchor.transform * SIMD4<Float>(x, y, z, 1)

                // Float's textual representation is locale-independent and round-trippable.
                output += "v \(world.x) \(world.y) \(world.z)\n"
            }

            let faceBase = faces.buffer.contents()
            for faceIndex in 0..<faces.count {
                let firstIndex = faceIndex * 3
                var indices: [Int] = []
                indices.reserveCapacity(3)

                for corner in 0..<3 {
                    let byteOffset = (firstIndex + corner) * faces.bytesPerIndex
                    let pointer = faceBase.advanced(by: byteOffset)
                    let localIndex: Int
                    if faces.bytesPerIndex == 2 {
                        localIndex = Int(pointer.loadUnaligned(as: UInt16.self))
                    } else {
                        localIndex = Int(pointer.loadUnaligned(as: UInt32.self))
                    }

                    guard localIndex >= 0, localIndex < vertices.count else {
                        throw OBJExportError.invalidVertexIndex(
                            face: faceIndex,
                            index: localIndex,
                            vertexCount: vertices.count
                        )
                    }
                    indices.append(localIndex + vertexOffset)
                }

                output += "f \(indices[0]) \(indices[1]) \(indices[2])\n"
                exportedFaceCount += 1
            }

            vertexOffset += vertices.count
            exportedVertexCount += vertices.count
        }

        guard exportedVertexCount > 0, exportedFaceCount > 0 else {
            throw OBJExportError.noGeometry
        }

        let suffix = UUID().uuidString.prefix(8)
        let filename = "LiDARForge_\(Int(Date().timeIntervalSince1970))_\(suffix).obj"
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = documents.appendingPathComponent(filename)
        try output.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
