import Foundation

/// Typed failure kind attached to `TurnResult` so callers never parse error message text.
public enum TurnErrorKind: Sendable, Equatable {
    /// A subscription/plan quota limit was reached (Claude Code or Codex), not a transient HTTP 429 or outage.
    case planLimit(resetsAt: Date?)
}

/// Bounds and fallback rules for plan-limit reset timestamps.
public enum PlanLimitReset {
    /// Used when the backend gave no reliable reset timestamp.
    public static let fallbackInterval: TimeInterval = 3600
    /// Timestamps further ahead than this are treated as unreliable (e.g. unit mistakes or clock skew).
    public static let maxInterval: TimeInterval = 8 * 24 * 3600

    /// Returns `date` only when it lies strictly in the future and at most `maxInterval` ahead of `now`.
    public static func trustedDate(_ date: Date?, now: Date) -> Date? {
        guard let date, date > now, date <= now.addingTimeInterval(maxInterval) else { return nil }
        return date
    }

    /// Returns a trusted `date`, or `now + fallbackInterval` when missing or unreliable.
    public static func effectiveDate(_ date: Date?, now: Date) -> Date {
        trustedDate(date, now: now) ?? now.addingTimeInterval(fallbackInterval)
    }

    /// Parses a positive finite Unix-seconds number (rejecting JSON booleans).
    static func unixSecondsDate(_ any: Any?) -> Date? {
        guard let seconds = finiteDouble(any), seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// Extracts a finite `Double` from JSON values while rejecting booleans (`true`/`false` bridge to `NSNumber`).
    static func finiteDouble(_ any: Any?) -> Double? {
        if let number = any as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let value = number.doubleValue
            return value.isFinite ? value : nil
        }
        if let int = any as? Int { return Double(int) }
        if let double = any as? Double, double.isFinite { return double }
        return nil
    }
}

/// Rate-limit status payload from Claude Code CLI's `rate_limit_event`.
public struct ClaudeRateLimitInfo: Sendable, Equatable {
    public var status: String
    public var resetsAt: Date?
    public var rateLimitType: String?

    public init(status: String, resetsAt: Date? = nil, rateLimitType: String? = nil) {
        self.status = status
        self.resetsAt = resetsAt
        self.rateLimitType = rateLimitType
    }

    public var isRejected: Bool { status == "rejected" }
}

/// Final summary of one model turn, from the CLI's `result` message.
public struct TurnResult: Sendable, Equatable {
    public var isError: Bool
    /// "success", "error_during_execution", "error_max_turns", …
    public var subtype: String
    /// The final assistant text (or an error message).
    public var text: String?
    public var durationMs: Int?
    public var apiDurationMs: Int?
    public var costUSD: Double?
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var cacheReadTokens: Int?
    public var cacheCreationTokens: Int?
    /// e.g. "api_error", "interrupted", "completed" (the CLI), or `modelAPIErrorReason` /
    /// `outputLimitReason` (`HTTPModelSession`).
    public var terminalReason: String?
    /// Structured error classification when the backend knows it reliably (never inferred from `text`).
    public var errorKind: TurnErrorKind?
    /// HTTP error status reported directly on the turn result (e.g. Claude CLI's `api_error_status`).
    public var apiErrorStatus: Int?
    /// Machine-readable error code reported on the turn result (e.g. Claude CLI's `"rate_limit"`).
    public var errorCode: String?

    /// `terminalReason` of a failed `HTTPModelSession` turn. Its `text` is already a complete message for
    /// the user that names the provider; it is never a Claude Code sign-in problem. (The CLI reports its own
    /// failures, sign-in included, as "api_error".)
    public static let modelAPIErrorReason = "model_api_error"
    /// `terminalReason` of a reply that stopped at the output limit in the middle of a line: that last
    /// line is cut off and must not run.
    public static let outputLimitReason = "max_tokens"
    /// `terminalReason` of a failed Anthropic API turn refused because Opus 5.6 requires 30-day data
    /// retention. Its `text` is already a complete message naming the reason and Opus 5.5.
    public static let dataRetentionRefusalReason = "data_retention_required"

    public init(isError: Bool, subtype: String, text: String? = nil, durationMs: Int? = nil,
                apiDurationMs: Int? = nil, costUSD: Double? = nil, inputTokens: Int? = nil,
                outputTokens: Int? = nil, cacheReadTokens: Int? = nil, cacheCreationTokens: Int? = nil,
                terminalReason: String? = nil, errorKind: TurnErrorKind? = nil,
                apiErrorStatus: Int? = nil, errorCode: String? = nil) {
        self.isError = isError
        self.subtype = subtype
        self.text = text
        self.durationMs = durationMs
        self.apiDurationMs = apiDurationMs
        self.costUSD = costUSD
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.terminalReason = terminalReason
        self.errorKind = errorKind
        self.apiErrorStatus = apiErrorStatus
        self.errorCode = errorCode
    }

