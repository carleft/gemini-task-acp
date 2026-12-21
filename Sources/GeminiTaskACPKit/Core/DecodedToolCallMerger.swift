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
        let blob = (name + " " + action).lowercased()
        if blob.contains("search") || blob.contains("google") || blob.contains("web_search") {
            return "search"
        }
        if blob.contains("fetch") || blob.contains("download") || blob.contains("http") {
            return "fetch"
        }
        if blob.contains("read") || blob.contains("list_dir") || blob.contains("list")
            || blob.contains("cat") || blob.contains("open_file")
            || blob.contains("viewing file") || blob.contains("view file") || blob.contains("view_file") {
            return "read"
        }
        if blob.contains("edit") || blob.contains("write") || blob.contains("update")
            || blob.contains("patch") || blob.contains("apply") {
            return "edit"
        }
        if blob.contains("delete") || blob.contains("remove") || blob.contains("unlink") {
            return "delete"
        }
        if blob.contains("move") || blob.contains("rename") {
            return "move"
        }
        if blob.contains("exec") || blob.contains("run") || blob.contains("shell")
            || blob.contains("command") || blob.contains("bash") || blob.contains("terminal") {
            return "execute"
        }
        return "other"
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

    static func mergeToolCalls(_ existing: [DecodedToolCall], _ incoming: [DecodedToolCall], cap: Int) -> [DecodedToolCall] {
        var acc = ToolCallMergeAccumulator(cap: cap)
        for call in existing + incoming {
            acc.ingest(call)
        }
        return acc.orderedCalls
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
                    callAliases["call:\(toolID)"] = canon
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
                        callAliases["call:\(toolID)"] = provCanon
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
                        callAliases["call:\(toolID)"] = fbCanon
                        recordConcreteOwner(execKey: execKey, canon: fbCanon)
                        return
                    }
                }
                let canon = toolID
                if allowNew {
                    callAliases["call:\(toolID)"] = canon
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
                    provisionalExec[execKey] = canon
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
                    callAliases["call:\(canon)"] = canon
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
            fallbackAliases[fb] = canon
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

        private mutating func recordProvisionalFallback(execKey: String, canon: String) {
            var list = provisionalFallbackExec[execKey, default: []]
            if !list.contains(canon) {
                list.append(canon)
            }
            provisionalFallbackExec[execKey] = list
        }

        private mutating func recordConcreteOwner(execKey: String, canon: String) {
            var owners = concreteExecOwners[execKey, default: []]
            if !owners.contains(canon) {
                owners.append(canon)
            }
            concreteExecOwners[execKey] = owners
        }
    }
}
