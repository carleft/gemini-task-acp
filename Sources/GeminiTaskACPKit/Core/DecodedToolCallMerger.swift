import Foundation

extension DecodedMediaSupport {
    static func toolCallFallbackSeed(for call: DecodedToolCall) -> String {
        let permNS = call.permissionNamespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let permName = call.permissionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let urls = call.sourceURLs.joined(separator: "\u{1e}")
        return [
            call.name, call.summary, call.explanation, call.action, call.phaseId,
            String(call.toolCallType), permNS, permName, urls,
        ].joined(separator: "\u{1f}")
    }

    static func toolCallFallbackKey(for call: DecodedToolCall) -> String {
        "fb:\(sha256Hex16(Data(toolCallFallbackSeed(for: call).utf8)))"
    }

    static func toolCallFallbackID(for call: DecodedToolCall) -> String {
        "fallback:\(sha256Hex16(Data(toolCallFallbackSeed(for: call).utf8)))"
    }

    enum SharedExecResolution: Equatable {
        case dropStub
        case fallback(disambiguator: String)
    }

    /// Stable seed for empty-`f10` calls sharing `f9`, excluding volatile fields like
    /// `explanation`, `summary`, and `sourceURLs` unless explicitly disambiguating a same-name sibling.
    static func sharedExecFallbackSeed(for call: DecodedToolCall, disambiguator: String = "") -> String {
        let execution = call.toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = call.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let permNS = call.permissionNamespace?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let permName = call.permissionName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let typeStr = call.toolCallType == 0 ? "" : String(call.toolCallType)
        let disamb = sanitizedDisplayLine(disambiguator) ?? ""
        if name.isEmpty && permNS.isEmpty && permName.isEmpty && call.toolCallType == 0 {
            let action = sanitizedDisplayLine(call.action) ?? ""
            let fallbackText = !action.isEmpty
                ? action
                : (sanitizedDisplayLine(call.explanation) ?? sanitizedDisplayLine(call.summary) ?? "")
            return [execution, fallbackText, disamb].joined(separator: "\u{1f}")
        }
        return [execution, name, permNS, permName, typeStr, disamb].joined(separator: "\u{1f}")
    }

    static func sharedExecFallbackID(for call: DecodedToolCall, disambiguator: String = "") -> String {
        "fallback:\(sha256Hex16(Data(sharedExecFallbackSeed(for: call, disambiguator: disambiguator).utf8)))"
    }

    /// Classifies an empty-`f10` tool call sharing `f9` with existing owner(s) as either an
    /// ambiguous/bare duplicate stub (drop) or a distinct call routed to a stable `fallback:` ID.
    static func resolveSharedExecEmptyCall(
        _ call: DecodedToolCall,
        existingOwners: [DecodedToolCall]
    ) -> SharedExecResolution {
        let name = call.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let explanation = sanitizedDisplayLine(call.explanation) ?? ""
        let summary = sanitizedDisplayLine(call.summary) ?? ""
        let action = sanitizedDisplayLine(call.action) ?? ""
        if name.isEmpty && explanation.isEmpty && summary.isEmpty && action.isEmpty {
            return .dropStub
        }
        let matchesOwnerText = existingOwners.contains { owner in
            let ownerExplanation = sanitizedDisplayLine(owner.explanation) ?? ""
            let ownerSummary = sanitizedDisplayLine(owner.summary) ?? ""
            return (!explanation.isEmpty && ownerExplanation == explanation)
                || (!summary.isEmpty && ownerSummary == summary)
        }
        if !name.isEmpty, existingOwners.contains(where: { owner in
            let ownerName = owner.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return !ownerName.isEmpty && ownerName.caseInsensitiveCompare(name) == .orderedSame
        }) {
            if (explanation.isEmpty && summary.isEmpty) || matchesOwnerText {
                return .dropStub
            }
            let disambiguator = !explanation.isEmpty ? explanation : summary
            return .fallback(disambiguator: disambiguator)
        }
        if name.isEmpty && matchesOwnerText {
            return .dropStub
        }
        return .fallback(disambiguator: "")
    }

    static func isAmbiguousSharedExecStub(
        _ call: DecodedToolCall,
        existingOwners: [DecodedToolCall]
    ) -> Bool {
        resolveSharedExecEmptyCall(call, existingOwners: existingOwners) == .dropStub
    }

