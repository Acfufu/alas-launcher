import XCTest
@testable import AlasCore

final class BridgeDTOTests: XCTestCase {
    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    private func encodeObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Health

    func testHealthResponseDecodeFullAndMinimal() throws {
        let full = try decode(
            HealthResponse.self,
            """
            {
              "status": "ok",
              "version": "0.1.0",
              "bridge_pid": 4242,
              "upstream_sha": "deadbeefcafe",
              "ocr_backend": "cpu",
              "ocr_model_dir": "/Users/{{USER_cgqtj1w8}}/Library/Application Support/Alas/models",
              "port": 22367,
              "uptime_seconds": 12.5,
              "instances_summary": {"total": 2, "alive": 1, "names": ["alas", "test"]}
            }
            """
        )
        XCTAssertEqual(full.status, "ok")
        XCTAssertEqual(full.version, "0.1.0")
        XCTAssertEqual(full.bridgePID, 4242)
        XCTAssertEqual(full.upstreamSHA, "deadbeefcafe")
        XCTAssertEqual(full.ocrBackend, "cpu")
        XCTAssertEqual(full.ocrModelDir, "/Users/{{USER_cgqtj1w8}}/Library/Application Support/Alas/models")
        XCTAssertEqual(full.port, 22367)
        XCTAssertEqual(full.uptimeSeconds, 12.5)
        XCTAssertEqual(
            full.instancesSummary,
            .object([
                "total": .int(2),
                "alive": .int(1),
                "names": .array([.string("alas"), .string("test")]),
            ])
        )

        let minimal = try decode(HealthResponse.self, "{\"status\":\"ok\",\"version\":\"0.1.0\"}")
        XCTAssertEqual(minimal.status, "ok")
        XCTAssertNil(minimal.bridgePID)
        XCTAssertNil(minimal.upstreamSHA)
        XCTAssertNil(minimal.ocrBackend)
        XCTAssertNil(minimal.ocrModelDir)
        XCTAssertNil(minimal.port)
        XCTAssertNil(minimal.uptimeSeconds)
        XCTAssertNil(minimal.instancesSummary)
    }

    // MARK: Instances

    func testInstanceListDecode() throws {
        let response = try decode(
            InstanceListResponse.self,
            """
            {
              "instances": [
                {
                  "name": "alas",
                  "mod": null,
                  "modified": "2026-12-27T10:00:00",
                  "state": 1,
                  "alive": true,
                  "running_func": "Alas",
                  "pid": 777
                },
                {
                  "name": "fpy",
                  "mod": "fpy",
                  "modified": null,
                  "state": 0,
                  "alive": false,
                  "running_func": null,
                  "pid": null
                }
              ]
            }
            """
        )
        XCTAssertEqual(response.instances.count, 2)
        let first = response.instances[0]
        XCTAssertEqual(first.name, "alas")
        XCTAssertNil(first.mod)
        XCTAssertEqual(first.modified, "2026-12-27T10:00:00")
        XCTAssertEqual(first.state, 1)
        XCTAssertTrue(first.alive)
        XCTAssertEqual(first.runningFunc, "Alas")
        XCTAssertEqual(first.pid, 777)
        let second = response.instances[1]
        XCTAssertEqual(second.name, "fpy")
        XCTAssertEqual(second.mod, "fpy")
        XCTAssertNil(second.modified)
        XCTAssertEqual(second.state, 0)
        XCTAssertFalse(second.alive)
        XCTAssertNil(second.runningFunc)
        XCTAssertNil(second.pid)
    }

