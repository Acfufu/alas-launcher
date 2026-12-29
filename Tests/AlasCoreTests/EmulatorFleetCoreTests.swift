import XCTest
@testable import AlasCore

final class EmulatorFleetCoreTests: XCTestCase {
    // MARK: ControlTier

    func testControlTierStrictOrderAndCapabilities() {
        XCTAssertEqual(ControlTier.allCases, [.readonly, .manual, .selfheal])
        XCTAssertTrue(ControlTier.readonly < ControlTier.manual)
        XCTAssertTrue(ControlTier.manual < ControlTier.selfheal)
        XCTAssertTrue(ControlTier.readonly < ControlTier.selfheal)
        XCTAssertFalse(ControlTier.selfheal < ControlTier.manual)

        XCTAssertFalse(ControlTier.readonly.allowsManualControl)
        XCTAssertFalse(ControlTier.readonly.allowsSelfHeal)
        XCTAssertTrue(ControlTier.manual.allowsManualControl)
        XCTAssertFalse(ControlTier.manual.allowsSelfHeal)
        XCTAssertTrue(ControlTier.selfheal.allowsManualControl)
        XCTAssertTrue(ControlTier.selfheal.allowsSelfHeal)

        XCTAssertEqual(ControlTier(.readonly), .readonly)
        XCTAssertEqual(ControlTier(.manual), .manual)
        XCTAssertEqual(ControlTier(.selfheal), .selfheal)
        XCTAssertEqual(ControlTier.selfheal.settingsTier, .selfheal)
        XCTAssertEqual(ControlTier(id: "selfheal"), .selfheal)
        XCTAssertNil(ControlTier(id: "admin"))
        XCTAssertEqual(ControlTier.readonly.id, "readonly")
    }

    // MARK: Ports / start block matrix

    func testPinnedPortMapping() {
        XCTAssertEqual(pinnedPort(for: "Azurelane"), 5554)
        XCTAssertEqual(pinnedPort(for: "Arknight"), 5556)
        XCTAssertEqual(pinnedPort(for: "Endfield"), 5558)
        XCTAssertNil(pinnedPort(for: "Other"))
        XCTAssertNil(pinnedPort(for: "azurelane"))
    }

    func testMaaEndExclusionMatrix() {
        XCTAssertEqual(maaEndExemptAVDs, ["Endfield"])

        // Readonly blocks everything regardless of MaaEnd, including Endfield.
        for name in ["Azurelane", "Arknight", "Endfield", "Other"] {
            XCTAssertEqual(startBlockReason(tier: .readonly, name: name, maaendPresent: false), "read-only")
            XCTAssertEqual(startBlockReason(tier: .readonly, name: name, maaendPresent: true), "read-only")
        }
        // Manual / selfheal without MaaEnd allow everything.
        for tier in [ControlTier.manual, .selfheal] {
            for name in ["Azurelane", "Arknight", "Endfield", "Other"] {
                XCTAssertNil(startBlockReason(tier: tier, name: name, maaendPresent: false))
            }
        }
        // MaaEnd present: every AVD blocked except Endfield, on both tiers.
        for tier in [ControlTier.manual, .selfheal] {
            XCTAssertEqual(startBlockReason(tier: tier, name: "Azurelane", maaendPresent: true), "maaend-mutex")
            XCTAssertEqual(startBlockReason(tier: tier, name: "Arknight", maaendPresent: true), "maaend-mutex")
            XCTAssertEqual(startBlockReason(tier: tier, name: "Other", maaendPresent: true), "maaend-mutex")
            XCTAssertNil(startBlockReason(tier: tier, name: "Endfield", maaendPresent: true))
        }
    }

    func testReviveDecisionMatrix() {
        // Tier gates.
        XCTAssertEqual(reviveDecision(tier: .readonly, maaendPresent: false, uptimeBeforeDeath: 9999), .skip)
        XCTAssertEqual(reviveDecision(tier: .manual, maaendPresent: false, uptimeBeforeDeath: 9999), .skip)
        // MaaEnd present skips even selfheal + Endfield (Rust revive_decision has no exemption).
        XCTAssertEqual(reviveDecision(tier: .selfheal, maaendPresent: true, uptimeBeforeDeath: 9999), .skip)
        // 300s breaker boundary.
        XCTAssertEqual(reviveDecision(tier: .selfheal, maaendPresent: false, uptimeBeforeDeath: 0), .halt)
        XCTAssertEqual(reviveDecision(tier: .selfheal, maaendPresent: false, uptimeBeforeDeath: 299.999), .halt)
        XCTAssertEqual(reviveDecision(tier: .selfheal, maaendPresent: false, uptimeBeforeDeath: 300), .revive)
        XCTAssertEqual(reviveDecision(tier: .selfheal, maaendPresent: false, uptimeBeforeDeath: 301), .revive)
        XCTAssertEqual(reviveDecision(tier: .selfheal, maaendPresent: false, uptimeBeforeDeath: 300, minUptime: 10), .revive)
        XCTAssertEqual(reviveDecision(tier: .selfheal, maaendPresent: false, uptimeBeforeDeath: 9, minUptime: 10), .halt)
    }