    static func compatibleToolCallNames(_ left: String, _ right: String) -> Bool {
        let a = left.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = right.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.isEmpty || b.isEmpty { return true }
        return a.caseInsensitiveCompare(b) == .orderedSame
    }

    static func inferACPKind(name: String, action: String) -> String {
        let nameL = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let actionL = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nameTokens = tokens(nameL)

        if toolNameImpliesDelete(nameL) || nameTokens.contains("rm") {
            return "delete"
        }
        if nameTokens.contains("edit") || nameTokens.contains("write") || nameTokens.contains("patch")
            || nameTokens.contains("apply") || nameTokens.contains("update") {
            return "edit"
        }
        if isReadToolName(nameL) || (nameL.contains("viewing") && nameL.contains("file")) {
            return "read"
        }
        if nameTokens.contains(where: { $0.hasPrefix("search") }) || nameTokens.contains("google")
            || nameL.contains("web_search") {
            return "search"
        }
        if nameTokens.contains("fetch") || nameTokens.contains("download") || nameTokens.contains("http") {
            return "fetch"
        }
        if nameTokens.contains("move") || nameTokens.contains("rename") {
            return "move"
        }
        if nameTokens.contains("exec") || nameTokens.contains("run") || nameTokens.contains("shell")
            || nameTokens.contains("command") || nameTokens.contains("bash") || nameTokens.contains("terminal") {
            return "execute"
        }

        if actionL.hasPrefix("reading ") || actionL == "reading" {
            return "read"
        }
        if actionL.hasPrefix("editing ") || actionL == "editing" {
            return "edit"
        }
        if actionL.contains("viewing file") || actionL.contains("view file") || actionL.contains("view_file") {
            return "read"
        }
        if nameTokens.isEmpty || inconclusiveToolName(nameTokens) {
            if wordBoundaryMatch(actionL, "search") || wordBoundaryMatch(actionL, "google")
                || actionL.localizedCaseInsensitiveContains("google search") {
                return "search"
            }
            if wordBoundaryMatch(actionL, "delete") || wordBoundaryMatch(actionL, "remove")
                || wordBoundaryMatch(actionL, "unlink") || wordBoundaryMatch(actionL, "rm") {
                return "delete"
            }
            if wordBoundaryMatch(actionL, "search") || wordBoundaryMatch(actionL, "google") {
                return "search"
            }
            if wordBoundaryMatch(actionL, "fetch") || wordBoundaryMatch(actionL, "download") {
                return "fetch"
            }
            if wordBoundaryMatch(actionL, "read") || wordBoundaryMatch(actionL, "list")
                || wordBoundaryMatch(actionL, "cat") {
                return "read"
            }
            if wordBoundaryMatch(actionL, "edit") || wordBoundaryMatch(actionL, "write")
                || wordBoundaryMatch(actionL, "patch") {
                return "edit"
            }
        }
        return "other"
    }

    private static func isReadToolName(_ nameL: String) -> Bool {
        if nameL.contains("list_dir") || nameL.contains("listdir") { return true }
        if nameL.contains("open_file") || nameL.contains("openfile") { return true }
        let parts = tokens(nameL)
        if parts.contains("read") { return true }
        if parts.contains("list"), parts.contains("dir") { return true }
        if parts.contains("open"), parts.contains("file") { return true }
        if parts.contains("view"), parts.contains("file") { return true }
        return false
    }

    private static func inconclusiveToolName(_ tokens: [String]) -> Bool {
        tokens.isEmpty || (tokens.count == 1 && ["tool", "function", "call"].contains(tokens[0]))
    }

