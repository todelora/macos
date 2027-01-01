import Foundation

/// One Server-Sent Event (only the fields this client uses).
public struct SSEEvent: Sendable, Equatable {
    public var type: String
    public var data: String
    public var retry: TimeInterval?
    public init(type: String, data: String = "", retry: TimeInterval? = nil) { self.type = type; self.data = data; self.retry = retry }
}

/// Incremental `text/event-stream` parser (WHATWG HTML §9.2): one line at a time, an event ends at a blank line,
/// comment lines (`: keepalive`) only count as activity, `retry` sets the reconnect hint. Events without data are
/// dispatched too (the server's events carry `{}`, but nothing depends on it).
public struct SSEParser: Sendable {
    private var type = ""
    private var data = ""
    private var hasData = false
    private var any = false
    private var pendingRetry: TimeInterval?
    /// The last `retry` field seen (reconnect hint).
    public private(set) var retry: TimeInterval?

    public init() {}

    /// Feeds one line (without its line break). Returns an event when the line completes one.
    public mutating func feed(_ line: String) -> SSEEvent? {
        if line.isEmpty {
            guard any else { return nil }
            let ev = SSEEvent(type: type.isEmpty ? "message" : type, data: data, retry: pendingRetry)
            type = ""; data = ""; hasData = false; any = false; pendingRetry = nil
            return ev
        }
        if line.hasPrefix(":") { return nil } // comment: keepalive
        let field: Substring, value: Substring
        if let colon = line.firstIndex(of: ":") {
            field = line[..<colon]
            var v = line[line.index(after: colon)...]
            if v.hasPrefix(" ") { v = v.dropFirst() }
            value = v
        } else {
            field = Substring(line); value = ""
        }
        switch field {
        case "event":
            type = String(value); any = true
        case "data":
            if hasData { data += "\n" }
            data += value; hasData = true; any = true
        case "retry":
            if !value.isEmpty, value.allSatisfy({ $0.isASCII && $0.isNumber }), let ms = Double(value) {
                let r = min(ms, 600_000) / 1000
                retry = r; pendingRetry = r
            }
        default:
            break
        }
        return nil
    }
}

/// Reconnect delays of the event stream: exponential from the server's retry hint (10 s) up to 5 minutes, with jitter
/// (half to the full delay), so many devices never reconnect together. A stream that worked resets it.
public struct ReconnectBackoff: Sendable {
    public static let cap: TimeInterval = 300
    public var base: TimeInterval = 10
    public private(set) var failures = 0
    public init() {}

    public mutating func next(random: Double = Double.random(in: 0..<1)) -> TimeInterval {
        let raw = base * pow(2, Double(min(failures, 16)))
        failures += 1
        return min(raw, ReconnectBackoff.cap) * (0.5 + random * 0.5)
    }

    public mutating func reset() { failures = 0 }
}

/// How one connection of the event stream ended.
public enum StreamEnd: Sendable, Equatable {
    /// Ended after it worked (lifetime, server shutdown, idle): reconnect after the retry hint.
    case ended
    /// Could not connect or broke before it was ready: reconnect with backoff.
    case failed
    /// 429 SYNC_EVENTS_LIMIT: rely on the heartbeat's changes_pending for a while.
    case limited
    /// 404 SYNC_EVENTS_UNAVAILABLE (or an older server): heartbeat only.
    case unavailable
    /// `revoked` event or TENANT_NOT_FOUND: access to the space ended.
    case revoked
    /// The session ended (sign in again).
    case signedOut
    /// Closed by this device.
    case cancelled
}

/// One connection to `GET /v1/sync/events` (adaptive sync): content-free invalidations. A connection without any byte
/// for `idleTimeout` (keepalives come every 25 s) is treated as dead (the request's idle timeout).
public final class SyncEventStream: @unchecked Sendable {
    let api: APIClient
    public var idleTimeout: TimeInterval = 70
    /// The parser of the last connection (its `retry` hint).
    public private(set) var parser = SSEParser()
    /// Retry-After of the last 429.
    public private(set) var retryAfter: TimeInterval?
    /// True once the server said `ready` on the last connection.
    public private(set) var wasReady = false

