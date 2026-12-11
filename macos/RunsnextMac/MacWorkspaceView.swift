import AuthenticationServices
import RunsnextCore
import RunsnextClient
import RunsnextDesign
import SwiftUI

/// A confirmation in the workspace window. The words come from `ActionPromptCopy`, the same
/// ones the menu and the iPhone show for the same action.
struct WorkspacePrompt: Identifiable {
    let copy: ActionPromptCopy
    let action: MacAction
    var id: String { action.id }

    init(_ copy: ActionPromptCopy, action: MacAction) {
        self.copy = copy
        self.action = action
    }

    init(_ prompt: MenuPrompt) {
        self.init(prompt.copy, action: prompt.action)
    }
}

struct MacWorkspaceView: View {
    @Bindable var store: MacStore
    var notifications: MacNotifications

    @State private var search = ""
    @State private var filter: BuildFilter = .all
    @State private var deploySelection: MacDeploySelection?
    @State private var projectID: String?
    @State private var projectSearch = ""
    @State private var showProjectHistory = false
    @State private var deploymentToConfirm: WorkspacePrompt?
    @State private var prompt: WorkspacePrompt?

    var body: some View {
        Group {
            if store.isSignedIn {
                NavigationSplitView {
                    List(selection: $store.section) {
                        ForEach(WorkspaceSection.allCases) { section in
                            Label(section.rawValue, systemImage: section.symbol).tag(section)
                        }
                    }
                    .listStyle(.sidebar)
                    .navigationSplitViewColumnWidth(min: 155, ideal: 175)
                } detail: {
                    VStack(spacing: 0) {
                        if store.performingAction {
                            ProgressView("Requesting action…").controlSize(.small)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                            Divider()
                        } else if let message = store.actionMessage {
                            actionStatus(message)
                            Divider()
                        }
                        detail
                    }
                }
                .onChange(of: store.section) { _, section in store.show(section: section) }
                .environment(\.isMenuOpen, store.isWorkspaceVisible)
                #if DEBUG
                .onAppear {
                    if let id = MacStore.launchValue(after: "--workspace-project") { projectID = id }
                    showProjectHistory = ProcessInfo.processInfo.arguments.contains("--workspace-history")
                    if ProcessInfo.processInfo.arguments.contains("--workspace-deploy"),
                       let card = store.repoCards.first(where: { $0.circleCIProject != nil }), let project = card.circleCIProject {
                        deploySelection = MacDeploySelection(project: project, branch: card.branches.first?.branch ?? "")
                    }
                }
                #endif
            } else {
                MacWelcomeView(store: store)
            }
        }
        .alert("runsnext", isPresented: errorBinding) {
            Button("OK", role: .cancel) { store.presentedError = nil }
        } message: {
            Text(store.presentedError ?? "")
        }
        .sheet(item: $deploySelection, onDismiss: {
            prompt = deploymentToConfirm
            deploymentToConfirm = nil
        }) { selection in
            let connection = store.workspace?.connections.first { $0.id == selection.project.connectionId }?.label
            MacDeploySheet(project: selection.project, connection: connection, initialBranch: selection.branch) { request in
                let copy = ActionPromptCopy.runPipeline(project: selection.project, connection: connection,
                                                        branch: request.branch, environment: request.environment)
                let target = [selection.project.name, request.branch].joined(separator: " · ")
                deploymentToConfirm = WorkspacePrompt(copy, action: MacAction(request, target: target, projectName: selection.project.name))
            }
        }
        .confirmationDialog(prompt?.copy.title ?? "", isPresented: actionBinding, titleVisibility: .visible, presenting: prompt) { prompt in
            Button(prompt.copy.confirmTitle, role: prompt.copy.isDestructive ? .destructive : nil) {
                Task { await store.submitAction(prompt.action) }
            }
            Button("Cancel", role: .cancel) { self.prompt = nil }
        } message: { prompt in
            Text(prompt.copy.message)
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(get: { store.presentedError != nil }, set: { if !$0 { store.presentedError = nil } })
    }

    private var actionBinding: Binding<Bool> {
        Binding(get: { prompt != nil }, set: { visible in
            if !visible { prompt = nil }
        })
    }

    @ViewBuilder private var detail: some View {
        switch store.section ?? .projects {
        case .projects:
            if store.selectedBuildID != nil {
                let repo = store.repoCards.first { $0.id == projectID || $0.projects.contains { $0.id == projectID } }
                MacRunDetail(store: store, backTitle: repo.map { "Back to \($0.title)" } ?? "Back to Projects",
                             confirmAction: { prompt = $0 })
            } else {
                MacProjectsView(store: store, projectID: $projectID, search: $search, filter: $filter,
                                projectSearch: $projectSearch, showProjectHistory: $showProjectHistory,
                                deploy: { project, branch in
                                    deploySelection = MacDeploySelection(project: project, branch: branch)
                                },
                                confirmAction: { prompt = $0 })
            }
        case .activity:
            MacActivityView(store: store)
                .navigationTitle("Activity")
                .toolbar { refreshToolbar }
        case .settings:
            MacSettingsView(store: store, notifications: notifications)
                .navigationTitle("Settings")
                .toolbar { refreshToolbar }
        }
    }

    private var refreshToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button { store.refreshVisible() } label: {
                Label("Reload workspace", systemImage: "arrow.clockwise")
            }
            .keyboardShortcut("r")
            .disabled(store.loadingWorkspace)
        }
    }

    private func actionStatus(_ message: String) -> some View {
        HStack {
            Text(message).frame(maxWidth: .infinity, alignment: .leading)
            if store.pendingAction != nil {
                Button("Check Request") { Task { await store.submitAction() } }
                    .disabled(store.performingAction)
            }
            Button { store.forgetAction() } label: { Label("Dismiss", systemImage: "xmark") }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(store.performingAction)
        }
        .padding(12)
        .font(.callout)
    }
}

