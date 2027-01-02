import SwiftUI
import AlasCore

struct UpdatesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.alasTheme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AlasSpacing.inset) {
                if let error = model.lastActionError {
                    AlasAlertBanner(symbol: "exclamationmark.triangle.fill", tone: .destructive, message: error)
                }
                statusCard
                updateProgressCard
                patchQueueCard
                resultCard
                diagnosticsCard
            }
            .padding(AlasSpacing.section)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .task {
            model.refreshLocalUpdateInfo()
        }
    }

    // MARK: Status

    private var statusCard: some View {
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("Upstream Status", systemImage: "network")
                        .font(.headline)
                    Spacer()
                    AlasStatusBadge(
                        model.patchesApplied
                            ? String(localized: LocalizedStringResource("Patches applied", locale: locale))
                            : String(localized: LocalizedStringResource("Patches not confirmed", locale: locale)),
                        tone: model.patchesApplied ? .success : .warning,
                        symbol: model.patchesApplied ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
                    )
                }
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 170), spacing: 16, alignment: .leading)],
                    alignment: .leading,
                    spacing: 12
                ) {
                    stat("Current upstream SHA", UIFormat.shaShort(model.health?.upstreamSHA ?? model.syncState.lastGoodSHA, length: 16))
                    stat("Last good SHA", UIFormat.shaShort(model.syncState.lastGoodSHA, length: 16))
                    stat("Bridge upstream SHA", UIFormat.shaShort(model.health?.upstreamSHA, length: 16))
                    stat("Last sync", UIFormat.timestamp(model.lastSyncFinishedAt ?? model.lastSyncStateFileDate))
                    stat("Upstream dir", model.paths.upstreamDir.path, mono: false)
                }
                if let health = model.health {
                    AlasSoftSeparator()
                    HStack(spacing: 8) {
                        AlasInfoChip("Bridge", health.status)
                        AlasInfoChip("Version", health.version)
                        AlasInfoChip("OCR", health.ocrBackend ?? "—")
                        if let port = health.port { AlasInfoChip("Port", "\(port)") }
                        if let uptime = health.uptimeSeconds {
                            AlasInfoChip("Uptime", String(format: String(localized: LocalizedStringResource("%.0fs", locale: locale)), uptime))
                        }
                    }
                }
            }
        }
    }

    // MARK: Progress

    @ViewBuilder
    private var updateProgressCard: some View {
        if model.isSyncing || model.phase.isBusy || syncPhaseIsInteresting {
            AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        if model.isSyncing || model.phase.isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(theme.secondaryText)
                        }
                        Text(progressTitle)
                            .font(.headline)
                    }
                    if let progress = model.syncProgress {
                        Text(progress.message)
                            .font(.callout)
                            .foregroundStyle(theme.secondaryText)
                            .textSelection(.enabled)
                        Text(phaseLabel(progress.phase))
                            .font(.caption.monospaced())
                            .foregroundStyle(theme.tertiaryText)
                    } else if model.phase.isBusy {
                        Text(model.phase.message)
                            .font(.callout)
                            .foregroundStyle(theme.secondaryText)
                    }
                    if model.isSyncing {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                }
            }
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
        AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Patch Series", systemImage: "square.stack.3d.up")
                        .font(.headline)
                    Spacer()
                    if let hash = model.patchManifestHash {
                        Text("bundle \(hash.prefix(10))")
                            .font(.caption.monospaced())
                            .foregroundStyle(theme.secondaryText)
                    }
                }
                if let manifestError = model.patchManifestError {
                    Label(manifestError, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(theme.semanticText(.warning))
                        .textSelection(.enabled)
                }
                if let manifest = model.patchManifest {
                    if let repo = manifest.upstreamRepo, let ref = manifest.upstreamRef {
                        Text("Target: \(repo) @ \(ref)")
                            .font(.caption)
                            .foregroundStyle(theme.secondaryText)
                            .textSelection(.enabled)
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(Array(manifest.patches.enumerated()), id: \.element.file) { index, entry in
                            AlasNestedSurface(outerRadius: AlasRadius.card, inset: 5, padding: 9) {
                                HStack(alignment: .top, spacing: 10) {
                                    Text(verbatim: "\(index + 1)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .frame(width: 22, alignment: .trailing)
                                        .foregroundStyle(theme.secondaryText)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(entry.id ?? entry.file)
                                                .font(.callout.weight(.medium))
                                            if let status = entry.upstreamStatus, !status.isEmpty {
                                                AlasStatusBadge(status, tone: .neutral)
                                            }
                                        }
                                        Text(entry.file)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(theme.secondaryText)
                                        if let summary = entry.summary, !summary.isEmpty {
                                            Text(summary)
                                                .font(.caption)
                                                .foregroundStyle(theme.secondaryText)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    patchStatusBadge(entry)
                                }
                            }
                        }
                    }
                    if let appliedHash = model.syncState.patchBundleHash {
                        AlasSoftSeparator()
                        HStack(spacing: 8) {
                            Image(systemName: model.patchesApplied ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(theme.semanticText(model.patchesApplied ? .success : .warning))
                            Text(model.patchesApplied
                                 ? "Applied bundle hash matches the bundled patch series (\(appliedHash.prefix(10)))."
                                 : "Applied bundle hash \(appliedHash.prefix(10)) differs from bundled \(model.patchManifestHash?.prefix(10) ?? "—"). Repair by running Update Now.")
                                .font(.callout)
                                .foregroundStyle(theme.secondaryText)
                        }
                    } else {
                        Text("No last-good patch bundle recorded in state/sync.json yet. Run an update to apply the patch series.")
                            .font(.callout)
                            .foregroundStyle(theme.secondaryText)
                    }
                }
            }
        }
    }

    private func patchStatusBadge(_ entry: PatchManifestEntry) -> some View {
        let isFailed = model.lastSyncResult?.failedPatch == entry.file || model.lastSyncResult?.failedPatch == entry.id
        if isFailed {
            return AlasStatusBadge(String(localized: LocalizedStringResource("failed", locale: locale)), tone: .destructive)
        } else if model.patchesApplied {
            return AlasStatusBadge(String(localized: LocalizedStringResource("applied", locale: locale)), tone: .success)
        } else {
            return AlasStatusBadge(String(localized: LocalizedStringResource("pending", locale: locale)), tone: .neutral)
        }
    }

    // MARK: Result

    @ViewBuilder
    private var resultCard: some View {
        if let result = model.lastSyncResult {
            AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: resultIcon(result))
                            .foregroundStyle(theme.semanticText(resultTone(result)))
                        Text("Last Update Result: \(result.status.rawValue)")
                            .font(.headline)
                        Spacer()
                        if let finished = model.lastSyncFinishedAt {
                            Text(UIFormat.timestamp(finished))
                                .font(.caption)
                                .foregroundStyle(theme.secondaryText)
                        }
                    }
                    Text(result.message.isEmpty ? String(localized: LocalizedStringResource("No message", locale: locale)) : result.message)
                        .font(.callout)
                        .textSelection(.enabled)
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 180), spacing: 14, alignment: .leading)],
                        alignment: .leading,
                        spacing: 10
                    ) {
                        stat("Candidate", UIFormat.shaShort(result.candidateSHA, length: 16))
                        stat("Last good", UIFormat.shaShort(result.lastGoodSHA, length: 16))
                        stat("Patches applied", result.appliedPatches.isEmpty ? "—" : result.appliedPatches.joined(separator: ", "))
                    }
                    if result.succeeded && result.status == .updated {
                        Label("Bridge was restarted on the updated upstream. Reload task settings if the schema changed.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(theme.secondaryText)
                    }
                }
            }
        }
    }

    private func resultIcon(_ result: SyncResult) -> String {
        switch result.status {
        case .upToDate: return "checkmark.circle.fill"
        case .updated: return "arrow.up.circle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private func resultTone(_ result: SyncResult) -> AlasSemanticTone {
        switch result.status {
        case .upToDate: return .success
        case .updated: return .info
        case .failed: return .destructive
        }
    }

    // MARK: Conflict diagnostics

    @ViewBuilder
    private var diagnosticsCard: some View {
        if let result = model.lastSyncResult,
           result.status == .failed || result.failedPatch != nil || result.rollback != .notNeeded {
            AlasOpticalCard(cornerRadius: AlasRadius.card, padding: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Conflict Diagnostics", systemImage: "stethoscope")
                        .font(.headline)
                    if let failedPatch = result.failedPatch {
                        diagnosticRow("Failed patch", failedPatch, tone: .destructive)
                    }
                    if let error = result.error {
                        diagnosticRow("Error", error.errorDescription ?? String(describing: error), tone: .destructive)
                        if let patchName = error.patchName, patchName != result.failedPatch {
                            diagnosticRow("Patch name", patchName, tone: .destructive)
                        }
                        if let diagnostics = rollbackDiagnostics(error), !diagnostics.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Diagnostics")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(theme.secondaryText)
                                AlasNestedSurface(cornerRadius: AlasRadius.chip, padding: 9) {
                                    Text(diagnostics)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                }
                            }
                        }
                    }
                    rollbackNotice(result.rollback)
                }
            }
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
                tone: .success,
                title: "Rolled back",
                message: String(localized: LocalizedStringResource(
                    "Tree restored to \(sha.prefix(12)) and last-good patch bundle re-applied (\(patchesApplied.joined(separator: ", ")); source: \(bundleSource)).",
                    locale: locale
                ))
            )
        case .restoredTreeOnly(let sha, let note):
            noticeRow(
                icon: "arrow.uturn.backward.circle.fill",
                tone: .warning,
                title: "Tree rolled back only",
                message: String(localized: LocalizedStringResource(
                    "Tree restored to \(sha.prefix(12)), but no last-good patch bundle was re-applied: \(note)",
                    locale: locale
                ))
            )
        case .failed(let sha, let message):
            let detail = message + (sha.map { " (target \($0.prefix(12)))" } ?? "")
            noticeRow(
                icon: "exclamationmark.triangle.fill",
                tone: .destructive,
                title: "Rollback failed",
                message: String(localized: LocalizedStringResource(
                    "Rollback failed: \(detail). The upstream tree may be inconsistent — run Update Now to repair.",
                    locale: locale
                ))
            )
        }
    }

    // MARK: Components

    private func noticeRow(icon: String, tone: AlasSemanticTone, title: LocalizedStringKey, message: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: AlasRadius.nestedCard, style: .continuous)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(theme.semanticText(tone))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(theme.semanticText(tone))
                Text(message)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.semanticFill(tone), in: shape)
    }

    private func diagnosticRow(_ title: LocalizedStringKey, _ value: String, tone: AlasSemanticTone) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.secondaryText)
                .frame(width: 90, alignment: .leading)
            Text(value)
                .font(.callout)
                .foregroundStyle(theme.semanticText(tone))
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func stat(_ title: LocalizedStringKey, _ value: String, mono: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(theme.secondaryText)
            Text(value)
                .font(mono ? .callout.monospaced() : .caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(value)
        }
    }
}
