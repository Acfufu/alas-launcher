import Foundation
import AppKit
import AlasCore

/// Ephemeral event surfaced in the Notch Dynamic Island HUD when enabled.
struct IslandBannerEvent: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let subtitle: String
    let tone: AlasSemanticTone
    let symbol: String
    let timestamp = Date()
}

extension AppModel {
    // MARK: Appearance & Material Controls

    func applyCurrentApplicationAppearance() {
        AlasWindowChromeConfigurator.syncApplicationAppearance(settings.appearanceMode)
    }

    func cycleAppearanceMode() {
        let next = settings.appearanceMode.next
        updateSettings { $0.appearanceMode = next }
    }

    func setAppearanceMode(_ mode: AppAppearanceMode) {
        updateSettings { $0.appearanceMode = mode }
    }

    func setBackgroundMaterial(_ material: AppBackgroundMaterial) {
        updateSettings { $0.backgroundMaterial = material }
    }

    // MARK: Workspace Split Layout Controls

    var workspaceSplitMode: WorkspaceSplitMode {
        settings.workspaceLayout.mode
    }

    func setWorkspaceSplitMode(_ mode: WorkspaceSplitMode) {
        let wasSplit = settings.workspaceLayout.mode.isSplit
        updateSettings { current in
            var layout = current.workspaceLayout
            layout.mode = mode
            layout.focusedSlotID = min(max(layout.focusedSlotID, 0), max(0, mode.paneCount - 1))
            // Auto-assign distinct instances when entering multi-pane mode with >=2 instances
            if !wasSplit, mode.isSplit, instances.count > 1 {
                for idx in 0..<min(mode.paneCount, instances.count) {
                    if layout.slots[idx].instanceName == nil {
                        layout.slots[idx].instanceName = instances[idx].name
                    }
                }
            }
            current.workspaceLayout = layout
        }
        if mode.isSplit {
            Task { await refreshAllWorkspaceSchedulers() }
        } else if selectedSection != .emulators {
            stopScreenPreview()
        }
    }

    func updateWorkspaceSlot(_ slotID: Int, _ mutate: (inout WorkspacePaneSlot) -> Void) {
        guard (0..<WorkspaceLayoutConfig.slotCount).contains(slotID) else { return }
        updateSettings { current in
            var layout = current.workspaceLayout
            var slots = WorkspaceLayoutConfig.normalizedSlots(layout.slots)
            mutate(&slots[slotID])
            layout.slots = slots
            current.workspaceLayout = layout
        }
        if let bound = settings.workspaceLayout.slots[slotID].instanceName {
            Task { await refreshScheduler(for: bound) }
        }
        syncSplitScreenPreview()
    }

    func focusWorkspaceSlot(_ slotID: Int, syncInstance: Bool = true) {
        let clamped = min(max(slotID, 0), max(0, settings.workspaceLayout.mode.paneCount - 1))
        if settings.workspaceLayout.focusedSlotID != clamped {
            updateSettings { $0.workspaceLayout.focusedSlotID = clamped }
        }
        if syncInstance,
           let slot = settings.workspaceLayout.slots.first(where: { $0.id == clamped }),
           let bound = slot.instanceName,
           bound != selectedInstance,
           instances.contains(where: { $0.name == bound }) {
            selectInstance(bound)
        }
    }

    func resolvedInstanceName(for slot: WorkspacePaneSlot) -> String {
        if let explicit = slot.instanceName,
           instances.contains(where: { $0.name == explicit }) {
            return explicit
        }
        return selectedInstance
    }

    func syncSplitScreenPreview() {
        guard settings.workspaceLayout.mode.isSplit else { return }
        let previewSlot = settings.workspaceLayout.visibleSlots.first { $0.contentKind == .emulatorPreview }
        guard let previewSlot else {
            if selectedSection != .emulators {
                stopScreenPreview()
            }
            return
        }
        guard let avds = fleetSnapshot?.avds else { return }
        let target: AvdStatus?
        if let wanted = previewSlot.avdName {
            target = avds.first(where: { $0.name == wanted && $0.running })
        } else {
            target = avds.first(where: { $0.running })
        }
        guard let avd = target else {
            stopScreenPreview()
            return
        }
        if screenCaptureState.avd != avd.name {
            Task { await startScreenPreviewIfNeeded(for: avd) }
        }
    }

    func startScreenPreviewIfNeeded(for avd: AvdStatus) async {
        guard avd.running else { return }
        if screenCaptureState.avd == avd.name { return }
        await toggleScreenPreview(for: avd)
    }

