import Foundation
import simd

enum MeshIOError: LocalizedError {
    case unknownFormat, empty, ply(String)
    var errorDescription: String? {
        switch self {
        case .unknownFormat: return "Neznámý formát souboru (podporováno STL, OBJ, PLY)."
        case .empty: return "Soubor neobsahuje žádné body."
        case .ply(let s): return "PLY: \(s)"
        }
    }
}

enum MeshIO {
    static func load(url: URL, targetTris: Int) throws -> Mesh {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let ext = url.pathExtension.lowercased()
        var v: [SIMD3<Float>] = []
        var f: [UInt32] = []
        switch ext {
        case "stl": (v, f) = stl(data)
        case "obj": (v, f) = obj(data)
        case "ply": (v, f) = try ply(data)
        default: throw MeshIOError.unknownFormat
        }
        if v.isEmpty { throw MeshIOError.empty }
        return Mesh.build(v: v, f: f, targetTris: targetTris)
    }

    // ---------- STL ----------
    static func stl(_ d: Data) -> ([SIMD3<Float>], [UInt32]) {
        if d.count >= 84 {
            let n = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self) }
            if 84 + 50 * Int(n) == d.count {
                var v = [SIMD3<Float>]()
                v.reserveCapacity(Int(n) * 3)
                d.withUnsafeBytes { b in
                    for t in 0..<Int(n) {
                        let o = 84 + 50 * t + 12
                        for k in 0..<3 {
                            let q = o + 12 * k
                            v.append(SIMD3(b.loadUnaligned(fromByteOffset: q, as: Float.self),
                                           b.loadUnaligned(fromByteOffset: q + 4, as: Float.self),
                                           b.loadUnaligned(fromByteOffset: q + 8, as: Float.self)))
                        }
                    }
                }
                return (v, (0..<UInt32(v.count)).map { $0 })
            }
        }
        // ASCII STL: hledáme slovo „vertex“
        var v = [SIMD3<Float>]()
        withCString(d) { p, n in
            var i = 0
            while i + 6 < n {
                if p[i] == 118, p[i + 1] == 101, p[i + 2] == 114, p[i + 3] == 116, p[i + 4] == 101, p[i + 5] == 120 {
                    var e: UnsafeMutablePointer<CChar>? = nil
                    let x = strtof(p + i + 6, &e)
                    let y = strtof(e!, &e)
                    let z = strtof(e!, &e)
                    v.append(SIMD3(x, y, z))
                    i = e! - p
                } else {
                    i += 1
                }
            }
        }
        return (v, (0..<UInt32(v.count)).map { $0 })
    }

    /// Data jako C řetězec zakončený nulou (pro rychlé strtof / strtol).
    static func withCString(_ d: Data, _ body: (UnsafeMutablePointer<CChar>, Int) -> Void) {
        let n = d.count
        let p = UnsafeMutablePointer<CChar>.allocate(capacity: n + 1)
        defer { p.deallocate() }
        d.withUnsafeBytes { b in
            if let base = b.baseAddress { memcpy(p, base, n) }
        }
        p[n] = 0
        body(p, n)
    }

    // ---------- OBJ ----------
    static func obj(_ d: Data) -> ([SIMD3<Float>], [UInt32]) {
        var v = [SIMD3<Float>]()
        var f = [UInt32]()
        withCString(d) { p, n in
            var i = 0
            var poly = [Int]()
            while i < n {
                // začátek řádku
                while i < n && (p[i] == 32 || p[i] == 9) { i += 1 }
                if i + 1 < n && p[i] == 118 && (p[i + 1] == 32 || p[i + 1] == 9) {   // "v "
                    var e: UnsafeMutablePointer<CChar>? = nil
                    let x = strtof(p + i + 1, &e)
                    let y = strtof(e!, &e)
                    let z = strtof(e!, &e)
                    v.append(SIMD3(x, y, z))
                    i = e! - p
                } else if i + 1 < n && p[i] == 102 && (p[i + 1] == 32 || p[i + 1] == 9) {   // "f "
                    i += 1
                    poly.removeAll(keepingCapacity: true)
                    while i < n {
                        while i < n && (p[i] == 32 || p[i] == 9) { i += 1 }
                        if i >= n || p[i] == 10 || p[i] == 13 { break }
                        var e: UnsafeMutablePointer<CChar>? = nil
                        let k = strtol(p + i, &e, 10)
                        let j = e! - p
                        if j == i { i += 1; continue }
                        poly.append(k < 0 ? v.count + k : k - 1)
                        i = j
                        while i < n && p[i] != 32 && p[i] != 9 && p[i] != 10 && p[i] != 13 { i += 1 }   // přeskočit /vt/vn
                    }
                    if poly.count >= 3 {
                        for t in 1..<(poly.count - 1) where poly[0] >= 0 && poly[t] >= 0 && poly[t + 1] >= 0 {
                            f += [UInt32(poly[0]), UInt32(poly[t]), UInt32(poly[t + 1])]
                        }
                    }
                }
                while i < n && p[i] != 10 { i += 1 }
                i += 1
            }
        }
        let nv = UInt32(v.count)
        var ok = [UInt32]()
        ok.reserveCapacity(f.count)
        var i = 0
        while i + 2 < f.count {
            if f[i] < nv && f[i + 1] < nv && f[i + 2] < nv { ok += [f[i], f[i + 1], f[i + 2]] }
            i += 3
        }
        return (v, ok)
    }

    // ---------- PLY ----------
    struct PlyProp { var name: String; var type: String; var list: Bool; var countType: String }
    struct PlyElem { var name: String; var count: Int; var props: [PlyProp] }

    static func typeSize(_ t: String) -> Int {
        switch t {
        case "char", "int8", "uchar", "uint8": return 1
        case "short", "int16", "ushort", "uint16": return 2
        case "double", "float64": return 8
        default: return 4
        }
    }

    static func ply(_ d: Data) throws -> ([SIMD3<Float>], [UInt32]) {
        guard let endR = d.range(of: Data("end_header".utf8)) else { throw MeshIOError.ply("chybí hlavička") }
        var bodyStart = endR.upperBound
        while bodyStart < d.count && d[bodyStart] != 10 { bodyStart += 1 }
        bodyStart += 1
        let header = String(decoding: d[d.startIndex..<endR.lowerBound], as: UTF8.self)
        var format = "ascii"
        var elems = [PlyElem]()
        for line in header.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let t = line.split(separator: " ").map(String.init)
            guard let k = t.first else { continue }
            if k == "format", t.count > 1 { format = t[1] }
            if k == "element", t.count > 2 { elems.append(PlyElem(name: t[1], count: Int(t[2]) ?? 0, props: [])) }
            if k == "property", !elems.isEmpty {
                if t.count > 4 && t[1] == "list" {
                    elems[elems.count - 1].props.append(PlyProp(name: t[4], type: t[3], list: true, countType: t[2]))
                } else if t.count > 2 {
                    elems[elems.count - 1].props.append(PlyProp(name: t[2], type: t[1], list: false, countType: ""))
                }
            }
        }
        var v = [SIMD3<Float>]()
        var f = [UInt32]()
        if format == "ascii" {
            withCString(d) { p, n in
                var cur = UnsafeMutablePointer(p + bodyStart)
                func next() -> Double {
                    var e: UnsafeMutablePointer<CChar>? = nil
                    let x = strtod(cur, &e)
                    cur = e!
                    return x
                }
                for el in elems {
                    for _ in 0..<el.count {
                        var xyz = SIMD3<Float>(0, 0, 0)
                        for pr in el.props {
                            if pr.list {
                                let c = Int(next())
                                var ids = [Int]()
                                for _ in 0..<c { ids.append(Int(next())) }
                                if el.name == "face" && (pr.name == "vertex_indices" || pr.name == "vertex_index") && c >= 3 {
                                    for t in 1..<(c - 1) { f += [UInt32(ids[0]), UInt32(ids[t]), UInt32(ids[t + 1])] }
                                }
                            } else {
                                let x = Float(next())
                                if pr.name == "x" { xyz.x = x } else if pr.name == "y" { xyz.y = x } else if pr.name == "z" { xyz.z = x }
                            }
                        }
                        if el.name == "vertex" { v.append(xyz) }
                    }
                }
                _ = n
            }
        } else if format == "binary_little_endian" {
            try d.withUnsafeBytes { b in
                var o = bodyStart - d.startIndex
                func rd(_ t: String) throws -> Double {
                    let s = typeSize(t)
                    guard o + s <= b.count else { throw MeshIOError.ply("soubor je zkrácený") }
                    defer { o += s }
                    switch t {
                    case "char", "int8": return Double(b.loadUnaligned(fromByteOffset: o, as: Int8.self))
                    case "uchar", "uint8": return Double(b.loadUnaligned(fromByteOffset: o, as: UInt8.self))
                    case "short", "int16": return Double(b.loadUnaligned(fromByteOffset: o, as: Int16.self))
                    case "ushort", "uint16": return Double(b.loadUnaligned(fromByteOffset: o, as: UInt16.self))
                    case "int", "int32": return Double(b.loadUnaligned(fromByteOffset: o, as: Int32.self))
                    case "uint", "uint32": return Double(b.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                    case "double", "float64": return b.loadUnaligned(fromByteOffset: o, as: Double.self)
                    default: return Double(b.loadUnaligned(fromByteOffset: o, as: Float.self))
                    }
                }
                for el in elems {
                    // rychlá cesta: vrchol jen s pevnými vlastnostmi
                    let fixed = !el.props.contains { $0.list }
                    let stride = el.props.reduce(0) { $0 + typeSize($1.type) }
                    let ix = el.props.firstIndex { $0.name == "x" }
                    if el.name == "vertex" && fixed, let ix = ix, el.props[ix].type.hasPrefix("float") || el.props[ix].type == "float",
                       let iy = el.props.firstIndex(where: { $0.name == "y" }), let iz = el.props.firstIndex(where: { $0.name == "z" }),
                       typeSize(el.props[ix].type) == 4, typeSize(el.props[iy].type) == 4, typeSize(el.props[iz].type) == 4 {
                        let off = el.props.map { typeSize($0.type) }
                        let ox = off[..<ix].reduce(0, +), oy = off[..<iy].reduce(0, +), oz = off[..<iz].reduce(0, +)
                        guard o + stride * el.count <= b.count else { throw MeshIOError.ply("soubor je zkrácený") }
                        v.reserveCapacity(el.count)
                        for k in 0..<el.count {
                            let q = o + k * stride
                            v.append(SIMD3(b.loadUnaligned(fromByteOffset: q + ox, as: Float.self),
                                           b.loadUnaligned(fromByteOffset: q + oy, as: Float.self),
                                           b.loadUnaligned(fromByteOffset: q + oz, as: Float.self)))
                        }
                        o += stride * el.count
                        continue
                    }
                    for _ in 0..<el.count {
                        var xyz = SIMD3<Float>(0, 0, 0)
                        for pr in el.props {
                            if pr.list {
                                let c = Int(try rd(pr.countType))
                                var ids = [Int]()
                                ids.reserveCapacity(c)
                                for _ in 0..<c { ids.append(Int(try rd(pr.type))) }
                                if el.name == "face" && (pr.name == "vertex_indices" || pr.name == "vertex_index") && c >= 3 {
                                    for t in 1..<(c - 1) { f += [UInt32(ids[0]), UInt32(ids[t]), UInt32(ids[t + 1])] }
                                }
                            } else {
                                let x = Float(try rd(pr.type))
                                if pr.name == "x" { xyz.x = x } else if pr.name == "y" { xyz.y = x } else if pr.name == "z" { xyz.z = x }
                            }
                        }
                        if el.name == "vertex" { v.append(xyz) }
                    }
                }
            }
        } else {
            throw MeshIOError.ply("formát \(format) není podporován")
        }
        let nv = UInt32(v.count)
        var ok = [UInt32]()
        ok.reserveCapacity(f.count)
        var i = 0
        while i + 2 < f.count {
            if f[i] < nv && f[i + 1] < nv && f[i + 2] < nv { ok += [f[i], f[i + 1], f[i + 2]] }
            i += 3
        }
        return (v, ok)
    }

    // ---------- export ----------
    static func stlData(_ m: Mesh) -> Data {
        var d = Data(count: 80)
        var n = UInt32(m.triCount)
        withUnsafeBytes(of: &n) { d.append(contentsOf: $0) }
        d.reserveCapacity(84 + 50 * m.triCount)
        var i = 0
        while i + 2 < m.f.count {
            let a = m.v[Int(m.f[i])], b = m.v[Int(m.f[i + 1])], c = m.v[Int(m.f[i + 2])]
            let nn = simd_normalize(simd_cross(b - a, c - a))
            var rec: [Float] = [nn.x.isNaN ? 0 : nn.x, nn.y.isNaN ? 0 : nn.y, nn.z.isNaN ? 0 : nn.z,
                                a.x, a.y, a.z, b.x, b.y, b.z, c.x, c.y, c.z]
            rec.withUnsafeBytes { d.append(contentsOf: $0) }
            d.append(contentsOf: [0, 0])
            i += 3
        }
        return d
    }
}
