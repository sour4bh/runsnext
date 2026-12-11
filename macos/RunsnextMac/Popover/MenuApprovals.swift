import AppKit
import RunsnextClient
import RunsnextCore
import RunsnextDesign
import SwiftUI

// MARK: - Prompt

/// A confirmation the panel shows before it sends anything: what will happen, in words that
/// name the run, the job and the environment.
struct MenuPrompt: Identifiable {
    enum Kind {
        case approve(BuildSummary)
        case reject(BuildSummary)
        case deployHold(DeployHoldModel)
        case rejectHold(DeployHoldModel)
        case retry(BuildSummary)
        case cancel(BuildSummary)

        var confirmTitle: String {
            switch self {
            case .approve: return "Approve"
            case .reject, .rejectHold: return "Reject"
            case .deployHold: return "Deploy"
            case .retry: return "Retry"
            case .cancel: return "Cancel Workflow"
            }
        }
    }

    let kind: Kind
    let action: MacAction
    var id: String { action.id }

    /// The same words the iPhone shows for the same action.
    var copy: ActionPromptCopy {
        switch kind {
        case .approve(let build): return .approve(build, gate: action.jobName)
        case .reject(let build): return .reject(build)
        case .deployHold(let hold): return .deployHold(hold, gate: action.jobName)
        case .rejectHold(let hold): return .rejectHold(hold)
        case .retry(let build): return .retry(build)
        case .cancel(let build): return .cancel(build)
        }
    }

    var isDestructive: Bool { copy.isDestructive }
    var title: String { copy.title }
    var message: String { copy.message }

    var cancelTitle: String {
        switch kind {
        case .approve, .deployHold: return "Not Now"
        case .reject, .rejectHold: return "Keep Waiting"
        case .retry: return "Keep Current Run"
        case .cancel: return "Keep Running"
        }
    }

    var icon: String {
        switch kind {
        case .approve: return "checkmark.seal.fill"
        case .deployHold: return "paperplane.fill"
        case .reject, .rejectHold: return "hand.raised.fill"
        case .retry: return "arrow.clockwise"
        case .cancel: return "xmark.octagon.fill"
        }
    }

    var accent: Color { isDestructive ? AppChrome.danger : AppChrome.accent }
}

struct PromptOverlay: View {
    let prompt: MenuPrompt
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            ModalScrim(onDismiss: onCancel)
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: prompt.icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(prompt.accent)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(prompt.accent.opacity(0.14)))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(prompt.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AppChrome.text)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(prompt.message)
                            .font(.system(size: 12.5))
                            .foregroundStyle(AppChrome.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 10) {
                    Button(prompt.cancelTitle, action: onCancel)
                        .buttonStyle(ModalActionButtonStyle(kind: .secondary))
                    Button(prompt.kind.confirmTitle, action: onConfirm)
                        .buttonStyle(ModalActionButtonStyle(kind: prompt.isDestructive ? .destructive : .primary))
                        .keyboardShortcut(prompt.isDestructive ? nil : .defaultAction)
                }
            }
            .padding(20)
            .modalSurface(width: 320)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
        }
    }
}

// MARK: - Deploy holds

