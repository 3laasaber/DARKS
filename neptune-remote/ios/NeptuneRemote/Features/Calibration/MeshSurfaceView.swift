import SceneKit
import SwiftUI
import UIKit

/// Colours for "above" and "below" the bed's average height.
///
/// Two hues around a neutral grey, because a mesh is about direction as much
/// as size. The scale never goes finer than a tenth of a millimetre: on a good
/// bed that keeps noise pale instead of painting it as a mountain range.
enum MeshPalette {
    static let low = SIMD3<Double>(0x25, 0x7D, 0xE0) / 255
    static let high = SIMD3<Double>(0xDC, 0x3C, 0x3D) / 255
    static let middle = SIMD3<Double>(0xC9, 0xCC, 0xD1) / 255

    /// Millimetres from the average that earn the full colour.
    static func scale(_ meshes: [MeshReading]) -> Double {
        meshes.map { max(abs($0.highest.value - $0.meanMM), abs($0.lowest.value - $0.meanMM)) }
            .reduce(0.1, max)
    }

    /// -1 (lowest) ... 1 (highest).
    static func tone(_ value: Double, mean: Double, scale: Double) -> Double {
        min(max((value - mean) / max(scale, 0.0001), -1), 1)
    }

    static func rgb(_ tone: Double) -> SIMD3<Double> {
        let pole = tone < 0 ? low : high
        return middle + (pole - middle) * abs(tone)
    }

    static func color(_ tone: Double) -> Color {
        let value = rgb(tone)
        return Color(.sRGB, red: value.x, green: value.y, blue: value.z)
    }

    /// SceneKit blends vertex colours in linear light.
    static func linear(_ tone: Double) -> SIMD3<Float> {
        let value = rgb(tone)
        func convert(_ channel: Double) -> Float {
            Float(channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4))
        }
        return SIMD3(convert(value.x), convert(value.y), convert(value.z))
    }
}

struct MeshPoint: Equatable {
    let row: Int
    let column: Int
}

/// The probed heights as a surface you can turn over in your hand.
///
/// Only probed points are drawn, joined by straight lines. Heights are
/// exaggerated so a tenth of a millimetre is visible across a 33 cm bed, and
/// the screen says so.
struct MeshSurfaceView: UIViewRepresentable {
    let mesh: MeshReading
    let scale: Double
    @Binding var selection: MeshPoint?

