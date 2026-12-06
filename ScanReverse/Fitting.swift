import Foundation
import simd

enum FeatureKind: String { case plane = "Rovina", cylinder = "Válec", sphere = "Koule" }

/// Prvek proložený vybranou oblastí skenu (jako v PC verzi ScanReverse).
struct Feature: Identifiable {
    let id = UUID()
    var kind: FeatureKind
    var name: String
    var origin: SIMD3<Double>          // střed
    var axis: SIMD3<Double>            // normála roviny / osa válce
    var u: SIMD3<Double> = SIMD3(1, 0, 0)
    var radius: Double = 0
    var size: SIMD2<Double> = SIMD2(1, 1)   // rovina: šířka × výška, válec: (délka, 0)
    var rms: Double = 0
    var maxErr: Double = 0
    var count: Int = 0

    var describe: String {
        func f(_ x: Double) -> String { String(format: "%.3f", x) }
        func v(_ p: SIMD3<Double>) -> String { "(\(f(p.x)), \(f(p.y)), \(f(p.z)))" }
        switch kind {
        case .plane:
            return "Střed \(v(origin))\nNormála \(v(axis))\nRMS \(f(rms)) mm, max \(f(maxErr)) mm, bodů \(count)"
        case .cylinder:
            return "Ø \(f(2 * radius)) mm, délka \(f(size.x)) mm\nOsa \(v(axis))\nStřed \(v(origin))\nRMS \(f(rms)) mm, max \(f(maxErr)) mm"
        case .sphere:
            return "Ø \(f(2 * radius)) mm\nStřed \(v(origin))\nRMS \(f(rms)) mm, max \(f(maxErr)) mm"
        }
    }
}

enum FitError: LocalizedError {
    case tooFew, failed
    var errorDescription: String? {
        switch self {
        case .tooFew: return "Vyberte tužkou větší oblast skenu (málo bodů)."
        case .failed: return "Proložení se nepodařilo – zkuste jinou oblast."
        }
    }
}

enum Fit {
    /// Vlastní čísla a vektory symetrické matice 3×3 (Jacobi), vzestupně.
    static func eigen(_ a: simd_double3x3) -> ([Double], [SIMD3<Double>]) {
        var A = [[a[0][0], a[1][0], a[2][0]], [a[0][1], a[1][1], a[2][1]], [a[0][2], a[1][2], a[2][2]]]
        var V = [[1.0, 0, 0], [0, 1.0, 0], [0, 0, 1.0]]
        for _ in 0..<50 {
            var p = 0, q = 1
            var mx = abs(A[0][1])
            if abs(A[0][2]) > mx { mx = abs(A[0][2]); p = 0; q = 2 }
            if abs(A[1][2]) > mx { mx = abs(A[1][2]); p = 1; q = 2 }
            if mx < 1e-15 { break }
            let th = 0.5 * atan2(2 * A[p][q], A[q][q] - A[p][p])
            let c = cos(th), s = sin(th)
            for k in 0..<3 {
                let akp = A[k][p], akq = A[k][q]
                A[k][p] = c * akp - s * akq
                A[k][q] = s * akp + c * akq
            }
            for k in 0..<3 {
                let apk = A[p][k], aqk = A[q][k]
                A[p][k] = c * apk - s * aqk
                A[q][k] = s * apk + c * aqk
            }
            for k in 0..<3 {
                let vkp = V[k][p], vkq = V[k][q]
                V[k][p] = c * vkp - s * vkq
                V[k][q] = s * vkp + c * vkq
            }
        }
        var idx = [0, 1, 2]
        idx.sort { A[$0][$0] < A[$1][$1] }
        return (idx.map { A[$0][$0] }, idx.map { simd_normalize(SIMD3(V[0][$0], V[1][$0], V[2][$0])) })
    }

    static func centroid(_ P: [SIMD3<Double>]) -> SIMD3<Double> {
        P.reduce(SIMD3<Double>(0, 0, 0), +) / Double(P.count)
    }

