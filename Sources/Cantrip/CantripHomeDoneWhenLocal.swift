import Foundation

/// The last resort of a Done when check: when every cloud router failed (all at their quotas), a
/// model on the user's own server grades, with the same instructions, evidence rules and approval
/// rules. Nothing goes to a cloud service from here. Docs: cantrip-home.md "Handoffs".
extension CantripHomeDoneWhen {
    /// `defaults` keys of the server and model that grade; without them, Private Local's.
    static let localURLKey = "doneWhenLocalURL"
    static let localModelKey = "doneWhenLocalModel"
    /// A model that isn't loaded yet takes a while to answer; nothing waits on this but the card.
    static let localTimeout: TimeInterval = 120
    static let localTokens = 1_600

    /// The local grader, or why there is none. The server must be on this Mac, the local network or
    /// the tailnet (HTTPS unless on this Mac), and never Cantrip's own API, which can use the cloud.
    static func localGrader(defaults: UserDefaults = CantripPaths.defaults) throws -> (baseURL: String, model: String) {
        var baseURL = defaults.string(forKey: localURLKey) ?? ""
        var model = defaults.string(forKey: localModelKey) ?? ""
        if baseURL.isEmpty || model.isEmpty,
           let data = defaults.data(forKey: "privateLocalConfiguration"),
           let saved = try? JSONDecoder().decode(PrivateLocalConfiguration.self, from: data) {
            model = saved.model
            baseURL = saved.baseURL.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            if saved.api == .ollama { baseURL += "/v1" }   // Ollama's OpenAI-compatible path
        }
        guard !baseURL.isEmpty, !model.isEmpty else {
            throw MessageRoutingError.unavailable("no local model is set up to check instead.")
        }
        guard PrivacyHostCheck.problem(with: baseURL) == nil else {
            throw MessageRoutingError.unavailable("its server isn't on this Mac, the local network or the tailnet over HTTPS.")
        }
        guard !PrivateLocalConfiguration.isCloudModel(model) else {
            throw MessageRoutingError.unavailable("it is a cloud model.")
        }
        return (baseURL, model)
    }

    /// The answer's shape, which small models otherwise often miss; its fields in the instructions' order.
    /// The lengths keep a full answer within `localTokens`; a quote cut short is still a quote.
    static let answerSchema = """
    {"type":"object","additionalProperties":false,\
    "required":["met","missing","issue","evidence","approval","needsUser","waitingFor","confidence"],\
    "properties":{"met":{"type":"boolean"},"missing":{"type":"string","maxLength":400},\
    "issue":{"type":"string","enum":["","missingEvidence","failedCheck"]},\
    "evidence":{"type":"array","maxItems":12,"items":{"type":"string","maxLength":\(quoteLimit)}},\
    "approval":{"type":"string"},"needsUser":{"type":"boolean"},\
    "waitingFor":{"type":"string","enum":["","install","schedule","user"]},"confidence":{"type":"number"}}}
    """

    /// `cloud`'s verdict, or the local model's when `cloud` failed. When both fail the error names every one.
    static func gradedLocallyIfNeeded(
        _ input: String, provider: MessageRouter.Provider, parse: (String) throws -> Verdict,
        cloud: () async throws -> Verdict
    ) async throws -> Verdict {
        do { return try await cloud() } catch is CancellationError { throw CancellationError() } catch {
            var failures = ["\(provider.label): \(error.localizedDescription)"]
            if case MessageRoutingError.allFailed(let each) = error { failures = each }
            do {
                let local = try localGrader()
                Log.write("home: every cloud router failed a Done when check; asking the local model \(local.model)")
                func ask(_ schema: String?) async throws -> String {
                    try await MessageRouter.localCompletion(
                        input, instructions: instructions, baseURL: local.baseURL, model: local.model, key: "",
                        timeout: localTimeout, maxTokens: localTokens, direct: schema != nil, schema: schema)
                }
                let answer: String
                // A server that doesn't take a schema is asked plainly.
                do { answer = try await ask(answerSchema) } catch MessageRoutingError.http(400) { answer = try await ask(nil) }
                var verdict = try parse(MessageRouter.jsonAnswer(answer)).strict
                verdict.gradedBy = local.model
                return verdict
            } catch is CancellationError { throw CancellationError() } catch {
                failures.append("Local model: \(error.localizedDescription)")
                throw MessageRoutingError.allFailed(failures)
            }
        }
    }

    /// `note` for the card and the history, saying first when a local model graded.
    static func note(_ note: String?, gradedBy model: String?) -> String? {
        guard let model else { return note }
        let lead = "Graded by the local model \(model.prefix(60)) because every cloud router failed."
        return note.map { "\(lead) \($0)" } ?? lead
    }
}

extension CantripHomeDoneWhen.Verdict {
    /// Small models often name missing proof and a reason to wait at once. The missing proof
    /// counts: the handoff is not met, rather than waiting or left unchecked.
    var strict: Self {
        guard !met, issue != nil, needsUser || waitingFor != nil else { return self }
        return Self(met: false, missing: missing, confidence: confidence, issue: issue, evidence: evidence, approval: approval)
    }
}