private struct MacDeploySelection: Identifiable {
    let project: ProjectSummary
    let branch: String
    var id: String { "\(project.id)#\(branch)" }
}

private struct MacWelcomeView: View {
    let store: MacStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var nonce: AppleSignInNonce?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 34))
                .accessibilityHidden(true)
            Text("runsnext").font(.largeTitle.bold())
            Text("Your CircleCI builds and Vercel deployments, on Mac and iPhone.")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if store.baseURL == nil {
                Text("Configure the runsnext backend URL before signing in.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                SignInWithAppleButton(.continue) { request in
                    nonce = try? AppleSignInNonce()
                    request.nonce = nonce?.hashed
                } onCompletion: { result in
                    let requestNonce = nonce
                    nonce = nil
                    Task { await store.signIn(result, nonce: requestNonce) }
                }
                .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
                .frame(width: 220, height: 40)
                .disabled(store.isStarting)
                if store.isStarting { ProgressView().controlSize(.small).accessibilityLabel("Signing in") }
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A run row in the workspace window that opens the run's details, with the menu's hover fill.
struct WorkspaceRowButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder let label: Label
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label
                .padding(.horizontal, RunMetrics.rowInset)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: AppChrome.radiusMedium, style: .continuous)
                        .fill(isHovered ? AppChrome.rowHover : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .pointingHandCursor()
        .help("Show run details")
        .accessibilityHint("Show run details")
    }
}

/// A section's name above its rows, as the menu's Pending approvals header.
struct WorkspaceSectionHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack {
            Text(title)
                .font(RunType.sectionHeader)
                .foregroundStyle(AppChrome.text)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing
        }
        .padding(.horizontal, RunMetrics.rowInset)
        .padding(.top, 6)
    }
}

extension WorkspaceSectionHeader where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

struct MacLoadError: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Label(message, systemImage: "exclamationmark.triangle")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Try Again", action: retry)
        }
        .padding(12)
    }
}
