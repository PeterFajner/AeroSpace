import Common
import Foundation
import SwiftUI

@MainActor
public func menuBar(viewModel: TrayMenuModel) -> some Scene { // todo should it be converted to "SwiftUI struct"?
    MenuBarExtra {
        VStack(alignment: .leading, spacing: 2) {
            let shortIdentification = "\(aeroSpaceAppName) v\(aeroSpaceAppVersion) \(gitShortHash)"
            let identification      = "\(aeroSpaceAppName) v\(aeroSpaceAppVersion) \(gitHash)"
            HStack {
                Text(shortIdentification).foregroundStyle(Color.secondary)
                Spacer()
                Button { identification.copyToClipboard() } label: { Image(systemName: "doc.on.doc") }
                    .keyboardShortcut("C", modifiers: .command)
                    .help("Copy version to clipboard")
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            Divider()

            if viewModel.axPermissionStatus == .granted {
                if let token: RunSessionGuard = .isServerEnabled, viewModel.lastReloadConfigContainedWarnings {
                    Button {
                        Task.startUnstructured {
                            try await runLightSession(.menuBarButton, token) {
                                let args: ReloadConfigCmdArgs = ReloadConfigCmdArgs(rawArgs: []).copy(\.warningsAsErrors, true)
                                _ = await reloadConfig_nonCancellable(args: args)
                            }
                        }
                    } label: {
                        Label("Config contains warnings...", systemImage: "exclamationmark.triangle.fill")
                    }
                    Divider()
                }
                if let token: RunSessionGuard = .isServerEnabled {
                    Text("Workspaces").font(.caption).foregroundStyle(Color.secondary).padding(.horizontal, 6)
                    TreeMenuView(token: token).environmentObject(viewModel)
                    Divider()
                    pinnedLayoutButtons(viewModel: viewModel, token: token)
                    Divider()
                }
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/sponsors/nikitabobko").orDie())
                    viewModel.sponsorshipMessage = sponsorshipPrompts.randomElement().orDie()
                } label: {
                    VStack(alignment: .leading) {
                        Text("Sponsor AeroSpace on GitHub")
                        Text(viewModel.sponsorshipMessage).font(.caption).foregroundStyle(Color.secondary)
                    }
                }
                Divider()
                Button(viewModel.isEnabled ? "Disable" : "Enable") {
                    Task.startUnstructured {
                        try await runLightSession(.menuBarButton, .forceRun) {
                            _ = await EnableCommand(args: EnableCmdArgs(rawArgs: [], targetState: .toggle))
                                .run(.defaultEnv, .emptyStdin)
                        }
                    }
                }.keyboardShortcut("E", modifiers: .command)
                getExperimentalUISettingsMenu(viewModel: viewModel)
                    .menuStyle(.borderlessButton)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                openConfigButton()
                reloadConfigButton(warningsAsErrors: false)
            } else {
                Button("AeroSpace requires accessibility permission to move windows") {
                    viewModel.axPermissionStatus = .waitingWithPrompt
                }
            }
            Button("Quit \(aeroSpaceAppName)") {
                Task.startUnstructured {
                    terminationHandler?.beforeTermination()
                    terminateApp()
                }
            }.keyboardShortcut("Q", modifiers: .command)
        }
        .buttonStyle(MenuRowButtonStyle())
        .padding(6)
        .frame(width: 380)
    } label: {
        switch (viewModel.axPermissionStatus, viewModel.isEnabled) {
            case (.granted, true):
                MenuBarLabel().environmentObject(viewModel)
            case (.granted, false):
                Image(systemName: "pause.circle.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            case (_, _):
                Image(systemName: "exclamationmark.triangle.fill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
        }
    }
    .menuBarExtraStyle(.window)
}

/// Makes buttons in the `.window` style menu bar extra look like menu items
struct MenuRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MenuRow(configuration: configuration)
    }

    private struct MenuRow: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isHovered || configuration.isPressed ? Color.accentColor.opacity(0.8) : Color.clear),
                )
                .foregroundStyle(isHovered || configuration.isPressed ? Color.white : Color.primary)
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}

@MainActor @ViewBuilder
private func pinnedLayoutButtons(viewModel: TrayMenuModel, token: RunSessionGuard) -> some View {
    let run = { (body: @escaping @MainActor () async -> Void) in
        _ = Task.startUnstructured {
            try await runLightSession(.menuBarButton, token) { await body() }
        }
    }
    Button {
        run { await pinCurrentLayout() }
    } label: {
        VStack(alignment: .leading) {
            Text(viewModel.pinnedLayoutDate == nil ? "Pin current layout" : "Re-pin current layout")
            Text("Windows that reappear, e.g. after reopening an app, go back to their pinned places")
                .font(.caption)
                .foregroundStyle(Color.secondary)
        }
    }
    if let date = viewModel.pinnedLayoutDate {
        Button("Restore pinned layout (pinned \(date.formatted(date: .abbreviated, time: .shortened)))") {
            run { await restorePinnedLayout() }
        }
        Button("Unpin layout") {
            run { unpinLayout() }
        }
    }
}

@MainActor @ViewBuilder
func openConfigButton(showShortcutGroup: Bool = false) -> some View {
    let editor = getTextEditorToOpenConfig()
    let button = Button("Open config in '\(editor.lastPathComponent)'") {
        let fallbackConfig: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: configDotfileName)
        switch findCustomConfigUrl() {
            case .file(let url):
                url.open(with: editor)
            case .noCustomConfigExists:
                _ = try? FileManager.default.copyItem(atPath: defaultConfigUrl.path, toPath: fallbackConfig.path)
                fallbackConfig.open(with: editor)
            case .ambiguousConfigError:
                fallbackConfig.open(with: editor)
        }
    }.keyboardShortcut(",", modifiers: .command)
    switch showShortcutGroup {
        case true: shortcutGroup(label: Text("⌘ ,"), content: button)
        case false: button
    }
}

@MainActor @ViewBuilder
func reloadConfigButton(showShortcutGroup: Bool = false, warningsAsErrors: Bool) -> some View {
    if let token: RunSessionGuard = .isServerEnabled {
        let button = Button("Reload config") {
            Task.startUnstructured {
                try await runLightSession(.menuBarButton, token) {
                    let args: ReloadConfigCmdArgs = ReloadConfigCmdArgs(rawArgs: []).copy(\.warningsAsErrors, warningsAsErrors)
                    _ = await reloadConfig_nonCancellable(args: args)
                }
            }
        }.keyboardShortcut("R", modifiers: .command)
        switch showShortcutGroup {
            case true: shortcutGroup(label: Text("⌘ R"), content: button)
            case false: button
        }
    }
}

func shortcutGroup(label: some View, content: some View) -> some View {
    GroupBox {
        VStack(alignment: .trailing, spacing: 6) {
            label
                .foregroundStyle(Color.secondary)
            content
        }
    }
}

func getTextEditorToOpenConfig() -> URL {
    NSWorkspace.shared.urlForApplication(toOpen: findCustomConfigUrl().urlOrNil ?? defaultConfigUrl)?
        .takeIf { $0.lastPathComponent != "Xcode.app" } // Blacklist Xcode. It is too heavy to open plain text files
        ?? URL(filePath: "/System/Applications/TextEdit.app")
}