    /// Roughly how big the conversation is after this turn: everything the model read (fresh, cached
    /// and newly cached input) plus what it wrote. Nil when the CLI reported no usage.
    public var conversationTokens: Int? {
        let parts = [inputTokens, cacheReadTokens, cacheCreationTokens, outputTokens].compactMap { $0 }
        return parts.isEmpty ? nil : parts.reduce(0, +)
    }

    /// Best-effort detection of "you're not signed in" style failures.
    public var looksLikeAuthError: Bool {
        let t = (text ?? "").lowercased()
        return t.contains("not logged in") || t.contains("please run /login") || t.contains("/login")
            || t.contains("invalid api key") || t.contains("authentication") || t.contains("unauthorized")
            || t.contains("oauth") || t.contains("credit balance") || Self.containsStatus401(t)
    }

    /// "401" as a whole number, not part of a longer one ("requested 140123 tokens").
    private static func containsStatus401(_ text: String) -> Bool {
        text.range(of: #"(?<![0-9])401(?![0-9])"#, options: .regularExpression) != nil
    }
}

/// One decoded line of `claude -p --output-format stream-json --verbose --include-partial-messages`.
public enum ClaudeEvent: Sendable, Equatable {
    /// `system/init`: the CLI is up.
    case initialized(sessionID: String, model: String)
    /// A new assistant message started streaming.
    case messageStart
    /// A content block started; `type` is "text", "thinking", "tool_use", …
    case blockStart(type: String)
    /// The model is thinking. Only the moment matters (`PerfTrace`); the content is dropped here.
    case thinkingDelta
    /// Streamed visible text.
    case textDelta(String)
    /// The streamed message ended (`message_stop`).
    case messageStop
    /// A complete assistant message (sent after streaming). `synthetic` is true for CLI-generated
    /// messages such as error notices (model "<synthetic>").
    case assistant(text: String, synthetic: Bool)
    /// The turn is over.
    case result(TurnResult)
    /// Reply to one of our control requests (e.g. interrupt).
    case controlResponse(requestID: String?, success: Bool, error: String?)
    /// The CLI asks the host something (permissions etc.). Must be answered or the CLI waits.
    case controlRequest(requestID: String, subtype: String)
    /// `rate_limit_event`: subscription rate-limit state update from the Claude Code CLI.
    case rateLimit(ClaudeRateLimitInfo)
    /// A backend detected a plan usage limit before emitting the final `.result`, so callers can freeze queued work at once.
    case planLimitDetected
    /// The model can't read pictures, so the one in the newest message went out as a note. Only in a task from an agent.
    case pictureNotRead
    /// Anything else (status, keep-alive, replays, malformed rate-limit notices…).
    case other(type: String)
}

/// Decoded stdout line carrying sideband machine-readable error metadata from `assistant` messages
/// without altering the public shape of `ClaudeEvent.assistant(text:synthetic:)`.
struct ClaudeDecodedLine: Sendable, Equatable {
    var event: ClaudeEvent
    /// Machine-readable error code on an `assistant` message (e.g. `"rate_limit"`). Never message prose.
    var assistantErrorCode: String?
    /// HTTP error status on an `assistant` message (e.g. `429`).
    var assistantAPIErrorStatus: Int?

    init(_ event: ClaudeEvent, assistantErrorCode: String? = nil, assistantAPIErrorStatus: Int? = nil) {
        self.event = event
        self.assistantErrorCode = assistantErrorCode
        self.assistantAPIErrorStatus = assistantAPIErrorStatus
    }
}

public enum ClaudeStreamDecoder {
    /// Decodes one stdout line. Returns nil for blank or non-JSON lines.
    public static func decode(line: String) -> ClaudeEvent? {
        decodeLine(line)?.event
    }

    /// Decodes one stdout line along with structured error metadata from `assistant` messages.
    static func decodeLine(_ line: String) -> ClaudeDecodedLine? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String
        else { return nil }

