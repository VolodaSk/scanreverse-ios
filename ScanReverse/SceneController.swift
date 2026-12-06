import SceneKit
import UIKit
import simd

/// 3D okno: prsty = otáčení / posun / zoom, Apple Pencil = výběr štětcem.
final class PencilSCNView: SCNView {
    var onPencil: ((CGPoint, UITouch.Phase) -> Void)?
    private var fingerDraw = false

    func restrictGestures() {
        // gesta kamery jen pro prsty – tužka kreslí (jako ve verzi pro PC levé tlačítko)
        let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        for g in gestureRecognizers ?? [] {
            g.allowedTouchTypes = fingerDraw ? [] : direct
        }
    }

    func setFingerDraw(_ on: Bool) {
        fingerDraw = on
        restrictGestures()
    }

    private func drawing(_ touches: Set<UITouch>) -> UITouch? {
        touches.first { $0.type == .pencil || (fingerDraw && $0.type == .direct) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let t = drawing(touches) { onPencil?(t.location(in: self), .began); return }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let t = drawing(touches) {
            for c in event?.coalescedTouches(for: t) ?? [t] { onPencil?(c.location(in: self), .moved) }
            return
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let t = drawing(touches) { onPencil?(t.location(in: self), .ended); return }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let t = drawing(touches) { onPencil?(t.location(in: self), .cancelled); return }
        super.touchesCancelled(touches, with: event)
    }
}

final class SceneController {
    let scene = SCNScene()
    let meshNode = SCNNode()
    let edgeNode = SCNNode()          // hrany sítě (drátový model) nad povrchem
    let featureRoot = SCNNode()
    let stdPlanes = SCNNode()        // Přední / Horní / Pravá rovina (jako v SolidWorks)
    let cameraNode = SCNNode()
    weak var view: PencilSCNView?

    private(set) var mesh = Mesh()
    var sel: [Bool] = []
    private var vSrc: SCNGeometrySource?
    private var nSrc: SCNGeometrySource?
    private var elem: SCNGeometryElement?
    private var grid: [SIMD3<Int32>: [Int32]] = [:]
    private var cell: Float = 1
    private var origin = SIMD3<Float>(0, 0, 0)
    private var lastColor: CFTimeInterval = 0

    static let base: (UInt8, UInt8, UInt8) = (200, 194, 180)
    private var shade: [Float] = []

    /// Stínování „zapečené“ do barev vrcholů: nezávisí na světlech ani shaderech, takže funguje na každém iPadu.
    /// Světla jsou pevně vůči modelu, abs() = obě strany plochy jsou vidět.
    private func computeShade() {
        let L1 = simd_normalize(SIMD3<Float>(0.35, 0.85, 0.45))
        let L2 = simd_normalize(SIMD3<Float>(-0.8, 0.1, 0.55))
        let L3 = simd_normalize(SIMD3<Float>(0.2, -0.5, -0.85))
        let hasN = mesh.n.count == mesh.v.count
        var out = [Float](repeating: 0.85, count: mesh.v.count)
        if hasN {
            for i in 0..<mesh.v.count {
                let n = mesh.n[i]
                if simd_length_squared(n) < 0.5 { out[i] = 0.6; continue }
                let a1: Float = abs(simd_dot(n, L1))
                let a2: Float = abs(simd_dot(n, L2))
                let a3: Float = abs(simd_dot(n, L3))
                var d: Float = 0.22 + 0.55 * a1
                d += 0.28 * a2
                d += 0.12 * a3
                out[i] = pow(min(d, 1), 1.6)   // víc kontrastu (barvy se na displeji ještě zesvětlí)
            }
        }
        shade = out
    }

    static let red: (UInt8, UInt8, UInt8) = (255, 45, 45)

    init() {
        scene.rootNode.addChildNode(meshNode)
        scene.rootNode.addChildNode(featureRoot)
        scene.rootNode.addChildNode(stdPlanes)
        let cam = SCNCamera()
        cam.automaticallyAdjustsZRange = true
        cam.fieldOfView = 40
        cameraNode.camera = cam
        // světla jdou s kamerou, ale svítí šikmo (shora zleva + slabší zprava zdola), aby byl vidět tvar
        let key = SCNNode()
        key.light = SCNLight()
        key.light!.type = .directional
        key.light!.intensity = 620
        key.simdEulerAngles = SIMD3<Float>(-0.6, -0.5, 0)
        cameraNode.addChildNode(key)
        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light!.type = .directional
        fill.light!.intensity = 220
        fill.simdEulerAngles = SIMD3<Float>(0.5, 0.7, 0)
        cameraNode.addChildNode(fill)
        scene.rootNode.addChildNode(cameraNode)
        let amb = SCNNode()
        amb.light = SCNLight()
        amb.light!.type = .ambient
        amb.light!.intensity = 110
        scene.rootNode.addChildNode(amb)
        edgeNode.isHidden = true
        meshNode.addChildNode(edgeNode)
    }

    func attach(_ v: PencilSCNView) {
        view = v
        v.scene = scene
        v.pointOfView = cameraNode
        v.backgroundColor = UIColor(red: 0.12, green: 0.13, blue: 0.17, alpha: 1)
        v.antialiasingMode = .multisampling2X
        v.allowsCameraControl = true
        v.defaultCameraController.interactionMode = .orbitTurntable
        v.defaultCameraController.inertiaEnabled = true
        v.isMultipleTouchEnabled = true
        v.restrictGestures()
    }

    // ---------- síť ----------
    func setMesh(_ m: Mesh, fit: Bool = true) {
        mesh = m
        sel = Array(repeating: false, count: m.v.count)
        let stride = MemoryLayout<SIMD3<Float>>.stride
        let vd = m.v.withUnsafeBytes { Data($0) }
        vSrc = SCNGeometrySource(data: vd, semantic: .vertex, vectorCount: m.v.count, usesFloatComponents: true,
                                 componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: stride)
        let nd = m.n.withUnsafeBytes { Data($0) }
        nSrc = m.n.count == m.v.count
            ? SCNGeometrySource(data: nd, semantic: .normal, vectorCount: m.n.count, usesFloatComponents: true,
                                componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: stride)
            : nil
        if m.isCloud {
            let idx = (0..<UInt32(m.v.count)).map { $0 }
            let e = SCNGeometryElement(data: idx.withUnsafeBytes { Data($0) }, primitiveType: .point,
                                       primitiveCount: idx.count, bytesPerIndex: 4)
            // velikost bodu podle hustoty mračna (aby nevznikaly velké čtverce ani díry)
            let (lo, hi) = m.bounds()
            let sp = m.spacing > 0 ? m.spacing : simd_length(hi - lo) / 400
            e.pointSize = CGFloat(sp * 1.8)
            e.minimumPointScreenSpaceRadius = 1
            e.maximumPointScreenSpaceRadius = 5
            elem = e
        } else {
            elem = SCNGeometryElement(data: m.f.withUnsafeBytes { Data($0) }, primitiveType: .triangles,
                                      primitiveCount: m.triCount, bytesPerIndex: 4)
        }
        buildGrid()
        computeShade()
        rebuildGeometry()
        buildEdges()
        if fit { fitView() }
    }

    func rebuildGeometry() {
        guard let vSrc, let elem else { meshNode.geometry = nil; return }
        var c = [UInt8](repeating: 255, count: mesh.v.count * 4)
        let hasShade = shade.count == mesh.v.count
        for i in 0..<mesh.v.count {
            let col = sel[i] ? Self.red : Self.base
            let k = hasShade ? shade[i] : 1
            c[4 * i] = UInt8(Float(col.0) * k); c[4 * i + 1] = UInt8(Float(col.1) * k); c[4 * i + 2] = UInt8(Float(col.2) * k)
        }
        let cSrc = SCNGeometrySource(data: Data(c), semantic: .color, vectorCount: mesh.v.count,
                                     usesFloatComponents: false, componentsPerVector: 4, bytesPerComponent: 1,
                                     dataOffset: 0, dataStride: 4)
        var srcs = [vSrc, cSrc]
        if let nSrc { srcs.append(nSrc) }
        let g = SCNGeometry(sources: srcs, elements: [elem])
        let mat = SCNMaterial()
        mat.diffuse.contents = UIColor.white
        mat.lightingModel = .constant       // stínování je zapečené v barvách vrcholů (computeShade)
        mat.isDoubleSided = true
        g.materials = [mat]
        meshNode.geometry = g
        lastColor = CACurrentMediaTime()
    }

    private func buildEdges() {
        guard let vSrc, let elem else { edgeNode.geometry = nil; return }
        if !mesh.isCloud {   // hrany: stejná síť jako čáry, kousek nad povrchem (proti problikávání)
            let eg = SCNGeometry(sources: nSrc != nil ? [vSrc, nSrc!] : [vSrc], elements: [elem])
            let em = SCNMaterial()
            em.diffuse.contents = UIColor(white: 0.18, alpha: 1)
            em.lightingModel = .constant
            em.fillMode = .lines
            em.isDoubleSided = true
            let (lo, hi) = mesh.bounds()
            let off = max(simd_length(hi - lo) * 0.0004, 1e-4)
            em.shaderModifiers = [.geometry: String(format: "_geometry.position.xyz += _geometry.normal * %.6f;", Double(off))]
            eg.materials = [em]
            edgeNode.geometry = eg
        } else {
            edgeNode.geometry = nil
        }
    }

    /// Výchozí roviny v počátku, velikost podle skenu.
    func showStdPlanes(_ on: Bool) {
        stdPlanes.childNodes.forEach { $0.removeFromParentNode() }
        guard on else { return }
        let (lo, hi) = mesh.bounds()
        let sz = CGFloat(max(simd_length(hi - lo) * 0.6, 10))
        let defs: [(String, SIMD3<Float>, UIColor)] = [
            ("Přední", SIMD3(0, 0, 0), UIColor(red: 0.35, green: 0.6, blue: 1, alpha: 0.18)),
            ("Horní", SIMD3(-Float.pi / 2, 0, 0), UIColor(red: 0.35, green: 1, blue: 0.5, alpha: 0.18)),
            ("Pravá", SIMD3(0, Float.pi / 2, 0), UIColor(red: 1, green: 0.45, blue: 0.4, alpha: 0.18))]
        for (_, rot, col) in defs {
            let g = SCNPlane(width: sz, height: sz)
            let m = SCNMaterial()
            m.diffuse.contents = col
            m.lightingModel = .constant
            m.isDoubleSided = true
            m.writesToDepthBuffer = false
            m.blendMode = .alpha
            g.materials = [m]
            let node = SCNNode(geometry: g)
            node.simdEulerAngles = rot
            node.renderingOrder = 5
            stdPlanes.addChildNode(node)
            let edge = SCNNode(geometry: SCNBox(width: sz, height: sz, length: 0, chamferRadius: 0))
            let em = SCNMaterial()
            em.diffuse.contents = col.withAlphaComponent(0.9)
            em.fillMode = .lines
            em.lightingModel = .constant
            edge.geometry?.materials = [em]
            edge.simdEulerAngles = rot
            stdPlanes.addChildNode(edge)
        }
    }

    func setEdges(_ on: Bool) { edgeNode.isHidden = !on }

    func setAO(_ on: Bool) {
        guard let cam = cameraNode.camera else { return }
        let (lo, hi) = mesh.bounds()
        cam.screenSpaceAmbientOcclusionIntensity = (on && !mesh.isCloud) ? 1.0 : 0
        cam.screenSpaceAmbientOcclusionRadius = CGFloat(max(simd_length(hi - lo) * 0.004, 0.1))
        cam.screenSpaceAmbientOcclusionBias = 0.03
        cam.screenSpaceAmbientOcclusionDepthThreshold = CGFloat(max(simd_length(hi - lo) * 0.01, 0.1))
    }

    func fitView() {
        guard !mesh.v.isEmpty else { return }
        let (lo, hi) = mesh.bounds()
        let c = (lo + hi) / 2
        let diag = max(simd_length(hi - lo), 1e-3)
        let dir = simd_normalize(SIMD3<Float>(1, 0.8, 1.3))
        cameraNode.simdPosition = c + dir * diag * 1.4
        cameraNode.simdLook(at: c, up: SIMD3(0, 1, 0), localFront: SIMD3(0, 0, -1))
        view?.defaultCameraController.target = SCNVector3(c.x, c.y, c.z)
    }

    // ---------- výběr štětcem ----------
    private func key(_ p: SIMD3<Float>) -> SIMD3<Int32> {
        let q = (p - origin) / cell
        return SIMD3(Int32(q.x.rounded(.down)), Int32(q.y.rounded(.down)), Int32(q.z.rounded(.down)))
    }

    private func buildGrid() {
        grid = [:]
        guard !mesh.v.isEmpty else { return }
        let (lo, hi) = mesh.bounds()
        origin = lo
        cell = max(simd_length(hi - lo) / 150, 1e-4)
        grid.reserveCapacity(mesh.v.count / 4)
        for (i, p) in mesh.v.enumerated() { grid[key(p), default: []].append(Int32(i)) }
    }

    /// Štětec v bodě obrazovky p. Vrací true, když něco zasáhl.
    @discardableResult
    func brush(at p: CGPoint, radiusPx: CGFloat, erase: Bool, through: Bool) -> Bool {
        guard let view, !mesh.v.isEmpty else { return false }
        let hits = view.hitTest(p, options: [.rootNode: meshNode,
                                             .searchMode: SCNHitTestSearchMode.closest.rawValue,
                                             .ignoreHiddenNodes: true])
        var P: SIMD3<Float>
        if let h = hits.first {
            P = h.simdWorldCoordinates
        } else if mesh.isCloud, let q = nearestProjected(p, maxPx: radiusPx) {
            P = q
        } else {
            return false
        }
        let sp = view.projectPoint(SCNVector3(P.x, P.y, P.z))
        let q = view.unprojectPoint(SCNVector3(sp.x + Float(radiusPx), sp.y, sp.z))
        let R = max(simd_distance(SIMD3<Float>(q.x, q.y, q.z), P), 1e-6)
        let cam = cameraNode.simdWorldPosition
        let r = min(Int32((R / cell).rounded(.up)), 40)
        let k0 = key(P)
        let R2 = R * R
        let hasN = mesh.n.count == mesh.v.count && !mesh.isCloud
        for dx in -r...r {
            for dy in -r...r {
                for dz in -r...r {
                    guard let arr = grid[k0 &+ SIMD3(dx, dy, dz)] else { continue }
                    for ii in arr {
                        let i = Int(ii)
                        let v = mesh.v[i]
                        if simd_distance_squared(v, P) > R2 { continue }
                        if !through && hasN && simd_dot(mesh.n[i], cam - v) < 0 { continue }   // jen přivrácená strana
                        sel[i] = !erase
                    }
                }
            }
        }
        if CACurrentMediaTime() - lastColor > 0.08 { rebuildGeometry() }
        return true
    }

    /// Mračno bodů: nejbližší promítnutý bod (hitTest body nezasáhne).
    private func nearestProjected(_ p: CGPoint, maxPx: CGFloat) -> SIMD3<Float>? {
        guard let view else { return nil }
        var best = Float(maxPx * maxPx), hit: SIMD3<Float>? = nil, bestZ: Float = .infinity
        let step = max(1, mesh.v.count / 60000)
        var i = 0
        while i < mesh.v.count {
            let v = mesh.v[i]
            let s = view.projectPoint(SCNVector3(v.x, v.y, v.z))
            let dx = s.x - Float(p.x), dy = s.y - Float(p.y)
            let d = dx * dx + dy * dy
            if d < best || (d < Float(maxPx * maxPx) && s.z < bestZ - 1e-4) {
                if d < best { best = d }
                bestZ = s.z
                hit = v
            }
            i += step
        }
        return hit
    }

    var selectedCount: Int { sel.reduce(0) { $0 + ($1 ? 1 : 0) } }

    func selectAll(_ on: Bool) { sel = Array(repeating: on, count: mesh.v.count); rebuildGeometry() }
    func invert() { sel = sel.map { !$0 }; rebuildGeometry() }

    /// Rozšíří výběr na celé souvislé části (jako „Připojené“ v PC verzi).
    func selectConnected() {
        guard !mesh.isCloud else { return }
        var adj = [[Int32]](repeating: [], count: mesh.v.count)
        var i = 0
        while i + 2 < mesh.f.count {
            let a = Int32(mesh.f[i]), b = Int32(mesh.f[i + 1]), c = Int32(mesh.f[i + 2])
            adj[Int(a)] += [b, c]; adj[Int(b)] += [a, c]; adj[Int(c)] += [a, b]
            i += 3
        }
        var stack = (0..<mesh.v.count).filter { sel[$0] }
        while let k = stack.popLast() {
            for nb in adj[k] where !sel[Int(nb)] { sel[Int(nb)] = true; stack.append(Int(nb)) }
        }
        rebuildGeometry()
    }

    func selectedPoints() -> ([SIMD3<Double>], [SIMD3<Double>]) {
        var P = [SIMD3<Double>](), N = [SIMD3<Double>]()
        let hasN = mesh.n.count == mesh.v.count
        for i in 0..<mesh.v.count where sel[i] {
            let v = mesh.v[i]
            P.append(SIMD3(Double(v.x), Double(v.y), Double(v.z)))
            if hasN { let n = mesh.n[i]; N.append(SIMD3(Double(n.x), Double(n.y), Double(n.z))) }
        }
        return (P, N)
    }

    // ---------- prvky ----------
    func showFeatures(_ fs: [Feature], highlight: UUID?) {
        featureRoot.childNodes.forEach { $0.removeFromParentNode() }
        for f in fs {
            let node: SCNNode
            let o = SIMD3<Float>(Float(f.origin.x), Float(f.origin.y), Float(f.origin.z))
            let a = simd_normalize(SIMD3<Float>(Float(f.axis.x), Float(f.axis.y), Float(f.axis.z)))
            let u0 = SIMD3<Float>(Float(f.u.x), Float(f.u.y), Float(f.u.z))
            switch f.kind {
            case .plane:
                node = SCNNode(geometry: SCNPlane(width: CGFloat(f.size.x), height: CGFloat(f.size.y)))
                let u = simd_normalize(u0 - a * simd_dot(u0, a))
                let w = simd_cross(a, u)
                node.simdTransform = simd_float4x4(SIMD4(u, 0), SIMD4(w, 0), SIMD4(a, 0), SIMD4(o, 1))
            case .cylinder:
                node = SCNNode(geometry: SCNCylinder(radius: CGFloat(f.radius), height: CGFloat(f.size.x)))
                let ref: SIMD3<Float> = abs(a.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
                let x = simd_normalize(simd_cross(a, ref))
                let z = simd_cross(x, a)
                node.simdTransform = simd_float4x4(SIMD4(x, 0), SIMD4(a, 0), SIMD4(z, 0), SIMD4(o, 1))
            case .sphere:
                node = SCNNode(geometry: SCNSphere(radius: CGFloat(f.radius)))
                node.simdPosition = o
            }
            let m = SCNMaterial()
            let hl = f.id == highlight
            m.diffuse.contents = hl ? UIColor(red: 0.24, green: 0.55, blue: 1, alpha: 0.55)
                : UIColor(red: 0.3, green: 0.85, blue: 0.55, alpha: 0.4)
            m.isDoubleSided = true
            m.writesToDepthBuffer = false
            m.blendMode = .alpha
            m.lightingModel = .constant
            node.geometry?.materials = [m]
            node.renderingOrder = 10
            featureRoot.addChildNode(node)
        }
    }
}
