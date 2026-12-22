import SwiftUI

/// One-tap system check with a shareable, secret-free report.
struct DiagnosticsView: View {
    @EnvironmentObject private var support: SupportStore

    @State private var shareItems: [Any] = []
    @State private var showingShare = false

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                if let report = support.diagnostics {
                    overall(report)
                    ForEach(report.checks) { check in
                        checkRow(check)
                    }
                    shareCard
                } else if support.isRunningDiagnostics {
                    ProgressView().padding(.vertical, 60)
                } else {
                    EmptyStateView(
                        titleKey: "system_check.title",
                        messageKey: "diagnostics.redacted",
                        systemImage: "checklist",
                        actionTitleKey: "system_check.run"
                    ) {
                        Task { await support.runDiagnostics() }
                    }
                }
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(L.t("system_check.title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await support.runDiagnostics() }
                } label: {
                    if support.isRunningDiagnostics {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .appSheet(isPresented: $showingShare) {
            ShareSheet(items: shareItems)
        }
        .task { await support.runDiagnostics() }
    }

    private func overall(_ report: DiagnosticsReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: symbol(report.overall))
                    .font(.title2)
                    .foregroundStyle(color(report.overall))
                VStack(alignment: .leading, spacing: 2) {
                    Text(localized: "diagnostics.overall.\(report.overall)")
                        .font(.headline)
                    Text(Format.date(report.generatedAt))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            if !report.summaryAR.isEmpty {
                Text(report.summaryAR)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .card(tint: color(report.overall))
    }

    private func checkRow(_ check: DiagnosticCheck) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: check.symbol)
                .foregroundStyle(check.color)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(check.displayName)
                    .font(.subheadline.weight(.medium))
                if !check.detail.isEmpty {
                    Text(check.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !check.hintKey.isEmpty, check.status != "ok" {
                    Text(localized: check.hintKey)
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .card()
    }

    private var shareCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(localized: "diagnostics.redacted")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                Task {
                    guard let text = await support.diagnosticsText() else { return }
                    shareItems = [text]
                    showingShare = true
                }
            } label: {
                Label(L.t("diagnostics.share"), systemImage: "square.and.arrow.up")
                    .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.bordered)
        }
        .card()
    }

    private func symbol(_ overall: String) -> String {
        switch overall {
        case "ok": return "checkmark.seal.fill"
        case "warning": return "exclamationmark.triangle.fill"
        default: return "xmark.seal.fill"
        }
    }

    private func color(_ overall: String) -> Color {
        switch overall {
        case "ok": return Theme.printing
        case "warning": return Theme.paused
        default: return Theme.danger
        }
    }
}

// MARK: - Backups

struct BackupsView: View {
    @EnvironmentObject private var support: SupportStore

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(localized: "backup.redacted")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button {
                        Task { await support.createBackup() }
                    } label: {
                        HStack(spacing: 8) {
                            if support.isBusy {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "plus")
                            }
                            Text(localized: "backup.create")
                        }
                        .font(.subheadline.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .disabled(support.isBusy)
                }
                .card()

                if support.backups.isEmpty {
                    EmptyStateView(
                        titleKey: "backup.empty",
                        messageKey: "backup.redacted",
                        systemImage: "archivebox"
                    )
                } else {
                    ForEach(support.backups) { backup in
                        backupCard(backup)
                    }
                }
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(L.t("backup.title"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await support.loadBackups() }
        .task { await support.loadBackups() }
    }

    private func backupCard(_ backup: BackupInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(backup.filename)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(Format.date(backup.createdAt)) · \(Format.fileSize(backup.sizeBytes))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(role: .destructive) {
                    Task { await support.deleteBackup(backup) }
                } label: {
                    Image(systemName: "trash").font(.caption).foregroundStyle(Theme.danger)
                }
                .buttonStyle(.plain)
            }

            if !backup.contents.isEmpty {
                Text("\(L.t("backup.contents")): \(backup.contents.joined(separator: ", "))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .card()
    }
}
