import SwiftUI

/// Drives any guided calibration workflow: the step list, the running step, and
/// whatever that step needs from the person.
///
/// Homing, axis checks and input shaping. The bed calibrations have their own
/// screens: see `CalibrationWizardView`.
struct WorkflowView: View {
    let kind: String

    @EnvironmentObject private var doctor: DoctorStore
    @EnvironmentObject private var printer: PrinterStore
    @Environment(\.dismiss) private var dismiss

    @State private var showingCancelConfirm = false

    private var run: WorkflowRun? { doctor.workflow }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.spacing) {
                if let error = doctor.lastError {
                    ErrorBanner(
                        message: error.localizedDescription,
                        onDismiss: { doctor.lastError = nil }
                    )
                }

                if let run {
                    statusCard(run)
                    activeStepCard(run)
                    stepList(run)
                } else {
                    ProgressView().padding(.vertical, 60)
                }
            }
            .padding(Theme.spacing)
        }
        .background(Theme.pageFill)
        .navigationTitle(L.t("workflow.\(run?.kind ?? kind)"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    showingCancelConfirm = true
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .disabled(run?.finished ?? true)
            }
        }
        .confirmationDialog(
            L.t("workflow.cancel.confirm"),
            isPresented: $showingCancelConfirm,
            titleVisibility: .visible
        ) {
            Button(L.t("workflow.cancel"), role: .destructive) {
                Task {
                    await doctor.cancelWorkflow()
                    dismiss()
                }
            }
            Button(L.t("common.cancel"), role: .cancel) {}
        }
        .task {
            if doctor.workflow == nil {
                _ = await doctor.startWorkflow(kind)
            }
        }
    }

    // MARK: - Status

    private func statusCard(_ run: WorkflowRun) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: DoctorCatalog.icon(forWorkflow: run.kind))
                    .font(.title3)
                    .foregroundStyle(run.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(localized: "workflow.state.\(run.state)")
                        .font(.subheadline.weight(.semibold))
                    if let step = run.activeStep, !run.finished {
                        Text(step.displayTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            ProgressView(value: run.progress).tint(run.color)
        }
        .card(tint: run.color)
    }

    // MARK: - The active step

    @ViewBuilder
    private func activeStepCard(_ run: WorkflowRun) -> some View {
        if run.finished {
            finishedCard(run)
        } else if let step = run.activeStep {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(step.displayTitle)
                        .font(.headline)
                    if !step.displayDescription.isEmpty {
                        Text(step.displayDescription)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if !step.message.isEmpty {
                    Text(step.displayMessage)
                        .font(.caption)
                        .foregroundStyle(step.isFailed ? Theme.danger : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                controls(run, step)
            }
            .card()
        }
    }

    @ViewBuilder
    private func controls(_ run: WorkflowRun, _ step: WorkflowStep) -> some View {
        if run.failed {
            VStack(spacing: 10) {
                Label(L.t("workflow.stopped"), systemImage: "hand.raised.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.danger)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    Task { await doctor.repeatStep() }
                } label: {
                    primaryLabel(L.t("workflow.retry"), tint: Theme.accent)
                }
                .buttonStyle(.plain)
            }
        } else if step.manual {
            VStack(spacing: 10) {
                Button {
                    Task { await doctor.confirmStep() }
                } label: {
                    primaryLabel(L.t("workflow.done_continue"), tint: Theme.printing)
                }
                .buttonStyle(.plain)
            }
        } else if run.needsUser {
            // A warning the person must acknowledge before it runs.
            VStack(spacing: 10) {
                Button {
                    Task { await doctor.advance(force: true) }
                } label: {
                    primaryLabel(L.t("workflow.continue_anyway"), tint: Theme.paused)
                }
                .buttonStyle(.plain)
                .disabled(doctor.isAdvancing)

                Button {
                    Task { await doctor.repeatStep() }
                } label: {
                    secondaryLabel(L.t("workflow.recheck"), icon: "arrow.clockwise")
                }
                .buttonStyle(.plain)
            }
        } else {
            Button {
                Task { await doctor.advance() }
            } label: {
                HStack(spacing: 8) {
                    if doctor.isAdvancing {
                        ProgressView().controlSize(.small).tint(Theme.onAccent)
                    } else {
                        Image(systemName: "play.fill")
                    }
                    Text(localized: "workflow.run_step")
                        .font(.headline)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
                .foregroundStyle(Theme.onAccent)
            }
            .buttonStyle(.plain)
            .disabled(doctor.isAdvancing)
        }
    }

    private func finishedCard(_ run: WorkflowRun) -> some View {
        VStack(spacing: 12) {
            Image(systemName: run.failed ? "xmark.octagon.fill" : "checkmark.seal.fill")
                .font(.largeTitle)
                .foregroundStyle(run.color)
            Text(localized: run.failed ? "workflow.failed" : "workflow.complete")
                .font(.headline)
            if run.failed, let step = run.activeStep, !step.message.isEmpty {
                Text(step.displayMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(L.t("common.close")) {
                Task {
                    await doctor.cancelWorkflow()
                    dismiss()
                }
            }
            .prominentButton()
        }
        .frame(maxWidth: .infinity)
        .card(tint: run.color)
    }

    private func primaryLabel(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 15)
            .background(tint, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
            .foregroundStyle(Theme.onAccent)
    }

    private func secondaryLabel(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Theme.pageFill, in: RoundedRectangle(cornerRadius: Theme.smallCornerRadius, style: .continuous))
    }

    // MARK: - Step list

    private func stepList(_ run: WorkflowRun) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader("workflow.steps", systemImage: "list.bullet")
                .padding(.bottom, 10)
            ForEach(Array(run.steps.enumerated()), id: \.element.id) { index, step in
                HStack(spacing: 12) {
                    Image(systemName: step.symbol)
                        .foregroundStyle(step.color)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(step.displayTitle)
                            .font(.subheadline)
                            .foregroundStyle(index == run.current ? .primary : .secondary)
                        if !step.commands.isEmpty {
                            Text(step.commands.joined(separator: "  ·  "))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 7)
            }
        }
        .card()
    }
}