    // MARK: Launch args / env

    func testBuildLaunchArgsWindowedAndHeadless() {
        let windowed = buildLaunchArgs(name: "Azurelane", headless: false)
        XCTAssertEqual(windowed, [
            "-avd", "Azurelane",
            "-netdelay", "none",
            "-netspeed", "full",
            "-no-snapstorage",
            "-port", "5554",
        ])
        XCTAssertFalse(windowed.contains("-no-window"))

        let headless = buildLaunchArgs(name: "Azurelane", headless: true)
        XCTAssertEqual(headless, [
            "-avd", "Azurelane",
            "-netdelay", "none",
            "-netspeed", "full",
            "-no-snapstorage",
            "-no-window", "-feature", "GuestAngle",
            "-port", "5554",
        ])
        let headlessIndex = headless.firstIndex(of: "-no-window")
        let featureIndex = headless.firstIndex(of: "-feature")
        XCTAssertNotNil(headlessIndex)
        XCTAssertNotNil(featureIndex)
        if let h = headlessIndex, let f = featureIndex {
            XCTAssertTrue(h < f)
            XCTAssertEqual(headless[f + 1], "GuestAngle")
        }

        XCTAssertEqual(buildLaunchArgs(name: "Other", headless: false), [
            "-avd", "Other",
            "-netdelay", "none",
            "-netspeed", "full",
            "-no-snapstorage",
        ])
        XCTAssertEqual(buildLaunchArgs(name: "Endfield", headless: true), [
            "-avd", "Endfield",
            "-netdelay", "none",
            "-netspeed", "full",
            "-no-snapstorage",
            "-no-window", "-feature", "GuestAngle",
            "-port", "5558",
        ])
        XCTAssertEqual(buildLaunchArgs(name: "Arknight", headless: false).suffix(2), ["-port", "5556"])
    }

    func testMoltenVKEnvironmentPinning() {
        let sdk = URL(fileURLWithPath: "/tmp/fake-sdk", isDirectory: true)
        let env = EmulatorEnvironment(
            sdkRoot: sdk,
            avdHome: URL(fileURLWithPath: "/tmp/fake-avd", isDirectory: true)
        )
        let withICD = EmulatorLaunch.environment(for: env, fileExists: { _ in true })
        XCTAssertEqual(withICD["ANDROID_EMU_VK_SELECT_ICD"], "moltenvk")
        XCTAssertEqual(
            withICD["VK_ICD_FILENAMES"],
            "/tmp/fake-sdk/emulator/lib64/vulkan/MoltenVK_icd.json"
        )
        let withoutICD = EmulatorLaunch.environment(for: env, fileExists: { _ in false })
        XCTAssertEqual(withoutICD["ANDROID_EMU_VK_SELECT_ICD"], "moltenvk")
        XCTAssertNil(withoutICD["VK_ICD_FILENAMES"])
        // The manifest path is checked at the exact layout the emulator ships.
        XCTAssertEqual(env.moltenVKICDURL.path, "/tmp/fake-sdk/emulator/lib64/vulkan/MoltenVK_icd.json")
        XCTAssertEqual(EmulatorLaunch.arguments(name: "Azurelane", headless: true), buildLaunchArgs(name: "Azurelane", headless: true))
    }

    // MARK: Process parsing

    func testMaaEndPrefixDetection() {
        XCTAssertTrue(isMaaEndLine("/Applications/MaaEnd.app/Contents/MacOS/MaaEnd --serve"))
        XCTAssertTrue(isMaaEndLine("/Applications/MaaEnd.app/"))
        XCTAssertFalse(isMaaEndLine(" /Applications/MaaEnd.app/Contents/MacOS/MaaEnd"))
        XCTAssertFalse(isMaaEndLine("/Applications/MaaEnd.app"))
        XCTAssertFalse(isMaaEndLine("/Users/x/Applications/MaaEnd.app/Contents/MacOS/MaaEnd"))
        XCTAssertFalse(isMaaEndLine("/Applications/AzurLaneAutoScript.app/Contents/MacOS/ALAS"))
        XCTAssertFalse(isMaaEndLine("grep /Applications/MaaEnd.app/"))
    }

