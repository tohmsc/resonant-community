import Foundation

/// Kuhn-Munkres (Hungarian) O(n^3) solver for optimal 1:1 bipartite assignment.
enum HungarianSolver {

    /// Solves min-cost assignment on a row-major `n x n` non-negative integer
    /// matrix. Returns `assign[row] = col`.
    static func solve(costSquare cost: [Int], n: Int) -> [Int] {
        guard n > 0 else { return [] }
        let inf = Int.max / 4
        var u = [Int](repeating: 0, count: n + 1)
        var v = [Int](repeating: 0, count: n + 1)
        var p = [Int](repeating: 0, count: n + 1)
        var way = [Int](repeating: 0, count: n + 1)

        for i in 1...n {
            p[0] = i
            var j0 = 0
            var minv = [Int](repeating: inf, count: n + 1)
            var used = [Bool](repeating: false, count: n + 1)

            repeat {
                used[j0] = true
                let i0 = p[j0]
                var delta = inf
                var j1 = 0
                for j in 1...n where !used[j] {
                    let cur = cost[(i0 - 1) * n + (j - 1)] - u[i0] - v[j]
                    if cur < minv[j] {
                        minv[j] = cur
                        way[j] = j0
                    }
                    if minv[j] < delta {
                        delta = minv[j]
                        j1 = j
                    }
                }
                for j in 0...n {
                    if used[j] {
                        u[p[j]] += delta
                        v[j] -= delta
                    } else {
                        minv[j] -= delta
                    }
                }
                j0 = j1
            } while p[j0] != 0

            repeat {
                let j1 = way[j0]
                p[j0] = p[j1]
                j0 = j1
            } while j0 != 0
        }

        var assign = [Int](repeating: -1, count: n)
        for j in 1...n where p[j] != 0 {
            assign[p[j] - 1] = j - 1
        }
        return assign
    }

    /// Maximizes total score on a rectangular `scores[row][col]` matrix.
    /// Non-finite or negative-infinity entries are treated as forbidden/worst.
    /// Returns `assign[row] = col`, or `-1` for rows left unassigned when `rows > cols`.
    static func maxScoreAssignment(scores: [[Double]]) -> [Int] {
        let rows = scores.count
        guard rows > 0 else { return [] }
        let cols = scores[0].count
        guard cols > 0 else { return Array(repeating: -1, count: rows) }

        let finite = scores.flatMap { $0 }.filter { $0.isFinite }
        let maxScore = finite.max() ?? 0
        let minScore = finite.min() ?? 0
        let sentinel = minScore - 1

        let n = max(rows, cols)
        let scale = 1_000_000.0
        var cost = [Int](repeating: 0, count: n * n)
        let perEntryCap = Double(Int.max / max(16, 4 * n))

        for r in 0..<rows {
            precondition(scores[r].count == cols, "Jagged score matrix is not supported")
            for c in 0..<cols {
                let score = scores[r][c].isFinite ? scores[r][c] : sentinel
                let delta = max(0, maxScore - score)
                // Bound each cost entry cleanly so `n`-row potential updates never approach Int.max / 4.
                let scaled = min(delta * scale, perEntryCap)
                cost[r * n + c] = Int(scaled.rounded())
            }
        }

        let assign = solve(costSquare: cost, n: n)
        return (0..<rows).map { row in
            let col = assign[row]
            return col < cols ? col : -1
        }
    }
}