/// Approval gates in front of deploy workflows. These wait on every merge by design, so they get
/// a quiet line each instead of the Pending Approvals section.
struct DeployHoldStrip: View {
    let holds: [DeployHoldModel]
    let busyID: String?
    let onDeploy: (DeployHoldModel) -> Void
    let onReject: (DeployHoldModel) -> Void
    let onOpen: (BuildSummary) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(holds) { hold in
                row(hold)
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(AppChrome.separator).frame(height: 1) }
    }

    private func row(_ hold: DeployHoldModel) -> some View {
        let build = hold.build
        let branch = RunCopy.branchWithNumber(build)
        return HStack(alignment: .firstTextBaseline, spacing: RunMetrics.glyphGap) {
            StatusGlyph(status: .onHold, animated: false)
                .accessibilityHidden(true)

            Button { onOpen(build) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(branch)
                            .font(RunType.rowTitle)
                            .foregroundStyle(AppChrome.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if hold.isSuperseded {
                            SupersededTag().help(RunCopy.supersededHelp(branch: build.branch))
                        }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(build.projectName)
                            .font(RunType.rowMeta)
                            .foregroundStyle(AppChrome.textMuted)
                            .lineLimit(1)
                        Text("· " + RunCopy.heldFor)
                            .font(RunType.rowMeta)
                            .foregroundStyle(AppChrome.textSecondary)
                            .fixedSize()
                        EnvironmentBadge(hold.environment)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help([build.projectName, build.branch, build.openApprovalJob?.name].compactMap { $0 }.joined(separator: " · ") + " — open in CircleCI")
            .accessibilityLabel("\(build.projectName), \(branch) \(RunCopy.heldFor) \(hold.environment.label)\(hold.isSuperseded ? ", superseded by a newer build" : "")")

            Button("Reject") { onReject(hold) }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(AppChrome.textMuted)
                .pointingHandCursor()
                .accessibilityLabel("Reject the \(hold.environment.label) deploy of \(build.branch)")

            if busyID == build.id {
                ProgressView().controlSize(.mini).accessibilityLabel("Preparing deploy")
            } else {
                Button("Deploy") { onDeploy(hold) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(busyID != nil)
                    .accessibilityLabel("Deploy \(build.branch) to \(hold.environment.label)")
            }
        }
        .padding(.horizontal, RunMetrics.rowInset)
        .padding(.vertical, 7)
    }
}

// MARK: - Pending approvals

struct PendingApprovalsSection: View {
    let approvals: [BuildSummary]
    let armedBuildIDs: Set<String>
    let busyID: String?
    let onApprove: (BuildSummary) -> Void
    let onReject: (BuildSummary) -> Void
    let onToggleAutoApprove: (BuildSummary, Bool) -> Void
    let onOpen: (BuildSummary) -> Void
    let onShowDetails: (BuildSummary) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(RunCopy.pendingApprovals)
                    .font(Typography.sectionHeader)
                    .foregroundStyle(AppChrome.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                CountBadge(approvals.count)
            }
            .padding(.horizontal, RunMetrics.rowInset)
            .padding(.vertical, 10)

            Divider()

            ForEach(Array(approvals.enumerated()), id: \.element.id) { index, build in
                ApprovalRow(
                    build: build,
                    isArmed: armedBuildIDs.contains(build.id) || build.autoApproveArmed == true,
                    isBusy: busyID == build.id,
                    isDisabled: busyID != nil,
                    onApprove: { onApprove(build) },
                    onReject: { onReject(build) },
                    onToggleAutoApprove: { onToggleAutoApprove(build, $0) },
                    onOpen: { onOpen(build) },
                    onShowDetails: { onShowDetails(build) }
                )
                if index < approvals.count - 1 { Divider() }
            }
        }
        .overlay(alignment: .top) { Rectangle().fill(AppChrome.warning.opacity(0.24)).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(AppChrome.warning.opacity(0.24)).frame(height: 1) }
    }
}

private struct ApprovalRow: View {
    let build: BuildSummary
    let isArmed: Bool
    let isBusy: Bool
    let isDisabled: Bool
    let onApprove: () -> Void
    let onReject: () -> Void
    let onToggleAutoApprove: (Bool) -> Void
    let onOpen: () -> Void
    let onShowDetails: () -> Void

    private var subtitle: String { RunCopy.approvalSubtitle(build) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            HStack(alignment: .top, spacing: RunMetrics.glyphGap) {
                StatusGlyph(status: .onHold, animated: false)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(build.projectName)
                            .font(RunType.rowTitle)
                            .foregroundStyle(AppChrome.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if isArmed {
                            ArmedTag()
                                .help("Auto-approve is armed: runsnext approves this gate when it opens")
                        }
                    }
                    Text(subtitle)
                        .font(RunType.rowMeta)
                        .foregroundStyle(AppChrome.textMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(subtitle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }

            Button("Reject", action: onReject)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isDisabled)
                .accessibilityLabel("Reject \(build.projectName) \(build.branch)")

            if isBusy {
                ProgressView().controlSize(.mini).frame(width: 52).accessibilityLabel("Preparing approval")
            } else {
                Button("Approve", action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .disabled(isDisabled)
                    .accessibilityLabel("Approve \(build.projectName) \(build.branch)")
            }

            Menu {
                Button(isArmed ? "Cancel Auto-Approve" : "Auto-Approve") { onToggleAutoApprove(!isArmed) }
                Button("Open in CircleCI", action: onOpen)
                Button("Show Run Details", action: onShowDetails)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isArmed ? AppChrome.accent : AppChrome.textMuted)
                    .frame(width: 18, height: 18)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More actions")
            .accessibilityLabel("More approval actions")
        }
        .padding(.horizontal, RunMetrics.rowInset)
        .padding(.vertical, 9)
    }
}

// MARK: - Deploy a branch

struct DeployTarget: Equatable {
    let project: ProjectSummary
    var branch: String = ""
}

struct DeployBranchOverlay: View {
    let target: DeployTarget
    let store: MacStore
    let onDismiss: () -> Void