    static func cov(_ P: [SIMD3<Double>], _ c: SIMD3<Double>) -> simd_double3x3 {
        var m = simd_double3x3(0)
        for p in P {
            let d = p - c
            m += simd_double3x3(columns: (d * d.x, d * d.y, d * d.z))
        }
        return m
    }

    static func perp(_ n: SIMD3<Double>) -> SIMD3<Double> {
        let a: SIMD3<Double> = abs(n.x) < 0.9 ? SIMD3(1, 0, 0) : SIMD3(0, 1, 0)
        return simd_normalize(simd_cross(n, a))
    }

    static func plane(_ P: [SIMD3<Double>]) throws -> Feature {
        guard P.count >= 3 else { throw FitError.tooFew }
        let c = centroid(P)
        let (_, vec) = eigen(cov(P, c))
        let n = vec[0], u = vec[2], w = simd_cross(n, u)
        var lo = SIMD2<Double>(.infinity, .infinity), hi = -lo
        var se = 0.0, mx = 0.0
        for p in P {
            let d = p - c
            let q = SIMD2(simd_dot(d, u), simd_dot(d, w))
            lo = simd_min(lo, q); hi = simd_max(hi, q)
            let e = abs(simd_dot(d, n))
            se += e * e; mx = max(mx, e)
        }
        let mid = (lo + hi) / 2
        var f = Feature(kind: .plane, name: "", origin: c + u * mid.x + w * mid.y, axis: n)
        f.u = u
        f.size = simd_max((hi - lo) * 1.2, SIMD2(1, 1))
        f.rms = sqrt(se / Double(P.count)); f.maxErr = mx; f.count = P.count
        return f
    }

