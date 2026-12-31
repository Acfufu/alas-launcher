import SwiftUI
import AlasCore

struct UpdatesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let error = model.lastActionError {
                    banner(icon: "exclamationmark.triangle.fill", tint: .red, message: error)
                }
                statusCard
                updateProgressCard
                patchQueueCard
                resultCard
                diagnosticsCard
            }
            .padding(20)
            .frame(maxWidth: 1080, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            model.refreshLocalUpdateInfo()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Updates")
                    .font(.largeTitle.weight(.semibold))
                Text("Upstream sync, patch bundle and conflict diagnostics")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await model.runManualUpdate() }
            } label: {
                HStack(spacing: 6) {
                    if model.isSyncing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    Text(model.isSyncing ? "Updating…" : "Update Now")
                }
            }
            .buttonStyle(.glassProminent)
            .disabled(model.isSyncing || model.phase.isBusy)
            .help(model.phase.isBusy ? "Wait for the engine to finish starting" : "Pull upstream, apply patches and restart the bridge")
        }
    }

    // MARK: Status

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Upstream Status", systemImage: "network")
                    .font(.headline)
                Spacer()
                appliedBadge
            }
            HStack(alignment: .top, spacing: 26) {
                stat("Current upstream SHA", UIFormat.shaShort(model.health?.upstreamSHA ?? model.syncState.lastGoodSHA, length: 16))
                stat("Last good SHA", UIFormat.shaShort(model.syncState.lastGoodSHA, length: 16))
                stat("Bridge upstream SHA", UIFormat.shaShort(model.health?.upstreamSHA, length: 16))
                stat("Last sync", UIFormat.timestamp(model.lastSyncFinishedAt ?? model.lastSyncStateFileDate))
                stat("Upstream dir", model.paths.upstreamDir.path, mono: false)
            }
            if let health = model.health {
                Divider()
                HStack(spacing: 14) {
                    infoChip("Bridge", health.status)
                    infoChip("Version", health.version)
                    infoChip("OCR", health.ocrBackend ?? "—")
                    if let port = health.port { infoChip("Port", "\(port)") }
                    if let uptime = health.uptimeSeconds {
                        infoChip("Uptime", String(format: String(localized: LocalizedStringResource("%.0fs", locale: locale)), uptime))
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private var appliedBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: model.patchesApplied ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
            Text(model.patchesApplied ? "Patches applied" : "Patches not confirmed")
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(model.patchesApplied ? Color.green : Color.orange)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background((model.patchesApplied ? Color.green : Color.orange).opacity(0.14), in: Capsule())
    }

    // MARK: Progress

    @ViewBuilder
    private var updateProgressCard: some View {
        if model.isSyncing || model.phase.isBusy || syncPhaseIsInteresting {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if model.isSyncing || model.phase.isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    Text(progressTitle)
                        .font(.headline)
                }
                if let progress = model.syncProgress {
                    Text(progress.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text(phaseLabel(progress.phase))
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                } else if model.phase.isBusy {
                    Text(model.phase.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if model.isSyncing {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
        }
    }

    private var syncPhaseIsInteresting: Bool {
        guard let progress = model.syncProgress else { return false }
        if case .finished = progress.phase { return false }
        return progress.phase != .idle
    }

    private var progressTitle: String {
        if model.isSyncing { return String(localized: LocalizedStringResource("Updating…", locale: locale)) }
        if model.phase.isBusy { return model.phase.message }
        return String(localized: LocalizedStringResource("Sync progress", locale: locale))
    }

    private func phaseLabel(_ phase: SyncPhase) -> String {
        switch phase {
        case .idle: return String(localized: LocalizedStringResource("idle", locale: locale))
        case .checking: return String(localized: LocalizedStringResource("checking", locale: locale))
        case .fetching: return String(localized: LocalizedStringResource("fetching", locale: locale))
        case .resolvingCandidate: return String(localized: LocalizedStringResource("resolving candidate", locale: locale))
        case .resetting(let sha): return String(localized: LocalizedStringResource("resetting to \(sha.prefix(10))", locale: locale))
        case .applyingPatch(let file, let index, let total): return String(localized: LocalizedStringResource("applying patch \(index)/\(total): \(file)", locale: locale))
        case .copyingOverlay(let count): return String(localized: LocalizedStringResource("copying overlay (\(count) files)", locale: locale))
        case .runningSmoke: return String(localized: LocalizedStringResource("running import smoke", locale: locale))
        case .committing(let sha): return String(localized: LocalizedStringResource("committing \(sha.prefix(10))", locale: locale))
        case .rollingBack(let sha): return String(localized: LocalizedStringResource("rolling back to \(sha.prefix(10))", locale: locale))
        case .finished(let result): return String(localized: LocalizedStringResource("finished: \(result.status.rawValue)", locale: locale))
        }
    }

    // MARK: Patch queue

    private var patchQueueCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Patch Series", systemImage: "square.stack.3d.up")
                    .font(.headline)
                Spacer()
                if let hash = model.patchManifestHash {
                    Text("bundle \(hash.prefix(10))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            if let manifestError = model.patchManifestError {
                Label(manifestError, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
            if let manifest = model.patchManifest {
                if let repo = manifest.upstreamRepo, let ref = manifest.upstreamRef {
                    Text("Target: \(repo) @ \(ref)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(manifest.patches.enumerated()), id: \.element.file) { index, entry in
                        HStack(alignment: .top, spacing: 10) {
                            Text(verbatim: "\(index + 1)")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .frame(width: 22, alignment: .trailing)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(entry.id ?? entry.file)
                                        .font(.callout.weight(.medium))
                                    if let status = entry.upstreamStatus, !status.isEmpty {
                                        Text(status)
                                            .font(.caption2)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.primary.opacity(0.08), in: Capsule())
                                    }
                                }
                                Text(entry.file)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                if let summary = entry.summary, !summary.isEmpty {
                                    Text(summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 8)
                            patchStatusBadge(entry)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                if let appliedHash = model.syncState.patchBundleHash {
                    Divider()
                    HStack(spacing: 8) {
                        Image(systemName: model.patchesApplied ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(model.patchesApplied ? .green : .orange)
                        Text(model.patchesApplied
                             ? "Applied bundle hash matches the bundled patch series (\(appliedHash.prefix(10)))."
                             : "Applied bundle hash \(appliedHash.prefix(10)) differs from bundled \(model.patchManifestHash?.prefix(10) ?? "—"). Repair by running Update Now.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("No last-good patch bundle recorded in state/sync.json yet. Run an update to apply the patch series.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func patchStatusBadge(_ entry: PatchManifestEntry) -> some View {
        let isFailed = model.lastSyncResult?.failedPatch == entry.file || model.lastSyncResult?.failedPatch == entry.id
        let text: String
        let tint: Color
        if isFailed {
            text = String(localized: LocalizedStringResource("failed", locale: locale))
            tint = .red
        } else if model.patchesApplied {
            text = String(localized: LocalizedStringResource("applied", locale: locale))
            tint = .green
        } else {
            text = String(localized: LocalizedStringResource("pending", locale: locale))
            tint = .secondary
        }
        return Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
    }

    // MARK: Result

    @ViewBuilder
    private var resultCard: some View {
        if let result = model.lastSyncResult {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: resultIcon(result))
                        .foregroundStyle(resultTint(result))
                    Text("Last Update Result: \(result.status.rawValue)")
                        .font(.headline)
                    Spacer()
                    if let finished = model.lastSyncFinishedAt {
                        Text(UIFormat.timestamp(finished))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(result.message.isEmpty ? String(localized: LocalizedStringResource("No message", locale: locale)) : result.message)
                    .font(.callout)
                    .textSelection(.enabled)
                HStack(spacing: 16) {
                    stat("Candidate", UIFormat.shaShort(result.candidateSHA, length: 16))
                    stat("Last good", UIFormat.shaShort(result.lastGoodSHA, length: 16))
                    stat("Patches applied", result.appliedPatches.isEmpty ? "—" : result.appliedPatches.joined(separator: ", "))
                }
                if result.succeeded && result.status == .updated {
                    Label("Bridge was restarted on the updated upstream. Reload task settings if the schema changed.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
        }
    }

    private func resultIcon(_ result: SyncResult) -> String {
        switch result.status {
        case .upToDate: return "checkmark.circle.fill"
        case .updated: return "arrow.up.circle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private func resultTint(_ result: SyncResult) -> Color {
        switch result.status {
        case .upToDate: return .green
        case .updated: return .blue
        case .failed: return .red
        }
    }

    // MARK: Conflict diagnostics

    @ViewBuilder
    private var diagnosticsCard: some View {
        if let result = model.lastSyncResult,
           result.status == .failed || result.failedPatch != nil || result.rollback != .notNeeded {
            VStack(alignment: .leading, spacing: 12) {
                Label("Conflict Diagnostics", systemImage: "stethoscope")
                    .font(.headline)
                if let failedPatch = result.failedPatch {
                    diagnosticRow("Failed patch", failedPatch, tint: .red)
                }
                if let error = result.error {
                    diagnosticRow("Error", error.errorDescription ?? String(describing: error), tint: .red)
                    if let patchName = error.patchName, patchName != result.failedPatch {
                        diagnosticRow("Patch name", patchName, tint: .red)
                    }
                    if let diagnostics = rollbackDiagnostics(error), !diagnostics.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Diagnostics")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(diagnostics)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                rollbackNotice(result.rollback)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
        }
    }

    private func rollbackDiagnostics(_ error: UpstreamSyncError) -> String? {
        switch error {
        case .patchConflict(_, let diagnostics), .patchApplyFailed(_, _, let diagnostics),
             .gitFailure(_, _, let diagnostics), .gitTimeout(_, _, let diagnostics):
            let trimmed = diagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        default:
            return nil
        }
    }

    @ViewBuilder
    private func rollbackNotice(_ outcome: RollbackOutcome) -> some View {
        switch outcome {
        case .notNeeded:
            EmptyView()
        case .restored(let sha, let patchesApplied, let bundleSource):
            noticeRow(
                icon: "arrow.uturn.backward.circle.fill",
                tint: .green,
                title: "Rolled back",
                message: String(localized: LocalizedStringResource("Tree restored to \(sha.prefix(12)) and last-good patch bundle re-applied (\(patchesApplied.joined(separator: ", ")); source: \(bundleSource)).",
                    locale: locale
                ))
            )
        case .restoredTreeOnly(let sha, let note):
            noticeRow(
                icon: "arrow.uturn.backward.circle.fill",
                tint: .orange,
                title: "Tree rolled back only",
                message: String(localized: LocalizedStringResource("Tree restored to \(sha.prefix(12)), but no last-good patch bundle was re-applied: \(note)",
                    locale: locale
                ))
            )
        case .failed(let sha, let message):
            let detail = message + (sha.map { " (target \($0.prefix(12)))" } ?? "")
            noticeRow(
                icon: "exclamationmark.triangle.fill",
                tint: .red,
                title: "Rollback failed",
                message: String(localized: LocalizedStringResource("Rollback failed: \(detail). The upstream tree may be inconsistent — run Update Now to repair.",
                    locale: locale
                ))
            )
        }
    }

    // MARK: Components

    private func noticeRow(icon: String, tint: Color, title: LocalizedStringKey, message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(tint)
                Text(message)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }

    private func diagnosticRow(_ title: LocalizedStringKey, _ value: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .leading)
            Text(value)
                .font(.callout)
                .foregroundStyle(tint)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func stat(_ title: LocalizedStringKey, _ value: String, mono: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(mono ? .callout.monospaced() : .caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
        }
    }

    private func infoChip(_ title: LocalizedStringKey, _ value: String) -> some View {
        HStack(spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit().weight(.medium))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }

    private func banner(icon: String, tint: Color, message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(message).font(.callout).textSelection(.enabled)
            Spacer()
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }
}
