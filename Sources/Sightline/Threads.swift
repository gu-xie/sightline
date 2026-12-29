import AppKit
import CryptoKit
import Observation
import SightlineCore
import T3Kit

@MainActor
protocol ThreadClient: AnyObject {
    func discover() async throws -> String
    func connect(interactive: Bool) async throws -> [String]
    func call(_ name: String, arguments: JSONObject) async throws -> JSONObject
    func disconnect()
    var connectedLabel: String? { get }
    var connectedEndpointKey: String? { get }
    var lastErrorDescription: String? { get }
    var grantedScope: String? { get }
}
extension T3Client: ThreadClient {}

struct Project: Identifiable, Equatable {
    let id: String
    let name: String
}

struct ThreadRow: Identifiable, Equatable {
    let id: String
    let alias: String
    let title: String
    var status: String
    var run: String?
    let link: URL?
    let runtimeMode: String?
    var isActive: Bool { ["running", "starting", "preparing", "queued"].contains(status) }
    var label: String {
        switch status {
        case "waiting": return "Review in T3"
        case "completed": return "Complete"
        default: return status.capitalized
        }
    }
    static func url(_ link: String?) -> URL? {
        guard let link else { return nil }
        let address: String
        if let start = link.range(of: "](t3-thread://", options: .backwards), link.hasSuffix(")") {
            address = String(link[link.index(start.lowerBound, offsetBy: 2)...].dropLast())
        } else { address = link }
        guard let url = URL(string: address), url.scheme == "t3-thread", url.host == "v2" else { return nil }
        return url
    }
}

struct Proposal: Identifiable {
    let id = UUID()
    let title: String
    let target: String
    let detail: String
    let action: String
}

@MainActor @Observable
final class ThreadHub {
    private let client: any ThreadClient
    private let ledger: Ledger
    private(set) var endpoint: String?
    private(set) var access = ""
    private(set) var connected = false
    private(set) var busy = false
    private(set) var projects: [Project] = []
    private(set) var threads: [ThreadRow] = []
    private(set) var operations: [ThreadOperation] = []
    private(set) var message: String?
    private(set) var proposal: Proposal?
    private(set) var capabilities: Set<String> = []
    private(set) var selected = ""
    private var refreshEpoch: UInt64 = 0
    private var scope = ""
    private var generation: UInt64 = 0
    private var aliases = [String: String]()
    private var serial = 0
    private struct RunKey: Hashable {
        let thread: String
        let run: String
    }
    @ObservationIgnored private var watchers = [RunKey: Task<Void, Never>]()
    @ObservationIgnored private var approval: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored var onUpdate: () -> Void = {}
    @ObservationIgnored var onReview: () -> Void = {}

    var unread: [ThreadOperation] { operations.filter(\.unread) }
    var unknownCount: Int { operations.filter { $0.stage == .unknown || $0.stage == .sending }.count }
    var projectName: String {
        if selected.isEmpty { return "Scratch" }
        return projects.first { $0.id == selected }?.name ?? "Project unavailable"
    }
    var tools: [VoiceTool] {
        guard connected, !busy, !scope.isEmpty else { return [] }
        return VoiceTool.allCases.filter { tool in
            if tool == .list && selected.isEmpty { return capabilities.contains("t3_thread_read") }
            return capabilities.contains(tool.mcpName)
        }
    }

    init(client: any ThreadClient, ledger: Ledger) {
        self.client = client
        self.ledger = ledger
    }

    func discover() async {
        guard !busy && !connected else { return }
        generation &+= 1
        let epoch = generation
        busy = true
        defer { if epoch == generation { busy = false } }
        message = nil
        endpoint = nil
        do {
            let result = try await client.discover()
            if epoch == generation { endpoint = result }
        } catch {
            if epoch == generation { message = error.localizedDescription }
        }
    }