        switch type {
        case "system":
            if (obj["subtype"] as? String) == "init" {
                return ClaudeDecodedLine(.initialized(sessionID: obj["session_id"] as? String ?? "",
                                                      model: obj["model"] as? String ?? ""))
            }
            return ClaudeDecodedLine(.other(type: "system/" + (obj["subtype"] as? String ?? "")))

        case "stream_event":
            guard let event = obj["event"] as? [String: Any], let et = event["type"] as? String else {
                return ClaudeDecodedLine(.other(type: "stream_event"))
            }
            switch et {
            case "message_start": return ClaudeDecodedLine(.messageStart)
            case "content_block_start":
                let block = event["content_block"] as? [String: Any]
                return ClaudeDecodedLine(.blockStart(type: block?["type"] as? String ?? "unknown"))
            case "content_block_delta":
                let delta = event["delta"] as? [String: Any]
                let kind = delta?["type"] as? String
                if kind == "text_delta", let text = delta?["text"] as? String { return ClaudeDecodedLine(.textDelta(text)) }
                if kind == "thinking_delta" { return ClaudeDecodedLine(.thinkingDelta) }
                return ClaudeDecodedLine(.other(type: "stream_event/content_block_delta"))
            case "message_stop": return ClaudeDecodedLine(.messageStop)
            default: return ClaudeDecodedLine(.other(type: "stream_event/" + et))
            }

        case "assistant":
            guard let message = obj["message"] as? [String: Any] else { return ClaudeDecodedLine(.other(type: "assistant")) }
            let content = message["content"] as? [[String: Any]] ?? []
            let text = content.compactMap { block -> String? in
                (block["type"] as? String) == "text" ? block["text"] as? String : nil
            }.joined()
            let synthetic = (message["model"] as? String) == "<synthetic>"
            let errorCode = nonEmptyString(obj["error"]) ?? nonEmptyString(message["error"])
            let apiStatus = intValue(obj["api_error_status"]) ?? intValue(message["api_error_status"])
            return ClaudeDecodedLine(.assistant(text: text, synthetic: synthetic),
                                     assistantErrorCode: errorCode, assistantAPIErrorStatus: apiStatus)

        case "rate_limit_event":
            guard let info = obj["rate_limit_info"] as? [String: Any],
                  let status = nonEmptyString(info["status"]) else {
                return ClaudeDecodedLine(.other(type: "rate_limit_event"))
            }
            let resetsAt = PlanLimitReset.unixSecondsDate(info["resetsAt"] ?? info["resets_at"])
            let limitType = nonEmptyString(info["rateLimitType"] ?? info["rate_limit_type"])
            return ClaudeDecodedLine(.rateLimit(ClaudeRateLimitInfo(status: status, resetsAt: resetsAt, rateLimitType: limitType)))

        case "result":
            let usage = obj["usage"] as? [String: Any]
            let subtype = obj["subtype"] as? String ?? ""
            var text = obj["result"] as? String
            if text == nil, let errors = obj["errors"] as? [String], !errors.isEmpty {
                text = errors.joined(separator: "; ")
            }
            return ClaudeDecodedLine(.result(TurnResult(
                isError: obj["is_error"] as? Bool ?? subtype.hasPrefix("error"),
                subtype: subtype,
                text: text,
                durationMs: intValue(obj["duration_ms"]),
                apiDurationMs: intValue(obj["duration_api_ms"]),
                costUSD: PlanLimitReset.finiteDouble(obj["total_cost_usd"]),
                inputTokens: intValue(usage?["input_tokens"]),
                outputTokens: intValue(usage?["output_tokens"]),
                cacheReadTokens: intValue(usage?["cache_read_input_tokens"]),
                cacheCreationTokens: intValue(usage?["cache_creation_input_tokens"]),
                terminalReason: obj["terminal_reason"] as? String,
                apiErrorStatus: intValue(obj["api_error_status"]),
                errorCode: nonEmptyString(obj["error"])
            )))

        case "control_response":
            let response = obj["response"] as? [String: Any] ?? [:]
            let ok = (response["subtype"] as? String) == "success"
            return ClaudeDecodedLine(.controlResponse(requestID: response["request_id"] as? String, success: ok,
                                                      error: response["error"] as? String))

        case "control_request":
            let request = obj["request"] as? [String: Any] ?? [:]
            return ClaudeDecodedLine(.controlRequest(requestID: obj["request_id"] as? String ?? "",
                                                     subtype: request["subtype"] as? String ?? ""))

        default:
            return ClaudeDecodedLine(.other(type: type))
        }
    }

    private static func nonEmptyString(_ any: Any?) -> String? {
        guard let value = (any as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let number = any as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let d = number.doubleValue
            return d.isFinite ? number.intValue : nil
        }
        if let i = any as? Int { return i }
        if let d = any as? Double, d.isFinite { return Int(d) }
        return nil
    }
}

