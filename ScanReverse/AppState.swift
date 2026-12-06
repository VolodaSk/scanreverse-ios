import SwiftUI
import UniformTypeIdentifiers
import simd

let stlType = UTType(filenameExtension: "stl", conformingTo: .data) ?? .data

struct STLDocument: FileDocument {
    static var readableContentTypes: [UTType] { [stlType] }
    static var writableContentTypes: [UTType] { [stlType] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// Stav aplikace (vše na hlavním vlákně).
final class AppState: ObservableObject {
    let ctrl = SceneController()

    @Published var hasMesh = false
    @Published var info = "Otevřete sken (STL, OBJ, PLY) tlačítkem Otevřít."
    @Published var busy: String? = nil
    @Published var brushPx: Double = 30
    @Published var erase = false
    @Published var through = false
    @Published var fingerDraw = false { didSet { ctrl.view?.setFingerDraw(fingerDraw) } }
    @Published var selCount = 0
    @Published var features: [Feature] = []
    @Published var activeFeature: UUID? = nil { didSet { ctrl.showFeatures(features, highlight: activeFeature) } }
    @Published var target = 150_000
    @Published var showImporter = false
    @Published var showExporter = false
    @Published var exportDoc = STLDocument(data: Data())
    @Published var alert: String? = nil
    @Published var canUndo = false
    @Published var showEdges = false { didSet { ctrl.setEdges(showEdges) } }
    @Published var ambientOcc = false { didSet { ctrl.setAO(ambientOcc) } }
    @Published var stdPlanes = false { didSet { ctrl.showStdPlanes(stdPlanes) } }

    private var undoMesh: Mesh? = nil
    var fileName = "sken"

    static let targets: [(String, Int)] = [("100 tis. △ (rychlé)", 100_000), ("150 tis. △", 150_000),
                                           ("250 tis. △", 250_000), ("400 tis. △ (pomalé)", 400_000),
                                           ("Původní (bez zjednodušení)", 0)]

    // ---------- soubor ----------
    /// Soubor z aplikace Soubory (OneDrive, iCloud…) může být jen odkaz – stáhne ho a zkopíruje k aplikaci.
    static func localCopy(_ url: URL) throws -> URL {
        let ok = url.startAccessingSecurityScopedResource()
        defer { if ok { url.stopAccessingSecurityScopedResource() } }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("import", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent(url.lastPathComponent)
        var cerr: NSError? = nil
        var inner: Error? = nil
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &cerr) { u in
            do { try FileManager.default.copyItem(at: u, to: dst) } catch { inner = error }
        }
        if let e = cerr { throw e }
        if let e = inner { throw e }
        return dst
    }

    func open(_ url: URL) {
        let tgt = target
        fileName = url.deletingPathExtension().lastPathComponent
        busy = "Načítám a zjednodušuji \(url.lastPathComponent)…"
        // přístup k souboru je nutné začít hned (ještě na hlavním vlákně), kopie pak na pozadí
        let ok = url.startAccessingSecurityScopedResource()
        DispatchQueue.global(qos: .userInitiated).async {
            let res: Result<Mesh, Error>
            do {
                let local = try AppState.localCopy(url)
                res = .success(try MeshIO.load(url: local, targetTris: tgt))
                try? FileManager.default.removeItem(at: local)
            } catch { res = .failure(error) }
            if ok { url.stopAccessingSecurityScopedResource() }
            DispatchQueue.main.async {
                self.busy = nil
                switch res {
                case .success(let m):
                    self.undoMesh = nil
                    self.canUndo = false
                    self.features = []
                    self.ctrl.showFeatures([], highlight: nil)
                    self.ctrl.setMesh(m)
                    self.ctrl.setEdges(self.showEdges)
                    self.ctrl.setAO(self.ambientOcc)
                    self.ctrl.showStdPlanes(self.stdPlanes)
                    self.hasMesh = true
                    self.updateInfo()
                case .failure(let e):
                    self.alert = e.localizedDescription
                }
            }
        }
    }

    func exportSTL() {
        guard hasMesh else { return }
        exportDoc = STLDocument(data: MeshIO.stlData(ctrl.mesh))
        showExporter = true
    }

    func updateInfo() {
        let m = ctrl.mesh
        let (lo, hi) = m.bounds()
        let s = hi - lo
        info = String(format: "%@\n%ld bodů, %@\nRozměr %.1f × %.1f × %.1f mm",
                      fileName, m.v.count, m.isCloud ? "mračno bodů (bez sítě)" : "\(m.triCount) trojúhelníků",
                      s.x, s.y, s.z)
        selCount = ctrl.selectedCount
    }

    // ---------- výběr ----------
    func pencil(_ p: CGPoint, _ phase: UITouch.Phase) {
        guard hasMesh, busy == nil else { return }
        switch phase {
        case .began, .moved:
            ctrl.brush(at: p, radiusPx: CGFloat(brushPx), erase: erase, through: through)
        default:
            ctrl.rebuildGeometry()
            selCount = ctrl.selectedCount
        }
    }

    func clearSel() { ctrl.selectAll(false); selCount = 0 }
    func selectAll() { ctrl.selectAll(true); selCount = ctrl.selectedCount }
    func invert() { ctrl.invert(); selCount = ctrl.selectedCount }
    func connected() { ctrl.selectConnected(); selCount = ctrl.selectedCount }

    private func meshOp(_ name: String, _ f: @escaping (Mesh, [Bool]) -> Mesh) {
        let m = ctrl.mesh, s = ctrl.sel
        busy = name + "…"
        DispatchQueue.global(qos: .userInitiated).async {
            let out = f(m, s)
            DispatchQueue.main.async {
                self.busy = nil
                self.undoMesh = m
                self.canUndo = true
                self.ctrl.setMesh(out, fit: false)
                self.updateInfo()
            }
        }
    }

    func deleteSel() {
        guard selCount > 0 else { alert = "Nic není vybráno – vyberte oblast tužkou."; return }
        meshOp("Mažu výběr") { m, s in m.removing(s) }
    }

    func keepSel() {
        guard selCount > 0 else { alert = "Nic není vybráno – vyberte oblast tužkou."; return }
        meshOp("Ponechávám výběr") { m, s in m.removing(s.map { !$0 }) }
    }

    func keepLargest() { meshOp("Odstraňuji malé části") { m, _ in m.largestPart() } }

    func undo() {
        guard let m = undoMesh else { return }
        undoMesh = nil
        canUndo = false
        ctrl.setMesh(m, fit: false)
        updateInfo()
    }

    // ---------- prvky ----------
    func fit(_ kind: FeatureKind) {
        let (P, N) = ctrl.selectedPoints()
        do {
            var f: Feature
            switch kind {
            case .plane: f = try Fit.plane(P)
            case .sphere: f = try Fit.sphere(P)
            case .cylinder: f = try Fit.cylinder(P, normals: N)
            }
            let n = features.filter { $0.kind == kind }.count + 1
            f.name = "\(kind.rawValue) \(n)"
            features.append(f)
            activeFeature = f.id
            clearSel()
        } catch {
            alert = error.localizedDescription
        }
    }

    func deleteFeature(_ id: UUID) {
        features.removeAll { $0.id == id }
        if activeFeature == id { activeFeature = nil } else { ctrl.showFeatures(features, highlight: activeFeature) }
    }
}