    static let height: Float = 0.42

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .clear
        view.antialiasingMode = .multisampling4X
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.maximumVerticalAngle = 88
        view.defaultCameraController.minimumVerticalAngle = 4
        // Nothing here moves by itself, so nothing needs redrawing.
        view.rendersContinuously = false
        view.scene = context.coordinator.scene
        view.pointOfView = context.coordinator.camera
        view.addGestureRecognizer(
            UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        )
        view.isAccessibilityElement = true
        view.accessibilityLabel = L.t("mesh.surface")
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.update(self)
    }

    @MainActor
    final class Coordinator: NSObject {
        let scene = SCNScene()
        let camera = SCNNode()
        private var parent: MeshSurfaceView
        private let surface = SCNNode()
        private let points = SCNNode()
        private let marker = SCNNode()
        private var drawn: (mesh: MeshReading, scale: Double)?

        init(_ parent: MeshSurfaceView) {
            self.parent = parent
            super.init()
            camera.camera = SCNCamera()
            camera.camera?.fieldOfView = 38
            camera.camera?.zNear = 0.01
            // Far enough that no corner leaves the card, however it is turned.
            camera.position = SCNVector3(1.22, 1.82, 2.84)
            camera.look(at: SCNVector3(0, 0, 0))
            let ambient = SCNNode()
            ambient.light = SCNLight()
            ambient.light?.type = .ambient
            ambient.light?.intensity = 620
            let sun = SCNNode()
            sun.light = SCNLight()
            sun.light?.type = .directional
            sun.light?.intensity = 620
            sun.eulerAngles = SCNVector3(-1.0, 0.6, 0)
            [camera, ambient, sun, surface, points, marker].forEach(scene.rootNode.addChildNode)
            scene.rootNode.addChildNode(Self.plate())
        }

        func update(_ parent: MeshSurfaceView) {
            self.parent = parent
            if drawn.map({ $0.mesh != parent.mesh || $0.scale != parent.scale }) ?? true {
                drawn = (parent.mesh, parent.scale)
                draw()
            }
            mark()
        }

        /// x is left to right, y is up, and the rear of the bed is far away.
        private func position(row: Int, column: Int) -> SCNVector3 {
            let mesh = parent.mesh
            let spanX = max(mesh.maxX - mesh.minX, 1), spanY = max(mesh.maxY - mesh.minY, 1)
            let longest = max(spanX, spanY)
            let place = mesh.position(row: row, column: column)
            let tone = (mesh.points[row][column] - mesh.meanMM) / max(parent.scale, 0.0001)
            return SCNVector3(
                Float((place.x - (mesh.minX + mesh.maxX) / 2) / longest * 1.7),
                Float(tone) * MeshSurfaceView.height,
                -Float((place.y - (mesh.minY + mesh.maxY) / 2) / longest * 1.7)
            )
        }

        private func draw() {
            let mesh = parent.mesh
            guard mesh.rows > 1, mesh.columns > 1 else {
                surface.geometry = nil
                return
            }
            var vertices: [SCNVector3] = []
            var colors: [SIMD3<Float>] = []
            var lines: [Int32] = []
            points.childNodes.forEach { $0.removeFromParentNode() }

            for row in 0..<mesh.rows {
                for column in 0..<mesh.columns {
                    let place = position(row: row, column: column)
                    vertices.append(place)
                    colors.append(MeshPalette.linear(MeshPalette.tone(
                        mesh.points[row][column], mean: mesh.meanMM, scale: parent.scale
                    )))
                    let index = Int32(row * mesh.columns + column)
                    if column + 1 < mesh.columns { lines += [index, index + 1] }
                    if row + 1 < mesh.rows { lines += [index, index + Int32(mesh.columns)] }

                    let dot = SCNNode(geometry: SCNSphere(radius: 0.012))
                    dot.geometry?.firstMaterial = Self.flat(UIColor.label.withAlphaComponent(0.55))
                    dot.position = place
                    points.addChildNode(dot)
                }
            }

            var triangles: [Int32] = []
            for row in 0..<(mesh.rows - 1) {
                for column in 0..<(mesh.columns - 1) {
                    let a = Int32(row * mesh.columns + column), b = a + 1
                    let c = a + Int32(mesh.columns), d = c + 1
                    triangles += [a, b, d, a, d, c]
                }
            }

            let source = SCNGeometrySource(vertices: vertices)
            let normals = SCNGeometrySource(normals: normals(vertices, triangles))
            let color = SCNGeometrySource(
                data: colors.withUnsafeBufferPointer { Data(buffer: $0) },
                semantic: .color, vectorCount: colors.count, usesFloatComponents: true,
                componentsPerVector: 3, bytesPerComponent: MemoryLayout<Float>.size,
                dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride
            )
            let geometry = SCNGeometry(
                sources: [source, normals, color],
                elements: [SCNGeometryElement(indices: triangles, primitiveType: .triangles)]
            )
            let material = SCNMaterial()
            material.lightingModel = .lambert
            material.diffuse.contents = UIColor.white
            material.isDoubleSided = true
            geometry.materials = [material]
            surface.geometry = geometry

            surface.childNodes.forEach { $0.removeFromParentNode() }
            let wire = SCNGeometry(
                sources: [source], elements: [SCNGeometryElement(indices: lines, primitiveType: .line)]
            )
            wire.materials = [Self.flat(UIColor.label.withAlphaComponent(0.35))]
            surface.addChildNode(SCNNode(geometry: wire))
        }

        private func normals(_ vertices: [SCNVector3], _ triangles: [Int32]) -> [SCNVector3] {
            var sums = [SIMD3<Float>](repeating: .zero, count: vertices.count)
            func vector(_ index: Int32) -> SIMD3<Float> {
                let point = vertices[Int(index)]
                return SIMD3(point.x, point.y, point.z)
            }
            for start in stride(from: 0, to: triangles.count, by: 3) {
                let (a, b, c) = (triangles[start], triangles[start + 1], triangles[start + 2])
                let u = vector(b) - vector(a), v = vector(c) - vector(a)
                let normal = SIMD3(
                    u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x
                )
                for index in [a, b, c] { sums[Int(index)] += normal }
            }
            return sums.map { sum in
                let length = (sum.x * sum.x + sum.y * sum.y + sum.z * sum.z).squareRoot()
                guard length > 0 else { return SCNVector3(0, 1, 0) }
                return SCNVector3(sum.x / length, sum.y / length, sum.z / length)
            }
        }

        private func mark() {
            guard let point = parent.selection, point.row < parent.mesh.rows,
                  point.column < parent.mesh.columns else {
                marker.isHidden = true
                return
            }
            if marker.geometry == nil {
                marker.geometry = SCNSphere(radius: 0.035)
                marker.geometry?.firstMaterial = Self.flat(UIColor.systemOrange)
            }
            marker.isHidden = false
            marker.position = position(row: point.row, column: point.column)
        }

        /// The probed point nearest the finger. Aiming at a dot a few pixels
        /// wide is not something a thumb should be asked to do.
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? SCNView else { return }
            let touch = gesture.location(in: view)
            var best: (point: MeshPoint, distance: CGFloat)?
            for row in 0..<parent.mesh.rows {
                for column in 0..<parent.mesh.columns {
                    let projected = view.projectPoint(position(row: row, column: column))
                    let distance = hypot(CGFloat(projected.x) - touch.x, CGFloat(projected.y) - touch.y)
                    if distance < (best?.distance ?? 60) {
                        best = (MeshPoint(row: row, column: column), distance)
                    }
                }
            }
            if best != nil { Haptics.selection() }
            parent.selection = best?.point
        }

        private static func flat(_ color: UIColor) -> SCNMaterial {
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = color
            return material
        }

        /// The average height, as a sheet of glass.
        private static func plate() -> SCNNode {
            let plane = SCNPlane(width: 1.8, height: 1.8)
            let material = flat(UIColor.systemGray.withAlphaComponent(0.14))
            material.isDoubleSided = true
            material.writesToDepthBuffer = false
            plane.materials = [material]
            let node = SCNNode(geometry: plane)
            node.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0)
            return node
        }
    }
}
