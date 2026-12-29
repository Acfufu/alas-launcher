import Foundation

// Typed Codable DTOs mirroring bridge/alas_bridge/models.py + routers/*.py.
// Field names follow the server JSON (snake_case) via explicit CodingKeys.

// MARK: - Health

public struct HealthResponse: Codable, Sendable, Equatable {
    public let status: String
    public let version: String
    public let bridgePID: Int?
    public let upstreamSHA: String?
    public let ocrBackend: String?
    public let ocrModelDir: String?
    public let port: Int?
    public let uptimeSeconds: Double?
    public let instancesSummary: JSONValue?

    private enum CodingKeys: String, CodingKey {
        case status
        case version
        case bridgePID = "bridge_pid"
        case upstreamSHA = "upstream_sha"
        case ocrBackend = "ocr_backend"
        case ocrModelDir = "ocr_model_dir"
        case port
        case uptimeSeconds = "uptime_seconds"
        case instancesSummary = "instances_summary"
    }

    public init(
        status: String,
        version: String,
        bridgePID: Int? = nil,
        upstreamSHA: String? = nil,
        ocrBackend: String? = nil,
        ocrModelDir: String? = nil,
        port: Int? = nil,
        uptimeSeconds: Double? = nil,
        instancesSummary: JSONValue? = nil
    ) {
        self.status = status
        self.version = version
        self.bridgePID = bridgePID
        self.upstreamSHA = upstreamSHA
        self.ocrBackend = ocrBackend
        self.ocrModelDir = ocrModelDir
        self.port = port
        self.uptimeSeconds = uptimeSeconds
        self.instancesSummary = instancesSummary
    }
}

// MARK: - Instances

public struct InstanceSummary: Codable, Sendable, Equatable {
    public let name: String
    public let mod: String?
    public let modified: String?
    public let state: Int
    public let alive: Bool
    public let runningFunc: String?
    public let pid: Int?

    private enum CodingKeys: String, CodingKey {
        case name
        case mod
        case modified
        case state
        case alive
        case runningFunc = "running_func"
        case pid
    }

    public init(
        name: String,
        mod: String? = nil,
        modified: String? = nil,
        state: Int,
        alive: Bool,
        runningFunc: String? = nil,
        pid: Int? = nil
    ) {
        self.name = name
        self.mod = mod
        self.modified = modified
        self.state = state
        self.alive = alive
        self.runningFunc = runningFunc
        self.pid = pid
    }
}

public struct InstanceListResponse: Codable, Sendable, Equatable {
    public let instances: [InstanceSummary]

    public init(instances: [InstanceSummary]) {
        self.instances = instances
    }
}

public struct CreateInstanceRequest: Codable, Sendable, Equatable {
    public let name: String
    public let origin: String?

    public init(name: String, origin: String? = nil) {
        self.name = name
        self.origin = origin
    }
}

public struct CreateInstanceResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let name: String

    public init(ok: Bool, name: String) {
        self.ok = ok
        self.name = name
    }
}

public struct RenameInstanceRequest: Codable, Sendable, Equatable {
    public let newName: String

    private enum CodingKeys: String, CodingKey {
        case newName = "new_name"
    }

    public init(newName: String) {
        self.newName = newName
    }
}

public struct RenameInstanceResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let name: String
    public let mod: String?

    public init(ok: Bool, name: String, mod: String? = nil) {
        self.ok = ok
        self.name = name
        self.mod = mod
    }
}

public struct DeleteInstanceResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let deleted: String

    public init(ok: Bool, deleted: String) {
        self.ok = ok
        self.deleted = deleted
    }
}

public struct ImportConfigRequest: Codable, Sendable, Equatable {
    public let config: [String: JSONValue]
    public let overwrite: Bool
    public let clearSerial: Bool

    private enum CodingKeys: String, CodingKey {
        case config
        case overwrite
        case clearSerial = "clear_serial"
    }

    public init(config: [String: JSONValue], overwrite: Bool = false, clearSerial: Bool = true) {
        self.config = config
        self.overwrite = overwrite
        self.clearSerial = clearSerial
    }
}

public struct ImportInstanceResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let name: String
    public let overwritten: Bool

    public init(ok: Bool, name: String, overwritten: Bool) {
        self.ok = ok
        self.name = name
        self.overwritten = overwritten
    }
}

// MARK: - Scheduler

public struct SchedulerTask: Codable, Sendable, Equatable {
    public let command: String
    public let nextRun: String

    private enum CodingKeys: String, CodingKey {
        case command
        case nextRun = "next_run"
    }

    public init(command: String, nextRun: String) {
        self.command = command
        self.nextRun = nextRun
    }
}

public struct SchedulerSnapshot: Codable, Sendable, Equatable {
    public let name: String
    public let mod: String?
    public let alive: Bool
    public let state: Int
    public let runningFunc: String?
    public let pid: Int?
    public let current: SchedulerTask?
    public let pending: [SchedulerTask]
    public let waiting: [SchedulerTask]