    func testParseQemuLineWindowedHeadlessAndPort() {
        let windowed = parseQemuLine(
            "/Users/x/sdk/emulator/qemu-system-aarch64 -avd Azurelane -port 5554 -netdelay none"
        )
        XCTAssertEqual(windowed?.avd, "Azurelane")
        XCTAssertEqual(windowed?.process.headless, false)
        XCTAssertEqual(windowed?.process.port, 5554)
        XCTAssertEqual(windowed?.process.pid, nil)
        XCTAssertEqual(windowed?.process.mode, .windowed)

        let noWindow = parseQemuLine(
            "/Users/x/sdk/emulator/qemu-system-aarch64 -avd Arknight -port 5556 -no-window -feature GuestAngle"
        )
        XCTAssertEqual(noWindow?.avd, "Arknight")
        XCTAssertEqual(noWindow?.process.headless, true)
        XCTAssertEqual(noWindow?.process.port, 5556)
        XCTAssertEqual(noWindow?.process.mode, .headless)

        let noWindowUnderscore = parseQemuLine(
            "/Users/x/sdk/emulator/qemu-system-x86_64 -avd Endfield -no_window"
        )
        XCTAssertEqual(noWindowUnderscore?.avd, "Endfield")
        XCTAssertEqual(noWindowUnderscore?.process.headless, true)
        XCTAssertNil(noWindowUnderscore?.process.port)

        // argv[0] containing "-headless" marks headless too.
        let argvHeadless = parseQemuLine(
            "/opt/qemu-system-aarch64-headless -avd Foo -port 5599"
        )
        XCTAssertEqual(argvHeadless?.process.headless, true)
        XCTAssertEqual(argvHeadless?.process.port, 5599)

        // First token must contain qemu-system; option-looking tokens later don't count.
        XCTAssertNil(parseQemuLine("/bin/zsh -c grep qemu-system -avd Azurelane"))
        XCTAssertNil(parseQemuLine("grep qemu-system -avd Azurelane"))
        XCTAssertNil(parseQemuLine("/bin/ps axww -o command="))
        // Missing -avd, trailing -avd, invalid port.
        XCTAssertNil(parseQemuLine("/Users/x/qemu-system-aarch64 -port 5554"))
        XCTAssertNil(parseQemuLine("/Users/x/qemu-system-aarch64 -avd"))
        let badPort = parseQemuLine("/Users/x/qemu-system-aarch64 -avd Azurelane -port notaport")
        XCTAssertEqual(badPort?.avd, "Azurelane")
        XCTAssertNil(badPort?.process.port)
        let hugePort = parseQemuLine("/Users/x/qemu-system-aarch64 -avd Azurelane -port 70000")
        XCTAssertNil(hugePort?.process.port)
    }

    func testParsePSLineWithAndWithoutPID() {
        let withPID = parsePSLine(
            "  4242 /Users/x/sdk/emulator/qemu-system-aarch64 -avd Azurelane -port 5554 -no-window"
        )
        XCTAssertEqual(withPID?.avd, "Azurelane")
        XCTAssertEqual(withPID?.process.pid, 4242)
        XCTAssertEqual(withPID?.process.port, 5554)
        XCTAssertEqual(withPID?.process.headless, true)

        let bare = parsePSLine(
            "/Users/x/sdk/emulator/qemu-system-aarch64 -avd Arknight -port 5556"
        )
        XCTAssertEqual(bare?.avd, "Arknight")
        XCTAssertNil(bare?.process.pid)

        let split = splitPIDAndCommand("  123 /bin/sh foo")
        XCTAssertEqual(split.pid, 123)
        XCTAssertEqual(split.command, "/bin/sh foo")
        let noPID = splitPIDAndCommand("/bin/sh 123 foo")
        XCTAssertNil(noPID.pid)
        XCTAssertEqual(noPID.command, "/bin/sh 123 foo")
    }

