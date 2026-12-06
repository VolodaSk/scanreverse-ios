import Foundation
import simd

/// Trojúhelníková síť (nebo mračno bodů, když nemá trojúhelníky).
struct Mesh {
    var v: [SIMD3<Float>] = []
    var f: [UInt32] = []          // trojice indexů
    var n: [SIMD3<Float>] = []    // normály ve vrcholech

    var isCloud: Bool { f.isEmpty }
    var triCount: Int { f.count / 3 }

    mutating func computeNormals() {
        var nn = [SIMD3<Float>](repeating: .zero, count: v.count)
        if !f.isEmpty {
            v.withUnsafeBufferPointer { V in
                f.withUnsafeBufferPointer { F in
                    var i = 0
                    while i + 2 < F.count {
                        let a = Int(F[i]), b = Int(F[i + 1]), c = Int(F[i + 2])
                        let fn = simd_cross(V[b] - V[a], V[c] - V[a])
                        nn[a] += fn; nn[b] += fn; nn[c] += fn
                        i += 3
                    }
                }
            }
        }
        for k in 0..<nn.count {
            let l = simd_length(nn[k])
            nn[k] = l > 1e-20 ? nn[k] / l : SIMD3<Float>(0, 0, 0)
        }
        n = nn
    }

    /// Průměrná vzdálenost sousedních bodů (pro velikost bodů mračna).
    var spacing: Float = 0

    /// Normály mračna bodů z okolí (PCA na mřížce), otočené od středu ven – kvůli stínování.
    mutating func estimateCloudNormals() {
        n = [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: v.count)
        guard v.count >= 8 else { return }
        let (lo, hi) = bounds()
        let ext = simd_max(hi - lo, SIMD3(repeating: 1e-6))
        // odhad rozteče: povrch ~ součet dvou největších stěn obalu
        let s2 = [ext.x * ext.y, ext.y * ext.z, ext.x * ext.z].sorted()
        var h = sqrt((s2[2] + s2[1]) / Float(v.count))
        h = max(h, simd_length(ext) * 1e-5)
        let cell = h * 2.5
        var grid = [SIMD3<Int32>: [Int32]]()
        grid.reserveCapacity(v.count / 4)
        func key(_ p: SIMD3<Float>) -> SIMD3<Int32> {
            let q = (p - lo) / cell
            return SIMD3(Int32(q.x), Int32(q.y), Int32(q.z))
        }
        for (i, p) in v.enumerated() { grid[key(p), default: []].append(Int32(i)) }
        let center = (lo + hi) / 2
        var nnSum: Float = 0, nnCnt = 0
        for i in 0..<v.count {
            let p = v[i], k = key(p)
            var c = SIMD3<Float>(0, 0, 0), cnt: Float = 0
            var xx: Float = 0, xy: Float = 0, xz: Float = 0, yy: Float = 0, yz: Float = 0, zz: Float = 0
            var best: Float = .infinity
            for dx in Int32(-1)...1 { for dy in Int32(-1)...1 { for dz in Int32(-1)...1 {
                guard let arr = grid[k &+ SIMD3(dx, dy, dz)] else { continue }
                for jj in arr.prefix(40) {
                    let q = v[Int(jj)]
                    let d = q - p
                    let dd = simd_length_squared(d)
                    if dd > cell * cell { continue }
                    if Int(jj) != i && dd < best { best = dd }
                    c += d; cnt += 1
                    xx += d.x * d.x; xy += d.x * d.y; xz += d.x * d.z
                    yy += d.y * d.y; yz += d.y * d.z; zz += d.z * d.z
                }
            }}}
            if best.isFinite && i % 7 == 0 { nnSum += sqrt(best); nnCnt += 1 }
            guard cnt >= 4 else { continue }
            let m = c / cnt
            let C = simd_float3x3(columns: (
                SIMD3(xx / cnt - m.x * m.x, xy / cnt - m.x * m.y, xz / cnt - m.x * m.z),
                SIMD3(xy / cnt - m.x * m.y, yy / cnt - m.y * m.y, yz / cnt - m.y * m.z),
                SIMD3(xz / cnt - m.x * m.z, yz / cnt - m.y * m.z, zz / cnt - m.z * m.z)))
            // nejmenší vlastní vektor = inverzní mocninná metoda na (tr·I − C)
            let tr = C[0][0] + C[1][1] + C[2][2] + 1e-12
            let B = simd_float3x3(diagonal: SIMD3(repeating: tr)) - C
            var e = SIMD3<Float>(0.577, 0.577, 0.577)
            for _ in 0..<12 { e = simd_normalize(B * e) }
            if simd_dot(e, p - center) < 0 { e = -e }
            n[i] = e
        }
        spacing = nnCnt > 0 ? nnSum / Float(nnCnt) : h
    }

