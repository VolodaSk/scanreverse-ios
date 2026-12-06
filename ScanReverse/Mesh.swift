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
            m.computeNormals()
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