    func testParseEmulatorProcessLinesSinglePassExtractsAll() {
        let lines = [
            "  900 /Applications/MaaEnd.app/Contents/MacOS/MaaEnd --serve",
            " 1001 /Users/x/sdk/emulator/qemu-system-aarch64 -avd Azurelane -port 5554 -no-window",
            " 1002 /Users/x/sdk/emulator/qemu-system-aarch64 -avd Arknight -port 5556",
            " 1003 /Applications/MaaEnd.app/Contents/MacOS/helper",
            " 1004 /usr/bin/python3 -c print('qemu-system -avd Fake')",
            " 1005 /Users/x/sdk/emulator/qemu-system-aarch64 -avd Endfield -port 5558 -no_window",
        ]
        let scan = parseEmulatorProcessLines(lines)
        XCTAssertTrue(scan.maaendPresent)
        XCTAssertEqual(Set(scan.running.keys), ["Azurelane", "Arknight", "Endfield"])
        XCTAssertEqual(scan.running["Azurelane"]?.headless, true)
        XCTAssertEqual(scan.running["Azurelane"]?.port, 5554)
        XCTAssertEqual(scan.running["Azurelane"]?.pid, 1001)
        XCTAssertEqual(scan.running["Arknight"]?.headless, false)
        XCTAssertEqual(scan.running["Arknight"]?.port, 5556)
        XCTAssertEqual(scan.running["Endfield"]?.headless, true)
        XCTAssertEqual(scan.running["Endfield"]?.pid, 1005)

        let bareScan = parseEmulatorProcessLines([
            "/Applications/MaaEnd.app/Contents/MacOS/MaaEnd",
            "/Users/x/sdk/emulator/qemu-system-aarch64 -avd Azurelane -port 5554",
        ])
        XCTAssertTrue(bareScan.maaendPresent)
        XCTAssertEqual(bareScan.running["Azurelane"]?.pid, nil)
    }

    func testParseAdbDevicesFiltersToEmulatorOnlineOnly() {
        let output = """
        List of devices attached
        emulator-5554\tdevice
        emulator-5556\tdevice
        emulator-5558\toffline
        emulator-5560\tunauthorized
        R58M12345\tdevice
        emulator-5562\tdevice product:foo model:bar

        """
        XCTAssertEqual(
            parseAdbDevices(output),
            ["emulator-5554", "emulator-5556", "emulator-5562"]
        )
        XCTAssertEqual(parseAdbDevices("List of devices attached\n"), [])
        XCTAssertEqual(parseAdbDevices("no header\nemulator-5554 device\n"), [])
    }

    func testParseEmuAvdName() {
        XCTAssertEqual(parseEmuAvdName("Azurelane\nOK\n"), "Azurelane")
        XCTAssertEqual(parseEmuAvdName("  avd name: Arknight \r\nOK\r\n"), "Arknight")
        XCTAssertEqual(parseEmuAvdName("\n\nEndfield\nOK\n"), "Endfield")
        XCTAssertNil(parseEmuAvdName("KO: unknown command\n"))
        XCTAssertNil(parseEmuAvdName("OK\n"))
        XCTAssertNil(parseEmuAvdName(""))
        XCTAssertNil(parseEmuAvdName("  \n\t\n"))
    }

    func testShellProbeClassification() {
        XCTAssertFalse(classifyShellProbe(nil))
        XCTAssertFalse(classifyShellProbe(""))
        XCTAssertFalse(classifyShellProbe("not ok\n"))
        XCTAssertFalse(classifyShellProbe("okay\n"))
        XCTAssertFalse(classifyShellProbe("KO: closed\n"))
        XCTAssertTrue(classifyShellProbe("ok\n"))
        XCTAssertTrue(classifyShellProbe("  ok  \r\n"))
        XCTAssertTrue(classifyShellProbe("banner\nok\ntrailer\n"))
    }

    func testStuckDecisionStateMachine() {
        var fails: UInt8 = 0
        var fired = false
        // nil keeps state.
        XCTAssertFalse(stuckDecision(probeOK: nil, failStreak: &fails, fired: &fired))
        XCTAssertEqual(fails, 0)
        XCTAssertFalse(stuckDecision(probeOK: false, failStreak: &fails, fired: &fired))
        XCTAssertEqual(fails, 1)
        XCTAssertFalse(fired)
        // Second consecutive failure fires once.
        XCTAssertTrue(stuckDecision(probeOK: false, failStreak: &fails, fired: &fired))
        XCTAssertEqual(fails, 2)
        XCTAssertTrue(fired)
        // Further failures do not re-fire.
        XCTAssertFalse(stuckDecision(probeOK: false, failStreak: &fails, fired: &fired))
        XCTAssertEqual(fails, 3)
        XCTAssertTrue(fired)
        // nil preserves latch/streak.
        XCTAssertFalse(stuckDecision(probeOK: nil, failStreak: &fails, fired: &fired))
        XCTAssertEqual(fails, 3)
        XCTAssertTrue(fired)
        // Success resets and re-arms.
        XCTAssertFalse(stuckDecision(probeOK: true, failStreak: &fails, fired: &fired))
        XCTAssertEqual(fails, 0)
        XCTAssertFalse(fired)
        // Re-arms: two failures fire again.
        XCTAssertFalse(stuckDecision(probeOK: false, failStreak: &fails, fired: &fired))
        XCTAssertTrue(stuckDecision(probeOK: false, failStreak: &fails, fired: &fired))
        // Saturation at UInt8.max does not overflow or re-fire.
        var satFails = UInt8.max
        var satFired = false
        XCTAssertTrue(stuckDecision(probeOK: false, failStreak: &satFails, fired: &satFired))
        XCTAssertEqual(satFails, UInt8.max)
        XCTAssertFalse(stuckDecision(probeOK: false, failStreak: &satFails, fired: &satFired))
        XCTAssertEqual(satFails, UInt8.max)
    }

