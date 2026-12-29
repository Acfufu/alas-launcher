import XCTest
@testable import AlasCore

final class Phase2SupportTests: XCTestCase {
    // MARK: InstanceNameValidator (parity with bridge validate_instance_name)

    func testValidNames() {
        for name in ["alas2", "second", "小号 1", "fleet-a_01", "My Instance", "端游"] {
            XCTAssertNil(InstanceNameValidator.validate(name), "expected \(name) to be legal")
        }
    }

    func testEmptyAndWhitespace() {
        XCTAssertEqual(InstanceNameValidator.validate(""), "Empty name")
        XCTAssertNotNil(InstanceNameValidator.validate(" alas"))
        XCTAssertNotNil(InstanceNameValidator.validate("alas "))
        XCTAssertNotNil(InstanceNameValidator.validate("alas\n"))
    }

    func testInvalidCharacters() {
        for bad in ["a/b", "a\\b", "a:b", "a*b", "a?b", "a\"b", "a<b", "a>b", "a|b", "a\u{0000}b", "a\u{001F}b", "a\u{007F}b"] {
            XCTAssertEqual(
                InstanceNameValidator.validate(bad),
                "Invalid characters in name: \(bad)",
                "expected \(bad.debugDescription) to be rejected"
            )
        }
    }

    func testPathTraversalAndDots() {
        for bad in [".", "..", ".hidden", "a..b", "name.mod"] {
            XCTAssertNotNil(InstanceNameValidator.validate(bad), "expected \(bad) rejected")
        }
        // Dot anywhere is rejected by the server (mod-bridge layout collision).
        XCTAssertEqual(InstanceNameValidator.validate("v1.2"), "Invalid characters in name: v1.2")
    }

    func testTemplateReserved() {
        XCTAssertEqual(InstanceNameValidator.validate("template"), "Reserved name: template")
        XCTAssertEqual(InstanceNameValidator.validate("template2"), "Reserved name: template")
        XCTAssertTrue(InstanceNameValidator.isTemplateName("template"))
        XCTAssertTrue(InstanceNameValidator.isTemplateName("template-mods"))
        XCTAssertTrue(InstanceNameValidator.isProtected("template"))
        XCTAssertTrue(InstanceNameValidator.isTemplateName("templates"))
        XCTAssertFalse(InstanceNameValidator.isProtected("alas"))
    }

    func testMaxLength() {
        let ok = String(repeating: "a", count: 64)
        let tooLong = String(repeating: "b", count: 65)
        XCTAssertNil(InstanceNameValidator.validate(ok))
        XCTAssertEqual(InstanceNameValidator.validate(tooLong), "Name too long (max 64 characters)")
    }

    func testNormalized() {
        XCTAssertEqual(InstanceNameValidator.normalized("  alas2 \n"), "alas2")
        XCTAssertEqual(InstanceNameValidator.normalized("   "), "")
    }

    // MARK: MCPClientConfig

    func testMCPConfigurationJSONShape() throws {
        let json = MCPClientConfig.configurationJSON(
            serverPath: "/Applications/AlasDev.app/Contents/Resources/mcp/mcp_server.py",
            runtimeJSONPath: "/Users/example/Library/Application Support/Alas-Dev/state/runtime.json"
        )
        let data = Data(json.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        let alas = try XCTUnwrap(servers["alas"] as? [String: Any])
        XCTAssertEqual(alas["command"] as? String, "python3")
        let args = try XCTUnwrap(alas["args"] as? [String])
        XCTAssertEqual(args.count, 3)
        XCTAssertEqual(args[0], "/Applications/AlasDev.app/Contents/Resources/mcp/mcp_server.py")
        XCTAssertEqual(args[1], "--runtime-json")
        XCTAssertEqual(args[2], "/Users/example/Library/Application Support/Alas-Dev/state/runtime.json")
        // Deterministic output.
        XCTAssertEqual(
            json,
            MCPClientConfig.configurationJSON(
                serverPath: "/Applications/AlasDev.app/Contents/Resources/mcp/mcp_server.py",
                runtimeJSONPath: "/Users/example/Library/Application Support/Alas-Dev/state/runtime.json"
            )
        )
        // Slashes are not escaped.
        XCTAssertTrue(json.contains("/Applications/AlasDev.app"))
    }

    func testMCPConfigurationCustomExecutableAndName() throws {
        let json = MCPClientConfig.configurationJSON(
            serverPath: "/x/mcp_server.py",
            runtimeJSONPath: "/y/runtime.json",
            pythonExecutable: "/opt/homebrew/bin/python3.13",
            serverName: "alas-dev"
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        let servers = try XCTUnwrap(object["mcpServers"] as? [String: Any])
        let entry = try XCTUnwrap(servers["alas-dev"] as? [String: Any])
        XCTAssertEqual(entry["command"] as? String, "/opt/homebrew/bin/python3.13")
        XCTAssertNil(servers["alas"])
    }
}
