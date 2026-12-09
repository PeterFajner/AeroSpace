import AppKit
import Common

/// Stops AeroSpace from switching the user to another app unless the user asked for it.
///
/// At the end of every session AeroSpace re-syncs macOS focus to the window it believes is
/// focused. When that belief drifts (a window it doesn't track is in front: a fullscreen game, an
/// Electron window, ...), any background session — a read-only `list-windows` from a status bar,
/// an app launching or opening a window — activated a stale window such as Terminal or Preview.
///
/// Rule: activating a *different* app than the frontmost one is allowed only for explicit user
/// actions. Focus moves within the frontmost app are untouched.
@MainActor
func shouldSuppressNativeFocus(targetPid: pid_t) -> Bool {
    if backgroundNativeFocusAllowed { return false }
    guard let front = NSWorkspace.shared.frontmostApplication,
          front.processIdentifier != targetPid
    else { return false }
    return !isUserInitiatedFocusChange(refreshSessionEvent)
}

/// For AeroSpace's own follow-ups to something the user just did (closing the focused window,
/// cmd-h), where it intentionally hands focus to another app.
@MainActor
func withBackgroundNativeFocusAllowed(_ body: () -> Void) {
    let old = backgroundNativeFocusAllowed
    backgroundNativeFocusAllowed = true
    defer { backgroundNativeFocusAllowed = old }
    body()
}

@MainActor private var backgroundNativeFocusAllowed = false

private func isUserInitiatedFocusChange(_ event: RefreshSessionEvent?) -> Bool {
    switch event {
        case .hotkeyBinding, .menuBarButton, .focusFollowsMouse, .startup: true
        case .socketServer(let args): focusChangingCommands.contains(type(of: args).info.kind)
        default: false
    }
}

/// CLI commands whose purpose is to move focus. Everything else (list-*, subscribe, config, ...)
/// must never activate another app.
private let focusChangingCommands: Set<CmdKind> = [
    .focus, .focusBackAndForth, .focusMonitor,
    .workspace, .workspaceBackAndForth, .summonWorkspace,
    .moveNodeToWorkspace, .moveNodeToMonitor, .moveWorkspaceToMonitor,
    .triggerBinding,
]