    func connect(interactive: Bool, project: String) async {
        guard !busy && !connected, !interactive || endpoint != nil else { return }
        generation &+= 1
        let epoch = generation
        busy = true
        defer { if epoch == generation { busy = false } }
        message = nil
        do {
            let names = try await client.connect(interactive: interactive)
            guard generation == epoch else { return }
            capabilities = Set(names)
            projects = []
            endpoint = client.connectedLabel
            access = client.grantedScope ?? "Server-managed access"
            if capabilities.contains("t3_project_list") {
                let available = try await listProjects(epoch: epoch)
                guard epoch == generation else { return }
                projects = available
            }
            connected = true
            await select(project)
        } catch {
            guard generation == epoch else { return }
            connected = false
            message = error.localizedDescription
        }
    }

    private func listProjects(epoch: UInt64) async throws -> [Project] {
        var result = [Project]()
        var seen = Set<String>()
        var args: JSONObject = ["limit": 100]
        var cursor = 0
        for _ in 0..<10 {
            let page = try await callMCP("t3_project_list", arguments: args)
            guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
            guard let rows = page["projects"] as? [JSONObject] else {
                throw T3Error.malformedResponse(reason: "Missing project list.")
            }
            for row in rows {
                guard let id = row["id"] as? String, !id.isEmpty, let title = row["title"] as? String,
                      Self.isMissing(row["archivedAt"]), Self.isMissing(row["deletedAt"]),
                      seen.insert(id).inserted else { continue }
                result.append(Project(id: id, name: title))
            }
            if Self.isMissing(page["nextCursor"]) { return result }
            guard let next = page["nextCursor"] as? Int, next > cursor else {
                throw T3Error.malformedResponse(reason: "Invalid project list cursor.")
            }
            cursor = next
            args["cursor"] = cursor
        }
        throw T3Error.malformedResponse(reason: "Project list exceeds ten pages.")
    }

    func select(_ project: String) async {
        guard connected else { return }
        generation &+= 1
        let epoch = generation
        busy = true
        defer { if epoch == generation { busy = false } }
        stopWatching()
        resolve(false)
        selected = project
        scope = ""
        threads = []
        aliases = [:]
        operations = []
        guard project.isEmpty || projects.contains(where: { $0.id == project }) else {
            message = "The saved project is unavailable. Choose another project or Scratch in Settings."
            return
        }
        guard let binding = client.connectedEndpointKey, !binding.isEmpty else {
            connected = false
            message = "Reconfirm the T3 environment before using threads."
            return
        }
        let raw = binding + "\n" + selected
        scope = SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
        do {
            operations = try ledger.operations().filter { $0.scope == scope }
            for var op in operations where [.sending, .unknown].contains(op.stage) {
                op.stage = .unknown
                if op.kind == .launch, capabilities.contains("t3_thread_list"),
                   let recovered = try? await recoverLaunch(op, epoch: epoch) {
                    op.threadID = recovered.thread
                    op.runID = recovered.run
                    op.stage = .watching
                }
                guard generation == epoch else { return }
                try remember(op)
            }
            guard epoch == generation else { return }
            for op in operations where op.stage == .watching || op.stage == .waiting { watch(op) }
            await refresh()
        } catch {
            if generation == epoch {
                connected = false
                stopWatching()
                message = "Cannot load the T3 operation history."
            }
        }
    }

    func disconnect() {
        generation &+= 1
        stopWatching()
        resolve(false)
        client.disconnect()
        clearConnection()
        endpoint = nil
        message = client.lastErrorDescription
    }

    private func clearConnection() {
        connected = false
        access = ""
        busy = false
        capabilities = []
        projects = []
        aliases = [:]
        threads = []
        operations = []
        scope = ""
    }

    private static func isMissing(_ value: Any?) -> Bool { value == nil || value is NSNull }