    private static func tokens(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for ch in text {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                parts.append(current)
                current = ""
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    private static func containsToken(_ text: String, _ token: String) -> Bool {
        tokens(text).contains(token)
    }

    private static func toolNameImpliesDelete(_ name: String) -> Bool {
        let parts = tokens(name)
        return parts.contains("delete") || parts.contains("remove") || parts.contains("unlink") || parts.contains("rm")
    }

    private static func wordBoundaryMatch(_ text: String, _ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        return tokens(text).contains(token)
    }

    static func mergeUnique(_ left: [String], _ right: [String]) -> [String] {
        var seen: Set<String> = []
        var merged: [String] = []
        for item in left + right {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            merged.append(trimmed)
        }
        return merged
    }

    struct ToolCallMergeResult: Equatable {
        var calls: [DecodedToolCall]
        var truncated: Bool
    }

    static func mergeToolCalls(_ existing: [DecodedToolCall], _ incoming: [DecodedToolCall], cap: Int) -> [DecodedToolCall] {
        mergeToolCallsDetailed(existing, incoming, cap: cap).calls
    }

    static func mergeToolCallsDetailed(
        _ existing: [DecodedToolCall],
        _ incoming: [DecodedToolCall],
        cap: Int
    ) -> ToolCallMergeResult {
        var acc = ToolCallMergeAccumulator(cap: cap)
        for call in existing + incoming {
            acc.ingest(call)
        }
        return ToolCallMergeResult(calls: acc.orderedCalls, truncated: acc.truncated)
    }

    /// Merge tool calls without aliasing distinct `tool_call_id`s on a shared `tool_execution_id`.
    struct ToolCallMergeAccumulator {
        var order: [String] = []
        var byID: [String: DecodedToolCall] = [:]
        var callAliases: [String: String] = [:]
        var provisionalExec: [String: String] = [:]
        var provisionalFallbackExec: [String: [String]] = [:]
        var concreteExecOwners: [String: [String]] = [:]
        var fallbackAliases: [String: String] = [:]
        let cap: Int
        /// True only when a new identity was dropped because `order.count` reached `cap`.
        /// Merges into tracked entries and `.dropStub` discards never set this.
        private(set) var truncated = false

        var orderedCalls: [DecodedToolCall] {
            order.compactMap { byID[$0] }
        }

        mutating func ingest(_ call: DecodedToolCall, allowNew: Bool = true) {
            let toolID = call.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines)
            let execution = call.toolExecutionId.trimmingCharacters(in: .whitespacesAndNewlines)
            let execKey = execution.isEmpty ? nil : "exec:\(execution)"

            if !toolID.isEmpty {
                if let canon = callAliases["call:\(toolID)"] {
                    mergeInto(canon, call, preserveFallbackID: canon.hasPrefix("fallback:"))
                    return
                }
                if toolID.hasPrefix("fallback:") {
                    guard allowNew else { return }
                    let canon = toolID
                    recordCallAlias("call:\(toolID)", canon: canon)
                    if let execKey {
                        recordProvisionalFallback(execKey: execKey, canon: canon)
                    }
                    upsert(canon, call, rewriteToolCallID: true, allowNew: allowNew)
                    return
                }
                if let execKey {
                    if let provCanon = provisionalExec[execKey],
                       let existing = byID[provCanon],
                       existing.toolCallId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name) {
                        mergeInto(provCanon, call)
                        recordCallAlias("call:\(toolID)", canon: provCanon)
                        provisionalExec.removeValue(forKey: execKey)
                        recordConcreteOwner(execKey: execKey, canon: provCanon)
                        return
                    }
                    if var fbList = provisionalFallbackExec[execKey],
                       let matchIndex = fbList.firstIndex(where: { fbCanon in
                           guard let existing = byID[fbCanon] else { return false }
                           return DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name)
                       }) {
                        let fbCanon = fbList.remove(at: matchIndex)
                        if fbList.isEmpty {
                            provisionalFallbackExec.removeValue(forKey: execKey)
                        } else {
                            provisionalFallbackExec[execKey] = fbList
                        }
                        mergeInto(fbCanon, call, preserveFallbackID: true)
                        recordCallAlias("call:\(toolID)", canon: fbCanon)
                        recordConcreteOwner(execKey: execKey, canon: fbCanon)
                        return
                    }
                }
                let canon = toolID
                if allowNew {
                    recordCallAlias("call:\(toolID)", canon: canon)
                    if let execKey {
                        recordConcreteOwner(execKey: execKey, canon: canon)
                    }
                }
                upsert(canon, call, rewriteToolCallID: false, allowNew: allowNew)
                return
            }

            if let execKey {
                if let provCanon = provisionalExec[execKey],
                   let existing = byID[provCanon],
                   DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name) {
                    mergeInto(provCanon, call)
                    return
                }
                let owners = concreteExecOwners[execKey] ?? []
                if owners.count == 1,
                   let owner = owners.first,
                   let existing = byID[owner],
                   DecodedMediaSupport.compatibleToolCallNames(existing.name, call.name) {
                    mergeInto(owner, call, preserveFallbackID: owner.hasPrefix("fallback:"))
                    return
                }
                if owners.isEmpty,
                   provisionalExec[execKey] == nil,
                   (provisionalFallbackExec[execKey]?.isEmpty ?? true),
                   byID[execution] == nil {
                    guard allowNew else { return }
                    let canon = execution
                    guard recordProvisionalExec(execKey: execKey, canon: canon) else { return }
                    upsert(canon, call, rewriteToolCallID: false, allowNew: allowNew)
                    return
                }
                let existingOwners: [DecodedToolCall]
                if !owners.isEmpty {
                    existingOwners = owners.compactMap { byID[$0] }
                } else if let provCanon = provisionalExec[execKey], let provCall = byID[provCanon] {
                    existingOwners = [provCall]
                } else if let execCall = byID[execution] {
                    existingOwners = [execCall]
                } else {
                    existingOwners = []
                }
                switch DecodedMediaSupport.resolveSharedExecEmptyCall(call, existingOwners: existingOwners) {
                case .dropStub:
                    return
                case .fallback(let disambiguator):
                    guard allowNew else { return }
                    let canon = DecodedMediaSupport.sharedExecFallbackID(for: call, disambiguator: disambiguator)
                    recordCallAlias("call:\(canon)", canon: canon)
                    if !(concreteExecOwners[execKey]?.contains(canon) ?? false) {
                        recordProvisionalFallback(execKey: execKey, canon: canon)
                    }
                    upsert(canon, call, rewriteToolCallID: true, allowNew: allowNew)
                    return
                }
            }