    public init(api: APIClient) { self.api = api }

    public func runOnce(tenant: String, onEvent: @escaping @MainActor (SSEEvent) -> Void) async -> StreamEnd {
        parser = SSEParser()
        wasReady = false
        retryAfter = nil
        let lines: AsyncThrowingStream<String, Error>
        do {
            lines = try await api.openLines("/v1/sync/events", tenant: tenant, accept: "text/event-stream", idleTimeout: idleTimeout)
        } catch let e as APIError {
            retryAfter = e.retryAfterSeconds
            switch (e.status, e.code) {
            case (404, "TENANT_NOT_FOUND"), (403, "TENANT_NOT_FOUND"): return .revoked
            case (404, _): return .unavailable
            case (429, _): return .limited
            case (401, _): return .signedOut
            default: return Task.isCancelled ? .cancelled : .failed
            }
        } catch {
            return Task.isCancelled ? .cancelled : .failed
        }
        do {
            for try await line in lines {
                if Task.isCancelled { return .cancelled }
                guard let ev = parser.feed(line) else { continue }
                if ev.type == "ready" { wasReady = true }
                await onEvent(ev)
                if ev.type == "revoked" { return .revoked }
            }
            if Task.isCancelled { return .cancelled }
            return wasReady ? .ended : .failed
        } catch {
            if Task.isCancelled { return .cancelled }
            return wasReady ? .ended : .failed // no keepalive (idle timeout) or a broken connection
        }
    }
}

/// Heartbeat and preference calls of adaptive sync (feature-detected: an older server answers 404).
public final class AdaptiveSyncClient: @unchecked Sendable {
    let api: APIClient
    /// Instance id of this app run: at most 64 characters, never personal data.
    public let instance: String

    public init(api: APIClient, platform: String) {
        self.api = api
        let prefix = platform == "ios" ? "ios-" : "mac-"
        instance = prefix + String(Ids.newId().prefix(20))
    }

    /// `POST /v1/sync/heartbeat`. Nil when the server does not know adaptive sync (404). Other errors are thrown
    /// (`APIError`, e.g. 429 over the limit of 20 per minute).
    public func heartbeat(tenant: String, foreground: Bool, cursor: String?) async throws -> HeartbeatResult? {
        var body: JSONObject = ["state": .string(foreground ? "foreground" : "background"), "instance": .string(instance)]
        if let cursor, foreground, !cursor.isEmpty { body["cursor"] = .string(cursor) }
        do {
            let answer = try await api.call("POST", "/v1/sync/heartbeat", body: body, tenant: tenant)
            return HeartbeatResult.parse(answer)
        } catch let e as APIError where e.status == 404 && e.code != "TENANT_NOT_FOUND" {
            return nil
        }
    }

    public static let preferencePath = "/v1/config/user/sync.preferences"

    /// The account's preference and its version (0 when never written; defaults then).
    public func preference(tenant: String) async throws -> (SyncPreference, Int64) {
        let doc = try await api.call("GET", AdaptiveSyncClient.preferencePath, tenant: tenant)
        return (SyncPreference.parse(doc.object("data")), doc.int("version") ?? 0)
    }

    /// Replaces the preference with If-Match `version`. A stale version throws 409 VERSION_CONFLICT (read again and let
    /// the user choose); nothing is overwritten silently.
    @discardableResult
    public func savePreference(tenant: String, _ preference: SyncPreference, version: Int64) async throws -> Int64 {
        let doc = try await api.call("PUT", AdaptiveSyncClient.preferencePath, body: ["data": .object(preference.json)], tenant: tenant,
                                     headers: ["If-Match": "\"\(version)\""])
        return doc.int("version") ?? version + 1
    }
}