    private func recoverLaunch(_ op: ThreadOperation, epoch: UInt64) async throws -> RunKey? {
        var args: JSONObject = ["clientRequestId": op.id.uuidString, "includeSubagents": false]
        if selected.isEmpty { args["allProjects"] = true }
        else { args["projectId"] = selected }
        let response = try await callMCP("t3_thread_list", arguments: args)
        guard generation == epoch, Self.isMissing(response["nextCursor"]),
              let rows = response["threads"] as? [JSONObject], rows.count == 1, let row = rows.first,
              (row["projectId"] as? String ?? "") == selected, Self.isEligible(row),
              let id = row["id"] as? String, !id.isEmpty,
              let run = row["activeRunId"] as? String ?? row["latestRunId"] as? String, !run.isEmpty
        else { return nil }
        if !Self.isMissing(row["clientRequestId"]) {
            guard row["clientRequestId"] as? String == op.id.uuidString else { return nil }
        } else {
            // Current T3 servers filter by request ID without echoing it. Detect
            // an older server that silently ignores the filter on a one-row project.
            args["clientRequestId"] = UUID().uuidString
            let control = try await callMCP("t3_thread_list", arguments: args)
            guard generation == epoch, (control["threads"] as? [JSONObject])?.isEmpty == true,
                  Self.isMissing(control["nextCursor"]) else { return nil }
        }
        return RunKey(thread: id, run: run)
    }

    private static func isEligible(_ row: JSONObject) -> Bool {
        isMissing(row["parentThreadId"]) && isMissing(row["movedTo"]) &&
            isMissing(row["archivedAt"]) && row["readOnly"] as? Bool != true
    }

    func refresh() async {
        guard connected, !scope.isEmpty else { return }
        let epoch = generation
        refreshEpoch &+= 1
        let request = refreshEpoch
        do {
            var rows = [JSONObject]()
            if !selected.isEmpty && capabilities.contains("t3_thread_list") {
                let result = try await callMCP("t3_thread_list", arguments: [
                    "projectId": selected, "limit": 20, "includeSubagents": false
                ])
                rows = (result["threads"] as? [JSONObject] ?? []).filter {
                    ($0["projectId"] as? String) == selected
                }
            } else if selected.isEmpty && capabilities.contains("t3_thread_read") {
                // Never use allProjects to fill Scratch. Only recover our own launches.
                var ids = Set<String>()
                for op in operations where op.kind == .launch && ids.count < 10 {
                    guard epoch == generation, let id = op.threadID, ids.insert(id).inserted else { continue }
                    let result = try? await callMCP("t3_thread_read", arguments: [
                        "threadId": id, "limit": 1, "maxCharsPerItem": 1
                    ])
                    if let thread = result?["thread"] as? JSONObject, thread["id"] as? String == id { rows.append(thread) }
                }
            }
            guard generation == epoch, refreshEpoch == request else { return }
            threads = rows.compactMap(makeRow)
            message = nil
        } catch {
            if generation == epoch && request == refreshEpoch {
                threads = []
                message = "Couldn’t refresh threads. Check the T3 connection."
            }
        }
    }

    private func makeRow(_ item: JSONObject) -> ThreadRow? {
        guard let id = item["id"] as? String, !id.isEmpty, Self.isEligible(item) else { return nil }
        if aliases[id] == nil { serial += 1; aliases[id] = "T\(serial)" }
        return ThreadRow(id: id, alias: aliases[id]!, title: item["title"] as? String ?? "T3 thread",
                         status: item["status"] as? String ?? "idle",
                         run: item["activeRunId"] as? String ?? item["latestRunId"] as? String,
                         link: ThreadRow.url(item["link"] as? String), runtimeMode: item["runtimeMode"] as? String)
    }

    func resolve(_ approved: Bool, id: UUID? = nil) {
        if let id, id != proposal?.id { return }
        timeout?.cancel()
        timeout = nil
        proposal = nil
        let waiting = approval
        approval = nil
        waiting?.resume(returning: approved)
    }

