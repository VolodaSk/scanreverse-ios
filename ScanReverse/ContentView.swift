import SwiftUI
import UniformTypeIdentifiers

@main
struct ScanReverseApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct SceneViewer: UIViewRepresentable {
    let st: AppState

    func makeUIView(context: Context) -> PencilSCNView {
        let v = PencilSCNView(frame: .zero)
        st.ctrl.attach(v)
        v.onPencil = { [weak st] p, phase in st?.pencil(p, phase) }
        return v
    }

    func updateUIView(_ v: PencilSCNView, context: Context) {}
}

struct ContentView: View {
    @StateObject private var st = AppState()

    private var meshTypes: [UTType] {
        ["stl", "obj", "ply"].compactMap { UTType(filenameExtension: $0) } + [.data]
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                SceneViewer(st: st).ignoresSafeArea()
                if !st.hasMesh && st.busy == nil {
                    VStack(spacing: 12) {
                        Image(systemName: "cube.transparent").font(.system(size: 56))
                        Text("ScanReverse").font(.title.bold())
                        Text("Otevřete sken tlačítkem Otevřít vpravo.\nPrsty: 1 prst = otáčení, 2 prsty = posun a zoom.\nApple Pencil = výběr oblasti (červeně).")
                            .multilineTextAlignment(.center).foregroundColor(.secondary)
                    }
                    .foregroundColor(.white)
                    .allowsHitTesting(false)
                }
                if let b = st.busy {
                    VStack(spacing: 10) { ProgressView(); Text(b) }
                        .padding(20)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            Divider()
            SidePanel(st: st).frame(width: 300)
        }
        .preferredColorScheme(.dark)
        .fileImporter(isPresented: $st.showImporter, allowedContentTypes: meshTypes) { r in
            if case .success(let url) = r { st.open(url) }
        }
        .fileExporter(isPresented: $st.showExporter, document: st.exportDoc, contentType: stlType,
                      defaultFilename: st.fileName + "_upraveny") { r in
            if case .failure(let e) = r { st.alert = e.localizedDescription }
        }
        .alert("ScanReverse", isPresented: Binding(get: { st.alert != nil }, set: { if !$0 { st.alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(st.alert ?? "") }
    }
}

struct SidePanel: View {
    @ObservedObject var st: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Soubor
                GroupBox("Soubor") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Button { st.showImporter = true } label: { Label("Otevřít", systemImage: "folder") }
                                .buttonStyle(.borderedProminent)
                            Button { st.exportSTL() } label: { Label("Export STL", systemImage: "square.and.arrow.up") }
                                .buttonStyle(.bordered).disabled(!st.hasMesh)
                        }
                        Picker("Zjednodušit na", selection: $st.target) {
                            ForEach(0..<AppState.targets.count, id: \.self) { i in
                                Text(AppState.targets[i].0).tag(AppState.targets[i].1)
                            }
                        }
                        .pickerStyle(.menu)
                        Text("Velký sken se při otevření zjednoduší (iPad 6 má 2 GB RAM).")
                            .font(.caption2).foregroundColor(.secondary)
                        Text(st.info).font(.caption).foregroundColor(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }

                // Výběr
                GroupBox("Výběr tužkou") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("", selection: $st.erase) {
                            Text("Přidat").tag(false)
                            Text("Odebrat").tag(true)
                        }.pickerStyle(.segmented)
                        HStack {
                            Text("Štětec")
                            Slider(value: $st.brushPx, in: 5...120)
                            Text("\(Int(st.brushPx)) px").font(.caption.monospacedDigit()).frame(width: 48)
                        }
                        Toggle("I přes skryté (zadní strana)", isOn: $st.through)
                        Toggle("Kreslit prstem (bez tužky)", isOn: $st.fingerDraw)
                        Text("Vybráno bodů: \(st.selCount)").font(.caption).foregroundColor(.secondary)
                        HStack {
                            Button("Vše") { st.selectAll() }
                            Button("Zrušit") { st.clearSel() }
                            Button("Invertovat") { st.invert() }
                        }.buttonStyle(.bordered).disabled(!st.hasMesh)
                        HStack {
                            Button("Připojené") { st.connected() }
                            Button(role: .destructive) { st.deleteSel() } label: { Text("Smazat výběr") }
                        }.buttonStyle(.bordered).disabled(!st.hasMesh)
                        HStack {
                            Button("Ponechat výběr") { st.keepSel() }
                            Button("Jen největší část") { st.keepLargest() }
                        }.buttonStyle(.bordered).disabled(!st.hasMesh)
                        Button { st.undo() } label: { Label("Zpět", systemImage: "arrow.uturn.backward") }
                            .buttonStyle(.bordered).disabled(!st.canUndo)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }

                // Prvky
                GroupBox("Prvky z výběru") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Button { st.fit(.plane) } label: { Label("Rovina", systemImage: "square") }
                            Button { st.fit(.cylinder) } label: { Label("Válec", systemImage: "cylinder") }
                            Button { st.fit(.sphere) } label: { Label("Koule", systemImage: "circle") }
                        }.buttonStyle(.bordered).disabled(!st.hasMesh)
                        ForEach(st.features) { f in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(f.name).bold()
                                    Spacer()
                                    Button(role: .destructive) { st.deleteFeature(f.id) } label: { Image(systemName: "trash") }
                                }
                                Text(f.describe).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                                    .textSelection(.enabled)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8)
                                .fill(st.activeFeature == f.id ? Color.blue.opacity(0.25) : Color.white.opacity(0.05)))
                            .onTapGesture { st.activeFeature = (st.activeFeature == f.id) ? nil : f.id }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("Pohled") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Hrany sítě (trojúhelníky)", isOn: $st.showEdges)
                        Toggle("Výchozí roviny (Přední, Horní, Pravá)", isOn: $st.stdPlanes)
                        Toggle("Stínování záhybů", isOn: $st.ambientOcc)
                        Button { st.ctrl.fitView() } label: { Label("Přizpůsobit", systemImage: "arrow.up.left.and.arrow.down.right") }
                            .buttonStyle(.bordered).disabled(!st.hasMesh)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("ScanReverse pro iPad 0.2.3").font(.caption2).foregroundColor(.secondary)
            }
            .padding(12)
        }
    }
}