            let fb = DecodedMediaSupport.toolCallFallbackKey(for: call)
            if let canon = fallbackAliases[fb] {
                mergeInto(canon, call)
                return
            }
            guard allowNew else { return }
            let canon = call.stableID
            guard recordFallbackAlias(fb, canon: canon) else { return }
            upsert(canon, call, rewriteToolCallID: false, allowNew: allowNew)
        }

        private mutating func mergeInto(_ canon: String, _ call: DecodedToolCall, preserveFallbackID: Bool = false) {
            guard let existing = byID[canon] else { return }
            var merged = existing.merging(call)
            if preserveFallbackID {
                merged.toolCallId = canon
            }
            byID[canon] = merged
        }

        private mutating func upsert(
            _ canon: String,
            _ call: DecodedToolCall,
            rewriteToolCallID: Bool,
            allowNew: Bool = true
        ) {
            if let existing = byID[canon] {
                var merged = existing.merging(call)
                if rewriteToolCallID {
                    merged.toolCallId = canon
                }
                byID[canon] = merged
            } else if allowNew {
                if order.count < cap {
                    order.append(canon)
                    var stored = call
                    if rewriteToolCallID {
                        stored.toolCallId = canon
                    }
                    byID[canon] = stored
                } else {
                    truncated = true
                }
            }
        }

        private mutating func recordCallAlias(_ key: String, canon: String) {
            if callAliases[key] != nil {
                callAliases[key] = canon
                return
            }
            if callAliases.count >= cap {
                truncated = true
                return
            }
            callAliases[key] = canon
        }

        private mutating func recordProvisionalFallback(execKey: String, canon: String) {
            var list = provisionalFallbackExec[execKey, default: []]
            if list.contains(canon) {
                return
            }
            if list.count >= cap {
                truncated = true
                return
            }
            list.append(canon)
            provisionalFallbackExec[execKey] = list
        }

        private mutating func recordConcreteOwner(execKey: String, canon: String) {
            var owners = concreteExecOwners[execKey, default: []]
            if owners.contains(canon) {
                return
            }
            if owners.count >= cap {
                truncated = true
                return
            }
            owners.append(canon)
            concreteExecOwners[execKey] = owners
        }

        private mutating func recordProvisionalExec(execKey: String, canon: String) -> Bool {
            if provisionalExec[execKey] != nil {
                provisionalExec[execKey] = canon
                return true
            }
            if provisionalExec.count >= cap {
                truncated = true
                return false
            }
            provisionalExec[execKey] = canon
            return true
        }

        private mutating func recordFallbackAlias(_ key: String, canon: String) -> Bool {
            if fallbackAliases[key] != nil {
                fallbackAliases[key] = canon
                return true
            }
            if fallbackAliases.count >= cap {
                truncated = true
                return false
            }
            fallbackAliases[key] = canon
            return true
        }
    }
}