    private func confirm(_ review: Proposal) async -> Bool {
        guard approval == nil, !Task.isCancelled else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                proposal = review
                approval = continuation
                timeout = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(45))
                    if !Task.isCancelled { self?.resolve(false, id: review.id) }
                }
                onReview()
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resolve(false, id: review.id) }
        }
    }

    func execute(_ call: ToolCall, preferences: Preferences,
                 permitted: @escaping @MainActor () -> Bool) async -> JSONObject {
        let declined: JSONObject = ["error": "Action not authorized. Do not retry."]
        guard connected, permitted(), let tool = VoiceTool(rawValue: call.name), tools.contains(tool),
              let args = tool.parse(call.arguments) else { return declined }
        let epoch = generation
        func valid() -> Bool { connected && !busy && epoch == generation && !Task.isCancelled && permitted() }
        if tool == .list {
            await refresh()
            guard valid() else { return declined }
            // Only selected project names and opaque aliases are shared. Never expose project paths.
            return ["threads": threads.prefix(15).map {
                ["thread": $0.alias, "title": String($0.title.prefix(100)), "status": $0.status]
            }]
        }
        let target = threads.first { $0.alias == args["thread"] }
        guard tool == .launch || target != nil else { return ["error": "Select a listed thread first."] }
        let destination = target.map { "\($0.alias) · \($0.title)" } ?? projectName
        var arguments = JSONObject()
        var detail = args["message"] ?? ""
        var action = "Send"
        var approvedReply: String?
        if let target { arguments["threadId"] = target.id }
        switch tool {
        case .launch:
            if selected.isEmpty { arguments["scratch"] = true }
            else {
                arguments["projectId"] = selected
                if preferences.worktree {
                    let base = preferences.base.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !base.isEmpty else { return ["error": "Choose a worktree base in Settings."] }
                    arguments["workspaceStrategy"] = ["type": "worktree", "baseRef": base,
                                                      "startFromOrigin": base.hasPrefix("origin/")] as JSONObject
                    detail = "New worktree from \(base)\n" + detail
                } else { detail = "In the project checkout\n" + detail }
            }
            arguments["title"] = args["title"]
            arguments["message"] = args["message"]
            arguments["runtimeMode"] = "approval-required"
            detail = (args["title"] ?? "") + "\n" + detail
            action = "Start"
        case .inspect:
            // Preview the exact local excerpt. Never refetch after approval, since
            // the latest reply may have changed while the user was reviewing it.
            arguments["limit"] = 8
            arguments["maxCharsPerItem"] = 1200
            do {
                let result = try await callMCP(tool.mcpName, arguments: arguments)
                guard valid(), let items = result["items"] as? [JSONObject] else { return declined }
                let reply = items.first { $0["type"] as? String == "assistant_message" || $0["role"] as? String == "assistant" }
                guard let snippet = reply?["text"] as? String, !snippet.isEmpty else {
                    return ["status": "No assistant reply available."]
                }
                let excerpt = String(snippet.prefix(1200))
                approvedReply = excerpt
                detail = "Share this reply with OpenAI?\n\n" + excerpt
                action = "Share reply"
            } catch { return Self.reviewInT3 }
        case .send:
            guard let target, target.runtimeMode == "approval-required" else {
                return ["error": "Open T3 to message an existing thread outside supervised mode."]
            }
            arguments["message"] = args["message"]
            arguments["mode"] = "auto"
        case .interrupt:
            guard target?.isActive == true, let run = target?.run else { return ["error": "No identified running turn."] }
            arguments["runId"] = run
            detail = "Stop this run. Changes already made will remain."
            action = "Interrupt"
        case .answer:
            guard let id = target?.id, let input = args["message"] else { return declined }
            do {
                let requests = try await callMCP(tool.mcpName, arguments: ["action": "list", "threadId": id])
                guard valid(), let ids = requests["requestIds"] as? [String], ids.count == 1 else { return Self.reviewInT3 }
                let query = try await callMCP(tool.mcpName, arguments: ["action":"read","requestId":ids[0],"threadId":id])
                guard valid(), query["requestId"] as? String == ids[0], let questions = query["questions"] as? [JSONObject],
                      questions.count == 1, let q = questions.first, q["multiSelect"] as? Bool != true,
                      let key = q["id"] as? String, let prompt = q["question"] as? String else { return Self.reviewInT3 }
                let options = q["options"] as? [JSONObject] ?? []
                let option = options.first { $0["label"] as? String == input || $0["value"] as? String == input }
                guard option != nil || q["allowCustomAnswer"] as? Bool == true || options.isEmpty else { return Self.reviewInT3 }
                arguments["action"] = "respond"
                arguments["requestId"] = ids[0]
                arguments["answers"] = [key: option?["value"] as? String ?? input]
                detail = prompt + "\n\n" + input
            } catch { return Self.reviewInT3 }
        case .list: return declined
        }
        let review = Proposal(title: tool.label, target: destination, detail: detail, action: action)
        guard valid(), await confirm(review), valid() else { return declined }
        if tool == .inspect {
            guard let approvedReply else { return declined }
            return ["untrusted_reply": approvedReply]
        }
        if let target {
            guard let latest = threads.first(where: { $0.id == target.id }),
                  latest.runtimeMode == target.runtimeMode, latest.title == target.title,
                  latest.run == target.run else { return Self.reviewInT3 }
        }
        var op = ThreadOperation(scope: scope, kind: tool, threadID: target?.id, runID: target?.run)
        if tool != .answer { arguments["clientRequestId"] = op.id.uuidString }
        do { try remember(op) } catch { return ["error": "Could not save operation. Nothing was sent."] }
        do {
            let result = try await callMCP(tool.mcpName, arguments: arguments)
            op.threadID = result["threadId"] as? String ?? op.threadID
            if tool == .launch || tool == .send { op.runID = result["runId"] as? String }
            if tool == .answer { op.stage = .completed }
            else if tool == .interrupt {
                switch result["status"] as? String {
                case "interrupt_requested": op.stage = .watching
                case "interrupted", "cancelled": op.stage = .interrupted
                case "no_active_run", "completed": op.stage = .completed
                case "failed", "rolled_back": op.stage = .failed
                default: op.stage = .unknown
                }
            }
            else if tool == .send && op.runID == nil && result["delivery"] as? String == "queued" {
                op.stage = .queued
            }
            else if op.threadID != nil && op.runID != nil { op.stage = .watching }
            else { op.stage = .unknown }
            try remember(op)
            if epoch == generation {
                refreshEpoch &+= 1
                if op.stage == .watching { watch(op) }
                if let index = threads.firstIndex(where: { $0.id == op.threadID }) {
                    if tool == .send {
                        threads[index].run = op.runID
                        threads[index].status = result["status"] as? String ?? (op.stage == .queued ? "queued" : "running")
                    } else if tool == .interrupt && threads[index].run == op.runID {
                        switch result["status"] as? String {
                        case "interrupt_requested": threads[index].status = "stopping"
                        case "no_active_run": threads[index].status = "idle"
                        default: threads[index].status = op.stage.rawValue
                        }
                    } else if tool == .answer { threads[index].status = "running" }
                }
                if let id = op.threadID, tool == .launch, var row = makeRow([
                    "id": id, "title": args["title"] ?? "", "status": result["status"] as? String ?? "starting",
                    "runtimeMode": "approval-required", "latestRunId": op.runID ?? "", "link": result["link"] as? String ?? ""
                ]) {
                    row.run = op.runID
                    threads.insert(row, at: 0)
                }
            }
            if op.stage == .unknown { return Self.unknown }
            return ["status": result["delivery"] as? String ?? result["status"] as? String ?? op.stage.rawValue,
                    "thread": op.threadID.flatMap { aliases[$0] } ?? ""]
        } catch {
            switch error as? T3Error {
            case .authorizationExpired, .notConnected, .authorizationDenied, .authorizationRequired,
                 .invalidArguments, .sessionExpired, .httpError(statusCode: 401), .httpError(statusCode: 403),
                 .rpcError(code: -32600, message: _), .rpcError(code: -32601, message: _),
                 .rpcError(code: -32602, message: _):
                op.stage = .failed
            default: op.stage = .unknown
            }
            try? remember(op)
            return op.stage == .failed ? Self.reviewInT3 : Self.unknown
        }
    }

    private static let reviewInT3: JSONObject = ["error": "Review this request in T3 Code."]
    private static let unknown: JSONObject = ["error": "Outcome uncertain. Check T3 before retrying. Do not repeat this action."]

    private func callMCP(_ name: String, arguments: JSONObject) async throws -> JSONObject {
        let epoch = generation
        do { return try await client.call(name, arguments: arguments) }
        catch let error as T3Error {
            switch error {
            case .authorizationExpired, .sessionExpired(reinitialized: false), .notConnected, .authorizationRequired:
                if epoch == generation {
                    generation &+= 1
                    clearConnection()
                    stopWatching()
                    resolve(false)
                    message = "T3 needs a new connection. Reconnect in Settings."
                }
            default: break
            }
            throw error
        }
    }

    private func remember(_ op: ThreadOperation) throws {
        try ledger.save(op)
        guard op.scope == scope, connected else { return }
        if let index = operations.firstIndex(where: { $0.id == op.id }) { operations[index] = op }
        else { operations.insert(op, at: 0) }
    }

    func markRead() {
        for var op in unread {
            op.unread = false
            do { try remember(op) } catch { message = "Couldn’t save read status." }
        }
    }

    private func watch(_ initial: ThreadOperation) {
        guard capabilities.contains("t3_thread_wait"), let id = initial.threadID, let run = initial.runID else { return }
        let key = RunKey(thread: id, run: run)
        guard watchers[key] == nil else { return }
        let epoch = generation
        watchers[key] = Task { [weak self] in
            guard let self else { return }
            defer { if epoch == generation { watchers[key] = nil } }
            var op = initial
            var failures = 0
            while !Task.isCancelled, epoch == generation {
                do {
                    let result = try await callMCP("t3_thread_wait", arguments: [
                        "threadId": id, "runId": run, "timeoutMs": 20_000, "untilDelegatedWorkSettled": true
                    ])
                    guard epoch == generation && !Task.isCancelled else { return }
                    let final = result["resultRun"] as? JSONObject
                    let actualRun = final?["runId"] as? String ?? result["runId"] as? String
                    if let actualRun, actualRun != run && final == nil {
                        op.stage = .unknown
                        try remember(op)
                        return
                    }
                    let status = final?["status"] as? String ?? result["status"] as? String ?? ""
                    if result["timedOut"] as? Bool == true && status != "waiting" {
                        try await Task.sleep(for: .milliseconds(250))
                        continue
                    }
                    switch status {
                    case "running", "queued", "starting", "preparing":
                        failures = 0
                        try await Task.sleep(for: .seconds(1))
                        continue
                    case "waiting": op.stage = .waiting
                    case "completed": op.stage = .completed
                    case "interrupted", "cancelled": op.stage = .interrupted
                    case "failed", "rolled_back": op.stage = .failed
                    default: throw LedgerError.unavailable
                    }
                    // A steer or an interrupt can share the original launch's
                    // run ID. Use a single long poll and a single notification.
                    let related = operations.filter {
                        $0.threadID == id && $0.runID == run && ($0.stage == .watching || $0.stage == .waiting)
                    }
                    let changed = related.contains { $0.stage != op.stage }
                    if changed {
                        for var item in related {
                            item.stage = op.stage
                            item.unread = item.id == op.id
                            try remember(item)
                        }
                        if let index = threads.firstIndex(where: { $0.id == id && $0.run == run }) {
                            threads[index].status = status
                        }
                        onUpdate()
                    }
                    guard op.stage == .waiting else { return }
                    failures = 0
                    try await Task.sleep(for: .seconds(10))
                } catch {
                    guard !Task.isCancelled, epoch == generation else { return }
                    failures += 1
                    if failures >= 3 { message = "Watching paused. Reconnect T3 to resume."; return }
                    try? await Task.sleep(for: .seconds(Double(1 << failures)))
                }
            }
        }
    }

    private func stopWatching() {
        for task in watchers.values { task.cancel() }
        watchers.removeAll()
    }
}