    func bounds() -> (SIMD3<Float>, SIMD3<Float>) {
        guard var lo = v.first else { return (.zero, .zero) }
        var hi = lo
        for p in v { lo = simd_min(lo, p); hi = simd_max(hi, p) }
        return (lo, hi)
    }

    func area() -> Float {
        var a: Float = 0
        var i = 0
        while i + 2 < f.count {
            a += simd_length(simd_cross(v[Int(f[i + 1])] - v[Int(f[i])], v[Int(f[i + 2])] - v[Int(f[i])])) * 0.5
            i += 3
        }
        return a
    }

    /// Spojí stejné body a případně zjednoduší síť shlukováním vrcholů na mřížce
    /// (rychlé a úsporné – vhodné pro iPad s 2 GB RAM).
    static func build(v: [SIMD3<Float>], f: [UInt32], targetTris: Int) -> Mesh {
        var m = Mesh(v: v, f: f)
        let (lo, hi) = m.bounds()
        let diag = max(simd_length(hi - lo), 1e-6)
        if f.isEmpty {   // mračno bodů – jen prořídit
            let limit = max(targetTris, 1) * 2
            if targetTris > 0 && v.count > limit {
                let step = Double(v.count) / Double(limit)
                var out: [SIMD3<Float>] = []
                out.reserveCapacity(limit)
                var t = 0.0
                while Int(t) < v.count { out.append(v[Int(t)]); t += step }
                m.v = out
            }
            m.estimateCloudNormals()
            return m
        }
        var cell = diag * 1e-6
        if targetTris > 0 && m.triCount > targetTris {
            cell = max(sqrt(2 * m.area() / Float(targetTris)), cell)
        }
        m = cluster(m, cell: cell, average: cell > diag * 1e-5, origin: lo)
        m.computeNormals()
        return m
    }

    static func cluster(_ m: Mesh, cell: Float, average: Bool, origin: SIMD3<Float>) -> Mesh {
        var map = [SIMD3<Int32>: UInt32]()
        map.reserveCapacity(min(m.v.count, 4_000_000))
        var remap = [UInt32](repeating: 0, count: m.v.count)
        var sum: [SIMD3<Float>] = []
        var cnt: [Float] = []
        let inv = 1 / cell
        for (i, p) in m.v.enumerated() {
            let q = (p - origin) * inv
            let k = SIMD3<Int32>(Int32(q.x.rounded(.down)), Int32(q.y.rounded(.down)), Int32(q.z.rounded(.down)))
            if let id = map[k] {
                remap[i] = id
                if average { sum[Int(id)] += p; cnt[Int(id)] += 1 }
            } else {
                let id = UInt32(sum.count)
                map[k] = id
                remap[i] = id
                sum.append(p)
                cnt.append(1)
            }
        }
        var out = Mesh()
        out.v = average ? zip(sum, cnt).map { $0 / $1 } : sum
        var f: [UInt32] = []
        f.reserveCapacity(m.f.count)
        var i = 0
        while i + 2 < m.f.count {
            let a = remap[Int(m.f[i])], b = remap[Int(m.f[i + 1])], c = remap[Int(m.f[i + 2])]
            if a != b && b != c && a != c { f.append(a); f.append(b); f.append(c) }
            i += 3
        }
        out.f = f
        return out
    }

    /// Nová síť bez vybraných vrcholů (a trojúhelníků, které se jich dotýkají).
    func removing(_ sel: [Bool]) -> Mesh {
        var remap = [Int32](repeating: -1, count: v.count)
        var out = Mesh()
        for i in 0..<v.count where !sel[i] {
            remap[i] = Int32(out.v.count)
            out.v.append(v[i])
            if i < n.count { out.n.append(n[i]) }
        }
        var i = 0
        while i + 2 < f.count {
            let a = remap[Int(f[i])], b = remap[Int(f[i + 1])], c = remap[Int(f[i + 2])]
            if a >= 0 && b >= 0 && c >= 0 { out.f += [UInt32(a), UInt32(b), UInt32(c)] }
            i += 3
        }
        if out.n.count != out.v.count { out.computeNormals() }
        return out
    }

    /// Ponechá jen největší souvislou část (odstraní plovoucí kousky).
    func largestPart() -> Mesh {
        if f.isEmpty { return self }
        var parent = Array(0..<v.count)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        var i = 0
        while i + 2 < f.count {
            let a = find(Int(f[i])), b = find(Int(f[i + 1])), c = find(Int(f[i + 2]))
            parent[b] = a; parent[find(c)] = a
            i += 3
        }
        var size = [Int: Int]()
        for k in 0..<v.count { size[find(k), default: 0] += 1 }
        guard let best = size.max(by: { $0.value < $1.value })?.key else { return self }
        let sel = (0..<v.count).map { find($0) != best }
        return removing(sel)
    }
}