    func testInstanceMutationDTOs() throws {
        // Create request: origin omitted when nil, present otherwise.
        let createPlain = try encodeObject(CreateInstanceRequest(name: "alas2"))
        XCTAssertEqual(Set(createPlain.keys), ["name"])
        XCTAssertEqual(createPlain["name"] as? String, "alas2")
        let createClone = try encodeObject(CreateInstanceRequest(name: "alas2", origin: "template"))
        XCTAssertEqual(Set(createClone.keys), ["name", "origin"])
        XCTAssertEqual(createClone["origin"] as? String, "template")

        let created = try decode(CreateInstanceResponse.self, "{\"ok\":true,\"name\":\"alas2\"}")
        XCTAssertEqual(created, CreateInstanceResponse(ok: true, name: "alas2"))

        // Rename request uses snake_case new_name.
        let rename = try encodeObject(RenameInstanceRequest(newName: "renamed"))
        XCTAssertEqual(Set(rename.keys), ["new_name"])
        XCTAssertEqual(rename["new_name"] as? String, "renamed")
        let renamed = try decode(RenameInstanceResponse.self, "{\"ok\":true,\"name\":\"renamed\",\"mod\":\"fpy\"}")
        XCTAssertEqual(renamed, RenameInstanceResponse(ok: true, name: "renamed", mod: "fpy"))
        let renamedNoMod = try decode(RenameInstanceResponse.self, "{\"ok\":true,\"name\":\"renamed\"}")
        XCTAssertNil(renamedNoMod.mod)

        let deleted = try decode(DeleteInstanceResponse.self, "{\"ok\":true,\"deleted\":\"alas2\"}")
        XCTAssertEqual(deleted, DeleteInstanceResponse(ok: true, deleted: "alas2"))

        // Import request: config + overwrite + clear_serial.
        let importRequest = ImportConfigRequest(
            config: ["Alas.Emulator.Serial": .string("127.0.0.1:5555"), "Alas.Emulator.PackageName": .string("com.bilibili.azurlane")],
            overwrite: true,
            clearSerial: false
        )
        let importObject = try encodeObject(importRequest)
        XCTAssertEqual(Set(importObject.keys), ["config", "overwrite", "clear_serial"])
        XCTAssertEqual(importObject["overwrite"] as? Bool, true)
        XCTAssertEqual(importObject["clear_serial"] as? Bool, false)
        let configObject = try XCTUnwrap(importObject["config"] as? [String: Any])
        XCTAssertEqual(configObject["Alas.Emulator.Serial"] as? String, "127.0.0.1:5555")

        let defaultImport = try encodeObject(ImportConfigRequest(config: [:]))
        XCTAssertEqual(defaultImport["overwrite"] as? Bool, false)
        XCTAssertEqual(defaultImport["clear_serial"] as? Bool, true)

        let imported = try decode(ImportInstanceResponse.self, "{\"ok\":true,\"name\":\"alas\",\"overwritten\":false}")
        XCTAssertEqual(imported, ImportInstanceResponse(ok: true, name: "alas", overwritten: false))
    }

    // MARK: Scheduler / start / stop

    func testSchedulerSnapshotDecode() throws {
        let snapshot = try decode(
            SchedulerSnapshot.self,
            """
            {
              "name": "alas",
              "mod": null,
              "alive": true,
              "state": 2,
              "running_func": "Alas",
              "pid": 777,
              "current": {"command": "Alas", "next_run": "2026-12-27T12:00:00"},
              "pending": [
                {"command": "Daily", "next_run": "2026-12-27T13:00:00"},
                {"command": "Commission", "next_run": "2026-12-27T14:00:00"}
              ],
              "waiting": []
            }
            """
        )
        XCTAssertEqual(snapshot.name, "alas")
        XCTAssertNil(snapshot.mod)
        XCTAssertTrue(snapshot.alive)
        XCTAssertEqual(snapshot.state, 2)
        XCTAssertEqual(snapshot.runningFunc, "Alas")
        XCTAssertEqual(snapshot.pid, 777)
        XCTAssertEqual(snapshot.current, SchedulerTask(command: "Alas", nextRun: "2026-12-27T12:00:00"))
        XCTAssertEqual(snapshot.pending.count, 2)
        XCTAssertEqual(snapshot.pending[1].command, "Commission")
        XCTAssertEqual(snapshot.pending[1].nextRun, "2026-12-27T14:00:00")
        XCTAssertEqual(snapshot.waiting, [])

        let empty = try decode(
            SchedulerSnapshot.self,
            """
            {"name":"fpy","mod":"fpy","alive":false,"state":0,"running_func":null,"pid":null,
             "current":null,"pending":[],"waiting":[]}
            """
        )
        XCTAssertNil(empty.current)
        XCTAssertEqual(empty.pending, [])
        XCTAssertEqual(empty.waiting, [])
        XCTAssertEqual(empty.mod, "fpy")
    }

    func testStartStopDTOs() throws {
        let defaultStart = try encodeObject(StartRequest())
        XCTAssertTrue(defaultStart.isEmpty, "nil optional fields must be omitted ({} sent)")

        let startFunc = try encodeObject(StartRequest(function: "Alas"))
        XCTAssertEqual(Set(startFunc.keys), ["func"])
        XCTAssertEqual(startFunc["func"] as? String, "Alas")

        let startWithInstance = try encodeObject(StartRequest(instance: "alas", function: nil))
        XCTAssertEqual(Set(startWithInstance.keys), ["instance"])
        XCTAssertEqual(startWithInstance["instance"] as? String, "alas")

        let startResponse = try decode(
            StartResponse.self,
            "{\"ok\":true,\"name\":\"alas\",\"pid\":888,\"running_func\":\"Alas\",\"alive\":true,\"state\":1}"
        )
        XCTAssertTrue(startResponse.ok)
        XCTAssertEqual(startResponse.name, "alas")
        XCTAssertEqual(startResponse.pid, 888)
        XCTAssertEqual(startResponse.runningFunc, "Alas")
        XCTAssertTrue(startResponse.alive)
        XCTAssertEqual(startResponse.state, 1)

        let startMinimal = try decode(
            StartResponse.self,
            "{\"ok\":true,\"name\":\"alas\",\"pid\":null,\"running_func\":null,\"alive\":true}"
        )
        XCTAssertNil(startMinimal.pid)
        XCTAssertNil(startMinimal.runningFunc)
        XCTAssertNil(startMinimal.state)

        let stopFunc = try encodeObject(StopRequest(function: "Alas"))
        XCTAssertEqual(Set(stopFunc.keys), ["func"])
        XCTAssertEqual(stopFunc["func"] as? String, "Alas")
        XCTAssertTrue(try encodeObject(StopRequest()).isEmpty)

        let stopResponse = try decode(
            StopResponse.self,
            "{\"ok\":true,\"name\":\"alas\",\"alive\":true,\"stopped\":true,\"running_func\":null}"
        )
        XCTAssertTrue(stopResponse.ok)
        XCTAssertEqual(stopResponse.name, "alas")
        XCTAssertTrue(stopResponse.alive)
        XCTAssertTrue(stopResponse.stopped)
        XCTAssertNil(stopResponse.runningFunc)
    }