    private enum CodingKeys: String, CodingKey {
        case name
        case mod
        case alive
        case state
        case runningFunc = "running_func"
        case pid
        case current
        case pending
        case waiting
    }

    public init(
        name: String,
        mod: String? = nil,
        alive: Bool,
        state: Int,
        runningFunc: String? = nil,
        pid: Int? = nil,
        current: SchedulerTask? = nil,
        pending: [SchedulerTask] = [],
        waiting: [SchedulerTask] = []
    ) {
        self.name = name
        self.mod = mod
        self.alive = alive
        self.state = state
        self.runningFunc = runningFunc
        self.pid = pid
        self.current = current
        self.pending = pending
        self.waiting = waiting
    }
}

public struct StartRequest: Codable, Sendable, Equatable {
    public let instance: String?
    public let function: String?

    private enum CodingKeys: String, CodingKey {
        case instance
        case function = "func"
    }

    public init(instance: String? = nil, function: String? = nil) {
        self.instance = instance
        self.function = function
    }
}

public struct StartResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let name: String
    public let pid: Int?
    public let runningFunc: String?
    public let alive: Bool
    public let state: Int?

    private enum CodingKeys: String, CodingKey {
        case ok
        case name
        case pid
        case runningFunc = "running_func"
        case alive
        case state
    }

    public init(
        ok: Bool,
        name: String,
        pid: Int? = nil,
        runningFunc: String? = nil,
        alive: Bool,
        state: Int? = nil
    ) {
        self.ok = ok
        self.name = name
        self.pid = pid
        self.runningFunc = runningFunc
        self.alive = alive
        self.state = state
    }
}

public struct StopRequest: Codable, Sendable, Equatable {
    public let instance: String?
    public let function: String?

    private enum CodingKeys: String, CodingKey {
        case instance
        case function = "func"
    }

    public init(instance: String? = nil, function: String? = nil) {
        self.instance = instance
        self.function = function
    }
}

public struct StopResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let name: String
    public let alive: Bool
    public let stopped: Bool
    public let runningFunc: String?

    private enum CodingKeys: String, CodingKey {
        case ok
        case name
        case alive
        case stopped
        case runningFunc = "running_func"
    }

    public init(ok: Bool, name: String, alive: Bool, stopped: Bool, runningFunc: String? = nil) {
        self.ok = ok
        self.name = name
        self.alive = alive
        self.stopped = stopped
        self.runningFunc = runningFunc
    }
}

// MARK: - Schema / i18n

public struct SchemaResponse: Codable, Sendable, Equatable {
    public let menu: JSONValue
    public let args: JSONValue
    public let mod: String
    public let server: String
    public let readOnly: Bool

    private enum CodingKeys: String, CodingKey {
        case menu
        case args
        case mod
        case server
        case readOnly = "read_only"
    }

    public init(menu: JSONValue, args: JSONValue, mod: String, server: String, readOnly: Bool) {
        self.menu = menu
        self.args = args
        self.mod = mod
        self.server = server
        self.readOnly = readOnly
    }
}

// MARK: - Config

public struct ConfigPatchRequest: Codable, Sendable, Equatable {
    public let value: [String: JSONValue]

    public init(value: [String: JSONValue]) {
        self.value = value
    }
}

public struct ConfigPatchResponse: Codable, Sendable, Equatable {
    public let valid: [String]
    public let invalid: [String]
    public let errors: [String: String]

    public init(valid: [String], invalid: [String], errors: [String: String]) {
        self.valid = valid
        self.invalid = invalid
        self.errors = errors
    }
}

/// `GET /instances/{name}/config` result: raw config plus the read-only/mod
/// response headers (`X-Alas-Read-Only`, `X-Alas-Mod`).
public struct InstanceConfigResponse: Sendable, Equatable {
    public let config: [String: JSONValue]
    public let readOnly: Bool
    public let mod: String?

    public init(config: [String: JSONValue], readOnly: Bool, mod: String? = nil) {
        self.config = config
        self.readOnly = readOnly
        self.mod = mod
    }
}

// MARK: - Notify

public struct NotifyRequest: Codable, Sendable, Equatable {
    public let title: String
    public let content: String
    public let instance: String?

    public init(title: String = "", content: String, instance: String? = nil) {
        self.title = title
        self.content = content
        self.instance = instance
    }
}

public struct NotifyResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let pushed: Bool
    public let configured: Bool
    public let instance: String?
    public let version: String?

    public init(ok: Bool, pushed: Bool, configured: Bool, instance: String? = nil, version: String? = nil) {
        self.ok = ok
        self.pushed = pushed
        self.configured = configured
        self.instance = instance
        self.version = version
    }
}

public struct APIErrorResponse: Codable, Sendable, Equatable {
    public let detail: String?
    public let errors: [String: JSONValue]?

    public init(detail: String? = nil, errors: [String: JSONValue]? = nil) {
        self.detail = detail
        self.errors = errors
    }
}
