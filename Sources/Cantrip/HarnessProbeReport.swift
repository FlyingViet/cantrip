import Foundation

/// A committed checker owns the assertions. Never parse proof from assistant text or from a build log.
struct HarnessProbeReport: Decodable {
    let behavior: Int?
    let boundary: Int?
    let reproduced: String?
    let regression: String?
    let render: Render?
    let performance: Performance?
    let deployment: Deployment?
    let failed: HarnessProof?

    struct Render: Decodable { let frames, assertions: Int }
    struct Performance: Decodable {
        let before, after, target: Double
        let baselineWorkload, candidateWorkload: String
        let samples: Int
        let lowerIsBetter: Bool
    }
    struct Deployment: Decodable { let expected, running: String }

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= 8192, let report = try? JSONDecoder().decode(Self.self, from: data) else {
            throw CantripHomeError(400, "Expected one bounded acceptance-probe JSON report.")
        }
        return report
    }

    func validatedEvidence() throws -> Set<HarnessProof> {
        let invalid = CantripHomeError(400, "Acceptance evidence is incomplete, mismatched or below target.")
        guard failed == nil else { throw invalid }
        var evidence = Set<HarnessProof>()
        if let behavior, let boundary, behavior > 0, boundary > 0 { evidence.formUnion([.behavior, .boundary]) }
        else if behavior != nil || boundary != nil { throw invalid }
        if reproduced != nil || regression != nil {
            guard let reproduced, !reproduced.isEmpty, reproduced == regression else { throw invalid }
            evidence.formUnion([.reproduction, .regression])
        }
        if let render {
            guard render.frames > 0, render.assertions > 0 else { throw invalid }
            evidence.insert(.rendered)
        }
        if let p = performance {
            guard !p.baselineWorkload.isEmpty, p.baselineWorkload == p.candidateWorkload,
                  p.samples >= 2, p.before.isFinite, p.after.isFinite, p.target.isFinite,
                  p.lowerIsBetter ? (p.after < p.before && p.after <= p.target) : (p.after > p.before && p.after >= p.target)
            else { throw invalid }
            evidence.insert(.performance)
        }
        if let deployment {
            guard !deployment.expected.isEmpty, deployment.expected == deployment.running else { throw invalid }
            evidence.insert(.runningVersion)
        }
        guard !evidence.isEmpty else { throw invalid }
        return evidence
    }
}