    // MARK: Schema / config / notify

    func testSchemaAndConfigDTOs() throws {
        let schema = try decode(
            SchemaResponse.self,
            """
            {
              "menu": {"Alas": "Alas"},
              "args": {"Alas": {"type": "string", "value": "x", "display": "Main"}},
              "mod": "alas",
              "server": "official",
              "read_only": false
            }
            """
        )
        XCTAssertEqual(schema.menu, .object(["Alas": .string("Alas")]))
        XCTAssertEqual(schema.args["Alas"]?["type"], .string("string"))
        XCTAssertEqual(schema.mod, "alas")
        XCTAssertEqual(schema.server, "official")
        XCTAssertFalse(schema.readOnly)

        let readOnlySchema = try decode(
            SchemaResponse.self,
            "{\"menu\":{},\"args\":{},\"mod\":\"fpy\",\"server\":\"official\",\"read_only\":true}"
        )
        XCTAssertTrue(readOnlySchema.readOnly)
        XCTAssertEqual(readOnlySchema.mod, "fpy")

        let patchRequest = try encodeObject(
            ConfigPatchRequest(value: ["Daily.Scheduler.Enable": .bool(true), "Emulator.EmulatorSerial": .string("127.0.0.1:5555")])
        )
        XCTAssertEqual(Set(patchRequest.keys), ["value"])
        let valueObject = try XCTUnwrap(patchRequest["value"] as? [String: Any])
        XCTAssertEqual(valueObject["Daily.Scheduler.Enable"] as? Bool, true)
        XCTAssertEqual(valueObject["Emulator.EmulatorSerial"] as? String, "127.0.0.1:5555")

        let patchResponse = try decode(
            ConfigPatchResponse.self,
            """
            {
              "valid": ["Daily.Scheduler.Enable"],
              "invalid": ["Bogus.Key"],
              "errors": {"Bogus.Key": "Unknown argument"}
            }
            """
        )
        XCTAssertEqual(patchResponse.valid, ["Daily.Scheduler.Enable"])
        XCTAssertEqual(patchResponse.invalid, ["Bogus.Key"])
        XCTAssertEqual(patchResponse.errors, ["Bogus.Key": "Unknown argument"])

        let configResponse = InstanceConfigResponse(
            config: ["Alas": .object(["Emulator": .object(["PackageName": .string("com.bilibili.azurlane")])])],
            readOnly: true,
            mod: "template"
        )
        XCTAssertEqual(
            configResponse.config["Alas"]?["Emulator"]?["PackageName"],
            .string("com.bilibili.azurlane")
        )
        XCTAssertTrue(configResponse.readOnly)
        XCTAssertEqual(configResponse.mod, "template")
    }

    func testNotifyDTOs() throws {
        let notifyRequest = try encodeObject(NotifyRequest(content: "Task done"))
        XCTAssertEqual(Set(notifyRequest.keys), ["title", "content"])
        XCTAssertEqual(notifyRequest["title"] as? String, "")
        XCTAssertEqual(notifyRequest["content"] as? String, "Task done")

        let full = try encodeObject(NotifyRequest(title: "Alas", content: "Done", instance: "alas"))
        XCTAssertEqual(Set(full.keys), ["title", "content", "instance"])
        XCTAssertEqual(full["instance"] as? String, "alas")

        let unconfigured = try decode(
            NotifyResponse.self,
            "{\"ok\":true,\"pushed\":false,\"configured\":false}"
        )
        XCTAssertTrue(unconfigured.ok)
        XCTAssertFalse(unconfigured.pushed)
        XCTAssertFalse(unconfigured.configured)
        XCTAssertNil(unconfigured.instance)
        XCTAssertNil(unconfigured.version)

        let configured = try decode(
            NotifyResponse.self,
            "{\"ok\":true,\"pushed\":true,\"configured\":true,\"instance\":\"alas\",\"version\":\"0.1.0\"}"
        )
        XCTAssertTrue(configured.pushed)
        XCTAssertTrue(configured.configured)
        XCTAssertEqual(configured.instance, "alas")
        XCTAssertEqual(configured.version, "0.1.0")
    }