    /// Řeší soustavu n×n (Gauss s pivotací).
    static func solve(_ A: [[Double]], _ b: [Double]) -> [Double]? {
        var M = A, y = b
        let n = b.count
        for i in 0..<n {
            var piv = i
            for r in i..<n where abs(M[r][i]) > abs(M[piv][i]) { piv = r }
            if abs(M[piv][i]) < 1e-300 { return nil }
            M.swapAt(i, piv); y.swapAt(i, piv)
            for r in (i + 1)..<max(n, i + 1) {
                let k = M[r][i] / M[i][i]
                for c in i..<n { M[r][c] -= k * M[i][c] }
                y[r] -= k * y[i]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for i in stride(from: n - 1, through: 0, by: -1) {
            var s = y[i]
            for c in (i + 1)..<max(n, i + 1) { s -= M[i][c] * x[c] }
            x[i] = s / M[i][i]
        }
        return x
    }

    static func sphere(_ P: [SIMD3<Double>]) throws -> Feature {
        guard P.count >= 4 else { throw FitError.tooFew }
        let c0 = centroid(P)
        var A = [[Double]](repeating: [Double](repeating: 0, count: 4), count: 4)
        var b = [Double](repeating: 0, count: 4)
        for p in P {
            let d = p - c0
            let row = [2 * d.x, 2 * d.y, 2 * d.z, 1]
            let r = simd_length_squared(d)
            for i in 0..<4 { for j in 0..<4 { A[i][j] += row[i] * row[j] }; b[i] += row[i] * r }
        }
        guard let x = solve(A, b) else { throw FitError.failed }
        let cc = SIMD3(x[0], x[1], x[2])
        let r2 = x[3] + simd_length_squared(cc)
        guard r2 > 0 else { throw FitError.failed }
        let R = sqrt(r2)
        var se = 0.0, mx = 0.0
        for p in P { let e = abs(simd_distance(p - c0, cc) - R); se += e * e; mx = max(mx, e) }
        var f = Feature(kind: .sphere, name: "", origin: c0 + cc, axis: SIMD3(0, 0, 1))
        f.radius = R; f.rms = sqrt(se / Double(P.count)); f.maxErr = mx; f.count = P.count
        return f
    }

    /// Válec: osa z normál (normály jsou na osu kolmé), pak kružnice v rovině kolmé k ose,
    /// nakonec několik kroků Gauss-Newton (osa i poloměr).
    static func cylinder(_ P: [SIMD3<Double>], normals N: [SIMD3<Double>]) throws -> Feature {
        guard P.count >= 6 else { throw FitError.tooFew }
        let c0 = centroid(P)
        var axis: SIMD3<Double>
        let goodN = N.filter { simd_length_squared($0) > 0.5 }
        if goodN.count >= 6 {
            var m = simd_double3x3(0)
            for n in goodN { m += simd_double3x3(columns: (n * n.x, n * n.y, n * n.z)) }
            axis = eigen(m).1[0]
        } else {
            axis = eigen(cov(P, c0)).1[2]
        }
        var center = c0
        var R = 1.0
        for _ in 0..<2 {
            let u = perp(axis), w = simd_cross(axis, u)
            var A = [[Double]](repeating: [0, 0, 0], count: 3)
            var b = [0.0, 0, 0]
            for p in P {
                let d = p - c0
                let x = simd_dot(d, u), y = simd_dot(d, w)
                let row = [2 * x, 2 * y, 1.0]
                for i in 0..<3 { for j in 0..<3 { A[i][j] += row[i] * row[j] }; b[i] += row[i] * (x * x + y * y) }
            }
            guard let s = solve(A, b) else { throw FitError.failed }
            center = c0 + u * s[0] + w * s[1]
            R = sqrt(max(s[2] + s[0] * s[0] + s[1] * s[1], 1e-12))
            // Gauss-Newton: parametry (cx, cy v rovině u,w; naklonění osy ax, ay; R)
            for _ in 0..<10 {
                let u2 = perp(axis), w2 = simd_cross(axis, u2)
                var JtJ = [[Double]](repeating: [Double](repeating: 0, count: 5), count: 5)
                var Jtr = [Double](repeating: 0, count: 5)
                for p in P {
                    let d = p - center
                    let h = simd_dot(d, axis)
                    let rv = d - axis * h
                    let dist = simd_length(rv)
                    if dist < 1e-12 { continue }
                    let g = rv / dist
                    let r = dist - R
                    // derivace vzdálenosti podle posunu středu (v u2, w2) a natočení osy
                    let J = [-simd_dot(g, u2), -simd_dot(g, w2), -h * simd_dot(g, u2), -h * simd_dot(g, w2), -1.0]
                    for i in 0..<5 { for j in 0..<5 { JtJ[i][j] += J[i] * J[j] }; Jtr[i] -= J[i] * r }
                }
                for i in 0..<5 { JtJ[i][i] *= 1.0001; JtJ[i][i] += 1e-12 }
                guard let dx = solve(JtJ, Jtr) else { break }
                center += u2 * dx[0] + w2 * dx[1]
                axis = simd_normalize(axis + u2 * dx[2] + w2 * dx[3])
                R += dx[4]
                if abs(dx[0]) + abs(dx[1]) + abs(dx[4]) < 1e-9 { break }
            }
        }
        guard R.isFinite && R > 0 else { throw FitError.failed }
        var lo = Double.infinity, hi = -Double.infinity
        var se = 0.0, mx = 0.0
        for p in P {
            let d = p - center
            let h = simd_dot(d, axis)
            lo = min(lo, h); hi = max(hi, h)
            let e = abs(simd_length(d - axis * h) - R)
            se += e * e; mx = max(mx, e)
        }
        var f = Feature(kind: .cylinder, name: "", origin: center + axis * ((lo + hi) / 2), axis: axis)
        f.radius = R
        f.size = SIMD2(max(hi - lo, 1e-3), 0)
        f.rms = sqrt(se / Double(P.count)); f.maxErr = mx; f.count = P.count
        return f
    }
}