    // MARK: Multi-Instance Scheduler & Tail Log Cache

    func schedulerSnapshot(for instanceName: String) -> SchedulerSnapshot? {
        if instanceName == selectedInstance {
            return scheduler ?? schedulerByInstance[instanceName]
        }
        return schedulerByInstance[instanceName]
    }

    func instanceSummary(named instanceName: String) -> InstanceSummary? {
        instances.first(where: { $0.name == instanceName })
    }

    func tailLines(for instanceName: String, limit: Int = 120) -> [LogLine] {
        _ = tailLogRevision
        let all: [LogLine]
        if instanceName == selectedInstance {
            all = logStore.snapshot(.all)
        } else {
            all = instanceTailLogs[instanceName]?.filtered(.all) ?? []
        }
        if all.count <= limit { return all }
        return Array(all.suffix(limit))
    }

    func appendInstanceTailLog(_ line: LogLine, instanceName: String) {
        var ring = instanceTailLogs[instanceName] ?? LogRingBuffer(capacity: 300)
        ring.append(line)
        instanceTailLogs[instanceName] = ring
        tailLogRevision &+= 1
    }

    func refreshScheduler(for instanceName: String) async {
        guard let client else { return }
        if instanceName == selectedInstance {
            await refreshScheduler()
            if let current = scheduler {
                schedulerByInstance[instanceName] = current
            }
            return
        }
        do {
            let snapshot = try await client.schedulerSnapshot(instance: instanceName)
            schedulerByInstance[instanceName] = snapshot
        } catch {
            // Non-fatal background refresh for secondary split panes.
        }
    }

    func refreshAllWorkspaceSchedulers() async {
        let targets = Set(
            settings.workspaceLayout.visibleSlots.map { resolvedInstanceName(for: $0) }
        )
        for name in targets {
            await refreshScheduler(for: name)
        }
    }

    func startScheduler(for instanceName: String) async {
        if instanceName == selectedInstance {
            await startScheduler()
            return
        }
        guard let client else { return }
        guard !schedulerActionBusy else { return }
        schedulerActionBusy = true
        lastActionError = nil
        defer { schedulerActionBusy = false }
        schedulerRecoveryTracker.markManualStart(instance: instanceName)
        do {
            _ = try await client.startInstance(name: instanceName, function: "scheduler")
            await refreshInstances()
            await refreshScheduler(for: instanceName)
        } catch {
            lastActionError = Self.describe(error)
        }
    }

    func stopScheduler(for instanceName: String) async {
        if instanceName == selectedInstance {
            await stopScheduler()
            return
        }
        guard let client else { return }
        guard !schedulerActionBusy else { return }
        schedulerActionBusy = true
        lastActionError = nil
        defer { schedulerActionBusy = false }
        schedulerRecoveryTracker.markManualStop(instance: instanceName)
        do {
            _ = try await client.stopInstance(name: instanceName, function: nil)
            await refreshInstances()
            await refreshScheduler(for: instanceName)
        } catch {
            lastActionError = Self.describe(error)
        }
    }

    // MARK: Notch Island Event Pulses

    func postIslandEvent(
        title: String,
        subtitle: String,
        tone: AlasSemanticTone,
        symbol: String,
        kind: IslandTransientKind = .lifecycle,
        dedupeKey: String? = nil,
        instanceName: String? = nil,
        opensLogs: Bool = false
    ) {
        let event = IslandBannerEvent(
            title: title,
            subtitle: subtitle,
            tone: tone,
            symbol: symbol
        )
        activeIslandEvent = event
        let islandTone: IslandTone = {
            switch tone {
            case .neutral: return .neutral
            case .accent: return .accent
            case .info: return .info
            case .success: return .success
            case .warning: return .warning
            case .destructive: return .destructive
            }
        }()
        let transient = IslandTransientEvent(
            id: event.id,
            dedupeKey: dedupeKey ?? "\(kind.rawValue):\(title)",
            kind: kind,
            title: title,
            subtitle: subtitle,
            symbol: symbol,
            tone: islandTone,
            instanceName: instanceName,
            opensLogs: opensLogs
        )
        CompanionOverlayCoordinator.shared.postIslandTransient(transient)
        islandEventClearTask?.cancel()
        islandEventClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(kind.defaultDuration))
            guard !Task.isCancelled, let self, self.activeIslandEvent?.id == event.id else { return }
            self.activeIslandEvent = nil
        }
    }

    func syncIslandPersistentActivity() {
        CompanionOverlayCoordinator.shared.syncIslandPersistentActivity()
    }
}