/// How a user message is delivered relative to a turn that is already running.
public enum MessagePriority: String, Sendable {
    /// Interrupt the running turn and handle this message now.
    case now
    /// Handle after the running turn (default).
    case next
    case later
}

public enum ClaudeStreamEncoder {
    /// A user message line for `--input-format stream-json`.
    public static func userMessage(text: String, imageJPEG: Data? = nil, priority: MessagePriority? = nil) -> String {
        let images: [[String: Any]] = imageJPEG.map { jpeg in
            [[
                "type": "image",
                "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()],
            ]]
        } ?? []
        let content = TurnMessage.orderedParts(for: text, texts: [["type": "text", "text": text]], images: images)
        var obj: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": content],
            "parent_tool_use_id": NSNull(),
        ]
        if let priority { obj["priority"] = priority.rawValue }
        return jsonLine(obj)
    }

    /// Interrupts the running turn.
    public static func interrupt(requestID: String) -> String {
        jsonLine(["type": "control_request", "request_id": requestID, "request": ["subtype": "interrupt"]])
    }

    /// Declines a control request we don't support (keeps the CLI from waiting forever).
    public static func controlError(requestID: String, message: String) -> String {
        jsonLine(["type": "control_response",
                  "response": ["subtype": "error", "request_id": requestID, "error": message]])
    }

    static func jsonLine(_ obj: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self) + "\n"
    }
}

/// Everything needed to launch the Claude Code CLI as Glide's model backend.
public struct ClaudeLaunchConfig: Sendable, Equatable {
    public var executablePath: String
    /// "haiku", "sonnet", "opus" or a full model id.
    public var model: String
    /// "low", "medium", "high", "xhigh", "max".
    public var effort: String
    public var systemPrompt: String
    public var workingDirectory: String
    public var extraArguments: [String]

    public init(executablePath: String, model: String, effort: String, systemPrompt: String,
                workingDirectory: String, extraArguments: [String] = []) {
        self.executablePath = executablePath
        self.model = model
        self.effort = effort
        self.systemPrompt = systemPrompt
        self.workingDirectory = workingDirectory
        self.extraArguments = extraArguments
    }

    /// The CLI flags. Tuned for latency:
    /// - a persistent process with streaming input (no per-turn startup, warm prompt cache),
    /// - token-level streaming so commands run while the model is still writing,
    /// - no built-in tools, MCP servers, plugins, hooks, skills or CLAUDE.md (small prompt, nothing slow to load),
    /// - our own short system prompt, low effort, no session files written to disk.
    public func arguments() -> [String] {
        [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--model", model,
            "--effort", effort,
            "--tools", "",
            "--strict-mcp-config",
            "--mcp-config", #"{"mcpServers":{}}"#,
            "--safe-mode",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--system-prompt", systemPrompt,
        ] + extraArguments
    }

    /// Environment for the child process: the user's environment minus variables that would make
    /// the CLI think it is nested inside another Claude Code session, plus a PATH that finds `claude`.
    ///
    /// A parent Claude Code session (or an app hosting one) sets many `CLAUDE_CODE_*` variables of
    /// its own, so that prefix is dropped, except for the user's configuration: the API provider
    /// (`CLAUDE_CODE_USE_BEDROCK` etc. — without it the CLI would quietly fall back to the first-party
    /// API), credentials, client certificates and the non-essential-traffic switch.
    public static func sanitizedEnvironment(_ base: [String: String]) -> [String: String] {
        var env = base.filter { key, _ in
            if key.hasPrefix("CLAUDE_CODE_") { return isUserConfiguration(key) }
            return !(key == "CLAUDECODE" || key == "CLAUDE_PID" || key.hasPrefix("CLAUDE_AGENT_SDK")
                     || key == "CLAUDE_EFFORT")
        }
        let home = base["HOME"] ?? NSHomeDirectory()
        let extra = ["\(home)/.local/bin", "\(home)/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"]
        let current = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        env["PATH"] = (extra.filter { !current.contains($0) } + current).joined(separator: ":")
        return env
    }

    /// `CLAUDE_CODE_*` variables that are the user's own configuration rather than a parent session's.
    static func isUserConfiguration(_ key: String) -> Bool {
        // CLAUDE_CODE_USE_BEDROCK/VERTEX/FOUNDRY, CLAUDE_CODE_SKIP_BEDROCK_AUTH…, CLAUDE_CODE_CLIENT_CERT/KEY…
        ["CLAUDE_CODE_USE_", "CLAUDE_CODE_SKIP_", "CLAUDE_CODE_CLIENT_"].contains { key.hasPrefix($0) }
            || ["CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CODE_API_KEY_HELPER_TTL_MS",
                "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"].contains(key)
    }
}