    func testEnvironmentDetectionPriority() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let withHome = EmulatorEnvironment.detect(
            environment: ["ANDROID_HOME": "/sdk/home", "ANDROID_SDK_ROOT": "/sdk/root", "ANDROID_AVD_HOME": "/avd/custom"],
            homeDirectory: home
        )
        XCTAssertEqual(withHome.sdkRoot.path, "/sdk/home")
        XCTAssertEqual(withHome.avdHome.path, "/avd/custom")
        XCTAssertEqual(withHome.adbURL.path, "/sdk/home/platform-tools/adb")
        XCTAssertEqual(withHome.emulatorURL.path, "/sdk/home/emulator/emulator")
        XCTAssertEqual(withHome.moltenVKICDURL.path, "/sdk/home/emulator/lib64/vulkan/MoltenVK_icd.json")

        let withRoot = EmulatorEnvironment.detect(
            environment: ["ANDROID_SDK_ROOT": "/sdk/root"],
            homeDirectory: home
        )
        XCTAssertEqual(withRoot.sdkRoot.path, "/sdk/root")
        XCTAssertEqual(withRoot.avdHome.path, "/Users/tester/.android/avd")

        let fallback = EmulatorEnvironment.detect(
            environment: ["HOME": "/Users/home-env"],
            homeDirectory: home
        )
        XCTAssertEqual(fallback.sdkRoot.path, "/Users/home-env/Library/Android/sdk")
        XCTAssertEqual(fallback.avdHome.path, "/Users/home-env/.android/avd")

        let detected = EmulatorEnvironment.detect(environment: [:], homeDirectory: home)
        XCTAssertEqual(detected.sdkRoot.path, "/Users/tester/Library/Android/sdk")
    }

    func testDefaultPolicyAndErrorCodes() {
        let policy = EmulatorFleetPolicy.default
        XCTAssertEqual(policy.minUptime, 300)
        XCTAssertEqual(policy.pollInterval, 15)
        XCTAssertEqual(policy.stuckBootGrace, 120)
        XCTAssertEqual(policy.stuckProbeTimeout, 5)
        XCTAssertEqual(policy.probeTimeout, 5)
        XCTAssertEqual(policy.emuKillTimeout, 10)
        XCTAssertEqual(policy.expectedStopTTL, 60)
        XCTAssertEqual(policy.switchStopTimeout, 20)
        XCTAssertEqual(policy.switchStopPoll, 0.3, accuracy: 0.0001)
        XCTAssertEqual(policy.switchPostExitSettle, 0.3, accuracy: 0.0001)

        XCTAssertEqual(EmulatorFleetError.busy.code, "busy")
        XCTAssertEqual(EmulatorFleetError.readOnly.code, "read-only")
        XCTAssertEqual(EmulatorFleetError.maaendMutex.code, "maaend-mutex")
        XCTAssertEqual(EmulatorFleetError.noSuchAVD.code, "no-such-avd")
        XCTAssertEqual(EmulatorFleetError.emulatorBinaryMissing.code, "emulator-binary-missing")
        XCTAssertEqual(EmulatorFleetError.alreadyRunning.code, "already-running")
        XCTAssertEqual(EmulatorFleetError.notRunning.code, "not-running")
        XCTAssertEqual(EmulatorFleetError.notReady.code, "not-ready")
        XCTAssertEqual(EmulatorFleetError.alreadyInMode.code, "already-in-mode")
        XCTAssertEqual(EmulatorFleetError.quickSwitchDisabled.code, "quick-switch-disabled")
        XCTAssertEqual(EmulatorFleetError.adbFailed.code, "adb-failed")
        XCTAssertEqual(EmulatorFleetError.stopTimeout.code, "stop-timeout")
        XCTAssertEqual(EmulatorFleetError.spawnFailed("x").code, "spawn-failed")
    }
}