    @State private var branch: String
    @State private var env: DeployEnvironment = .devnet
    @State private var isSubmitting = false
    @FocusState private var branchFocused: Bool
    @Namespace private var envSelection

    init(target: DeployTarget, store: MacStore, onDismiss: @escaping () -> Void) {
        self.target = target
        self.store = store
        self.onDismiss = onDismiss
        _branch = State(initialValue: target.branch)
    }

    private var trimmedBranch: String { branch.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canDeploy: Bool { !trimmedBranch.isEmpty && !isSubmitting }

    var body: some View {
        ZStack {
            ModalScrim(isDismissable: !isSubmitting, onDismiss: onDismiss)

            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(AppChrome.accent)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(AppChrome.accent.opacity(0.14)))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Deploy a Branch")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AppChrome.text)
                            .accessibilityAddTraits(.isHeader)
                        Text(target.project.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(AppChrome.textMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        fieldHeader("Branch")
                        let shape = RoundedRectangle(cornerRadius: AppChrome.radiusSmall, style: .continuous)
                        TextField("feature/my-branch", text: $branch)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundStyle(AppChrome.text)
                            .focused($branchFocused)
                            .disabled(isSubmitting)
                            .onSubmit { if canDeploy { deploy() } }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(shape.fill(AppChrome.glassPanel))
                            .overlay(shape.strokeBorder(branchFocused ? AppChrome.accent.opacity(0.9) : AppChrome.glassStroke, lineWidth: 1))
                            .accessibilityLabel("Branch")
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        fieldHeader("Environment", hint: "pipeline parameter · env")
                        environmentSelector
                    }
                }

                HStack(spacing: 10) {
                    Button("Cancel", action: onDismiss)
                        .buttonStyle(ModalActionButtonStyle(kind: .secondary))
                        .disabled(isSubmitting)
                    Button(action: deploy) {
                        HStack(spacing: 6) {
                            if isSubmitting { ProgressView().controlSize(.small) }
                            Text(isSubmitting ? "Deploying" : "Deploy")
                        }
                    }
                    .buttonStyle(ModalActionButtonStyle(kind: .primary))
                    .disabled(!canDeploy)
                }
            }
            .padding(20)
            .modalSurface(width: 324)
            .accessibilityAddTraits(.isModal)
        }
        .task {
            branchFocused = true
            await placeCaretAfterBranch()
        }
    }

    /// AppKit selects the whole string when a field takes focus, and a prefilled branch is there
    /// to extend, not to replace.
    private func placeCaretAfterBranch() async {
        guard !branch.isEmpty else { return }
        for _ in 0..<10 {
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView {
                editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
                return
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private func fieldHeader(_ label: String, hint: String? = nil) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(AppChrome.text)
            if let hint {
                Text(hint)
                    .font(.system(size: 10))
                    .foregroundStyle(AppChrome.textMuted)
            }
        }
    }

    private var environmentSelector: some View {
        let shape = RoundedRectangle(cornerRadius: AppChrome.radiusSmall, style: .continuous)
        return HStack(spacing: 4) {
            ForEach(DeployEnvironment.allCases, id: \.self) { option in
                let isSelected = env == option
                Button {
                    env = option
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: option.badgeIcon).font(.system(size: 8, weight: .semibold))
                        Text(option.label).font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(isSelected ? option.tint : AppChrome.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: AppChrome.radiusSmall - 3, style: .continuous)
                                .fill(option.tint.opacity(0.15))
                                .matchedGeometryEffect(id: "envSegment", in: envSelection)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .accessibilityLabel(option.label)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(shape.fill(AppChrome.glassPanel))
        .overlay(shape.strokeBorder(AppChrome.glassStroke, lineWidth: 1))
        .animation(Motion.spring, value: env)
        .disabled(isSubmitting)
    }

    /// The form is the confirmation, so Deploy sends straight away. The result lands in the
    /// panel's message banner.
    private func deploy() {
        guard canDeploy else { return }
        branchFocused = false
        isSubmitting = true
        let request = PipelineRequest(projectID: target.project.id, branch: trimmedBranch, environment: env.rawValue)
        let action = MacAction(request, target: "\(target.project.name) · \(request.branch) · \(env.label)",
                               projectName: target.project.name)
        Task {
            await store.submitAction(action)
            onDismiss()
        }
    }
}
