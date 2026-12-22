import SwiftUI

/// Whether the data is safe today, without anybody having done anything.
struct DailyBackupCard: View {
    @EnvironmentObject private var backups: PhoneBackupStore
    @EnvironmentObject private var settings: AppSettings

    /// A copy was handed back to the Pi and now sits in its list.
    let onSentToPi: () async -> Void

    @State private var sharing: PhoneBackupStore.Copy?
    @State private var deleting: PhoneBackupStore.Copy?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("backup.daily", systemImage: "calendar.badge.checkmark")
            Text(localized: "backup.daily.explain")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = backups.syncError {
                notice(error, icon: "wifi.exclamationmark", tint: Theme.paused)
            }

            piRow
            Divider()
            phoneRow

            ForEach(backups.copies.prefix(3)) { copy in
                copyRow(copy)
            }
        }
        .card()
        .task { await backups.sync() }
        .appSheet(item: $sharing) { ShareSheet(items: [$0.url]) }
        .confirmationDialog(
            L.t("backup.phone.delete.confirm"),
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible, presenting: deleting
        ) { copy in
            Button(L.t("common.delete"), role: .destructive) { backups.delete(copy) }
            Button(L.t("common.cancel"), role: .cancel) {}
        }
    }

    // MARK: - On the Pi

    private var piRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { backups.daily?.enabled ?? true },
                set: { value in Task { await backups.setDaily(value) } }
            )) {
                title("backup.daily.pi", when: backups.daily?.lastOkAt ?? 0)
            }
            .disabled(backups.daily == nil || backups.isBusy || settings.demoMode)

            if let daily = backups.daily {
                if !daily.errorKey.isEmpty {
                    notice(L.t(daily.errorKey), detail: daily.errorDetail,
                           icon: "exclamationmark.triangle.fill", tint: Theme.danger)
                }
                if daily.mirrorConfigured {
                    if daily.mirrorErrorKey.isEmpty {
                        notice(L.t("backup.mirror.ok"), icon: "externaldrive.fill.badge.checkmark",
                               tint: Theme.printing)
                    } else {
                        notice(L.t(daily.mirrorErrorKey), icon: "externaldrive.badge.xmark",
                               tint: Theme.paused)
                    }
                }
            }

            Button {
                Task { await backups.runNow() }
            } label: {
                HStack(spacing: 8) {
                    if backups.isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text(localized: "backup.daily.now")
                }
                .font(.subheadline.weight(.medium))
            }
            .buttonStyle(.bordered)
            .disabled(backups.isBusy || backups.daily == nil || settings.demoMode)
        }
    }

    // MARK: - On the phone

    private var phoneRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $backups.isEnabled) {
                title("backup.phone", when: backups.copies.first?.date.timeIntervalSince1970 ?? 0)
            }
            .onChange(of: backups.isEnabled) { _, on in
                if on { Task { await backups.sync() } }
            }
            Text(localized: "backup.phone.explain")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyRow(_ copy: PhoneBackupStore.Copy) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(Format.date(copy.date.timeIntervalSince1970))
                    .font(.subheadline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(Format.fileSize(copy.size))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Menu {
                Button { sharing = copy } label: {
                    Label(L.t("common.share"), systemImage: "square.and.arrow.up")
                }
                Button {
                    Task {
                        guard await backups.sendToPi(copy) != nil else { return }
                        Haptics.success()
                        await onSentToPi()
                    }
                } label: {
                    Label(L.t("backup.phone.send"), systemImage: "arrow.up.to.line")
                }
                Button(role: .destructive) { deleting = copy } label: {
                    Label(L.t("common.delete"), systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .frame(width: 44, height: 44)
            }
            .disabled(backups.isBusy)
            .accessibilityLabel(L.t("backup.phone.actions"))
        }
    }

    // MARK: - Pieces

    private func title(_ key: String, when timestamp: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(localized: key).font(.subheadline.weight(.semibold))
            Text(timestamp > 0 ? L.t("backup.last", Format.date(timestamp)) : L.t("backup.never"))
                .font(.caption)
                .foregroundStyle(timestamp > 0 ? Color.secondary : Theme.paused)
        }
    }

    private func notice(_ text: String, detail: String = "", icon: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                if !detail.isEmpty { Text(detail).foregroundStyle(.secondary) }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
    }
}