    func testAPIErrorResponseDecode() throws {
        let detail = try decode(APIErrorResponse.self, "{\"detail\":\"Instance alas already exists\"}")
        XCTAssertEqual(detail.detail, "Instance alas already exists")
        XCTAssertNil(detail.errors)

        let errors = try decode(
            APIErrorResponse.self,
            "{\"detail\":\"validation failed\",\"errors\":{\"Bogus.Key\":{\"message\":\"Unknown argument\"}}}"
        )
        XCTAssertEqual(errors.detail, "validation failed")
        XCTAssertEqual(errors.errors?["Bogus.Key"]?["message"], .string("Unknown argument"))
    }

    // MARK: JSONValue

    func testJSONValueRoundTripAndAccessors() throws {
        let sample = """
        {
          "null": null,
          "bool": true,
          "int": 42,
          "double": 3.5,
          "string": "你好",
          "array": [1, "two", false, null, {"nested": 2.25}],
          "object": {"a": 1, "b": ["x", "y"]}
        }
        """
        let value = try decode(JSONValue.self, sample)
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["null"], .null)
        XCTAssertTrue(object["null"]?.isNull ?? false)
        XCTAssertEqual(object["bool"], .bool(true))
        XCTAssertEqual(object["int"], .int(42))
        XCTAssertEqual(object["double"], .double(3.5))
        XCTAssertEqual(object["string"], .string("你好"))
        XCTAssertEqual(object["string"]?.stringValue, "你好")
        XCTAssertEqual(object["int"]?.intValue, 42)
        XCTAssertEqual(object["int"]?.doubleValue, 42.0)
        XCTAssertNil(object["int"]?.stringValue)
        XCTAssertNil(object["string"]?.intValue)
        XCTAssertNil(object["string"]?.doubleValue)
        XCTAssertEqual(object["bool"]?.boolValue, true)
        XCTAssertNil(object["bool"]?.intValue)
        XCTAssertEqual(value["array"]?.arrayValue?.count, 5)
        XCTAssertEqual(value["array"]?.arrayValue?[0], .int(1))
        XCTAssertEqual(value["array"]?.arrayValue?[1], .string("two"))
        XCTAssertEqual(value["array"]?.arrayValue?[2], .bool(false))
        XCTAssertEqual(value["array"]?.arrayValue?[3], .null)
        XCTAssertEqual(value["array"]?.arrayValue?[4]["nested"], .double(2.25))
        XCTAssertEqual(value["object"]?["b"]?.arrayValue, [.string("x"), .string("y")])
        XCTAssertNil(value["missing"])
        XCTAssertNil(value["string"]?["nested"])

        // Round-trip encode -> decode preserves semantic equality.
        let encoded = try JSONEncoder().encode(value)
        let decoded = try JSONDecoder().decode(JSONValue.self, from: encoded)
        XCTAssertEqual(decoded, value)
        XCTAssertEqual(decoded["object"]?["a"], .int(1))
    }

    func testJSONValueLiterals() throws {
        let stringLiteral: JSONValue = "text"
        XCTAssertEqual(stringLiteral, .string("text"))
        let intLiteral: JSONValue = 7
        XCTAssertEqual(intLiteral, .int(7))
        let boolLiteral: JSONValue = false
        XCTAssertEqual(boolLiteral, .bool(false))
        let nilLiteral: JSONValue = nil
        XCTAssertEqual(nilLiteral, .null)
        let composite: JSONValue = .object(["s": "text", "i": 7, "b": false, "n": nil])
        XCTAssertEqual(composite["s"], .string("text"))
        XCTAssertEqual(composite["i"], .int(7))
        XCTAssertEqual(composite["b"], .bool(false))
        XCTAssertEqual(composite["n"], .null)

        let encoded = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(JSONValue.int(9)),
            options: [.fragmentsAllowed]
        ) as? Int
        XCTAssertEqual(encoded, 9)
        let stringValue = String(decoding: try JSONEncoder().encode(JSONValue.string("hi")), as: UTF8.self)
        XCTAssertEqual(stringValue, "\"hi\"")
        let nullValue = String(decoding: try JSONEncoder().encode(JSONValue.null), as: UTF8.self)
        XCTAssertEqual(nullValue, "null")
        let doubleValue = try JSONDecoder().decode(JSONValue.self, from: Data("2.5".utf8))
        XCTAssertEqual(doubleValue, .double(2.5))
    }
}
