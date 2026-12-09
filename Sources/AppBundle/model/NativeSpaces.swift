import AppKit
import Common
import PrivateApi

// AeroSpace doesn't emulate workspaces. Every native macOS Space ("Desktop N" in Mission Control) is a Workspace.
// The user creates, deletes and switches Spaces with the native macOS means, AeroSpace only tiles the windows of the
// visible Spaces. Spaces are observed with read-only private SkyLight API, which works with SIP enabled

struct NativeSpace: Equatable, Sendable {
    let id: UInt64
    /// false for macOS native fullscreen app Spaces. AeroSpace leaves their windows alone
    let isUserSpace: Bool
}

struct NativeDisplay: Equatable, Sendable {
    /// Top left corners of the monitors that show the Spaces of the display. There is more than one monitor only if
    /// "Displays have separate Spaces" is turned off. The first monitor is the main one
    let monitorPoints: [CGPoint]
    let currentSpaceId: UInt64?
    /// In Mission Control order
    let spaces: [NativeSpace]
}

/// Identifies a Workspace backed by a native Space
struct SpaceSlot: Hashable, Sendable {
    let spaceId: UInt64
    /// Only set when one Space spans several monitors ("Displays have separate Spaces" is off).
    /// Each monitor gets its own Workspace then
    let monitorPoint: CGPoint?
}

struct NativeSpacesSnapshot: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let slot: SpaceSlot
        let name: String
        let monitorPoint: CGPoint
        /// "Desktop N" in Mission Control and "Switch to Desktop N" keyboard shortcut
        let desktopNumber: Int
    }

    let entries: [Entry]
    /// Current Spaces of all displays, including fullscreen app Spaces
    let currentSpaceIds: Set<UInt64>
    /// The Space of the display that has keyboard focus
    let activeSpaceId: UInt64?

    init(_ displays: [NativeDisplay], activeSpaceId: UInt64?) {
        var entries: [Entry] = []
        var desktopNumber = 0
        for display in displays {
            for space in display.spaces where space.isUserSpace {
                desktopNumber += 1
                for (index, point) in display.monitorPoints.enumerated() {
                    entries.append(Entry(
                        slot: SpaceSlot(spaceId: space.id, monitorPoint: display.monitorPoints.count > 1 ? point : nil),
                        name: index == 0 ? String(desktopNumber) : "\(desktopNumber)@\(index + 1)",
                        monitorPoint: point,
                        desktopNumber: desktopNumber,
                    ))
                }
            }
        }
        self.entries = entries
        self.currentSpaceIds = displays.compactMap(\.currentSpaceId).toSet()
        self.activeSpaceId = activeSpaceId
    }

    var visibleEntries: [Entry] { entries.filter { currentSpaceIds.contains($0.slot.spaceId) } }

    func entries(spaceId: UInt64) -> [Entry] { entries.filter { $0.slot.spaceId == spaceId } }

    /// The entry of the Space, if the window belongs to exactly one user Space
    func entry(windowSpaceIds: [UInt64], windowCenter: CGPoint?) -> Entry? {
        guard let spaceId = windowSpaceIds.singleOrNil() else { return nil } // No Space (minimized, hidden) or sticky
        let candidates = entries(spaceId: spaceId)
        if candidates.count <= 1 { return candidates.first }
        guard let windowCenter else { return candidates.first }
        return candidates.minBy { ($0.monitorPoint - windowCenter).vectorLength }
    }
}

protocol NativeSpacesApi {
    /// false in unit tests (unless a fake is installed). AeroSpace falls back to virtual workspaces then
    @MainActor var isEnabled: Bool { get }
    /// nil if the information is unavailable
    @MainActor func snapshot() -> NativeSpacesSnapshot?
    /// Empty for minimized windows, windows of hidden apps and closed windows. More than one for sticky windows
    @MainActor func spaceIds(windowId: UInt32) -> [UInt64]
    /// Returns an error message on failure
    @MainActor func switchToDesktop(_ desktopNumber: Int) -> String?
    /// Ordinary windows (pid -> window ids) that are on a single user Space that isn't visible
    @MainActor func windowsOnHiddenSpaces(_ snapshot: NativeSpacesSnapshot) -> [pid_t: Set<UInt32>]
}

@MainActor var nativeSpacesApi: NativeSpacesApi = isUnitTest ? DisabledNativeSpacesApi() : CgsNativeSpacesApi()
@MainActor var isNativeSpacesMode: Bool { nativeSpacesApi.isEnabled }

struct DisabledNativeSpacesApi: NativeSpacesApi {
    var isEnabled: Bool { false }
    func snapshot() -> NativeSpacesSnapshot? { nil }
    func spaceIds(windowId: UInt32) -> [UInt64] { [] }
    func switchToDesktop(_ desktopNumber: Int) -> String? { "Native Spaces are not available" }
    func windowsOnHiddenSpaces(_ snapshot: NativeSpacesSnapshot) -> [pid_t: Set<UInt32>] { [:] }
}

final class CgsNativeSpacesApi: NativeSpacesApi {
    private let connection = CGSMainConnectionID()

    var isEnabled: Bool { true }

    func snapshot() -> NativeSpacesSnapshot? {
        guard let rawDisplays = CGSCopyManagedDisplaySpaces(connection) as? [[String: Any]], !rawDisplays.isEmpty else { return nil }
        var uuidToMonitorPoint: [String: CGPoint] = [:]
        for screen in NSScreen.screens {
            if let uuid = screen.displayUuid {
                uuidToMonitorPoint[uuid] = screen.frame.monitorFrameNormalized().topLeftCorner
            }
        }
        let displays: [NativeDisplay] = rawDisplays.compactMap { raw in
            guard let identifier = raw["Display Identifier"] as? String else { return nil }
            let monitorPoints: [CGPoint] = if identifier == "Main" { // "Displays have separate Spaces" is off
                [mainMonitor.rect.topLeftCorner] + sortedMonitors.map(\.rect.topLeftCorner).filter { $0 != mainMonitor.rect.topLeftCorner }
            } else if let point = uuidToMonitorPoint[identifier.uppercased()] {
                [point]
            } else {
                []
            }
            if monitorPoints.isEmpty { return nil }
            let spaces: [NativeSpace] = (raw["Spaces"] as? [[String: Any]] ?? []).compactMap { space in
                guard let id = (space["ManagedSpaceID"] as? NSNumber)?.uint64Value else { return nil }
                return NativeSpace(id: id, isUserSpace: (space["type"] as? NSNumber)?.intValue == 0)
            }
            let current = ((raw["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? NSNumber)?.uint64Value
            return NativeDisplay(monitorPoints: monitorPoints, currentSpaceId: current, spaces: spaces)
        }
        if displays.isEmpty { return nil }
        return NativeSpacesSnapshot(displays, activeSpaceId: CGSGetActiveSpace(connection))
    }

    func spaceIds(windowId: UInt32) -> [UInt64] {
        guard let raw = CGSCopySpacesForWindows(connection, 0x7, [NSNumber(value: windowId)] as CFArray) as? [NSNumber] else { return [] }
        return raw.map(\.uint64Value)
    }

    func windowsOnHiddenSpaces(_ snapshot: NativeSpacesSnapshot) -> [pid_t: Set<UInt32>] {
        let hiddenSpaceIds = snapshot.entries.map(\.slot.spaceId).toSet().subtracting(snapshot.currentSpaceIds)
        if hiddenSpaceIds.isEmpty { return [:] }
        let infos = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var result: [pid_t: Set<UInt32>] = [:]
        for info in infos where (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 {
            guard let windowId = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let spaceId = spaceIds(windowId: windowId).singleOrNil(),
                  hiddenSpaceIds.contains(spaceId)
            else { continue }
            result[pid, default: []].insert(windowId)
        }
        return result
    }

    func switchToDesktop(_ desktopNumber: Int) -> String? {
        guard let shortcut = desktopShortcut(desktopNumber) else {
            return "Can't switch to Desktop \(desktopNumber). Enable the 'Switch to Desktop \(desktopNumber)' shortcut in " +
                "System Settings > Keyboard > Keyboard Shortcuts > Mission Control"
        }
        if let mode = activeMode, config.modes[mode]?.bindings.values.contains(where: {
            $0.keyCode.carbonKeyCode == UInt32(shortcut.keyCode) && $0.modifiers.cgEventFlags == shortcut.flags
        }) == true {
            return "Can't switch to Desktop \(desktopNumber). Its macOS shortcut is also an AeroSpace binding"
        }
        let source = CGEventSource(stateID: .hidSystemState)
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: isDown) else {
                return "Can't create a keyboard event"
            }
            event.flags = shortcut.flags
            event.post(tap: .cghidEventTap)
        }
        return nil
    }

    /// "Switch to Desktop N" shortcuts are symbolic hotkeys 118 (Desktop 1) ... 133 (Desktop 16)
    private func desktopShortcut(_ desktopNumber: Int) -> (keyCode: CGKeyCode, flags: CGEventFlags)? {
        guard (1 ... 16).contains(desktopNumber) else { return nil }
        guard let hotkeys = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString) as? [String: Any],
              let hotkey = hotkeys[String(117 + desktopNumber)] as? [String: Any],
              (hotkey["enabled"] as? NSNumber)?.boolValue == true,
              let parameters = (hotkey["value"] as? [String: Any])?["parameters"] as? [NSNumber],
              parameters.count == 3
        else { return nil }
        return (CGKeyCode(parameters[1].intValue), CGEventFlags(rawValue: parameters[2].uint64Value))
    }
}

extension NSEvent.ModifierFlags {
    fileprivate var cgEventFlags: CGEventFlags {
        var result: CGEventFlags = []
        if contains(.shift) { result.insert(.maskShift) }
        if contains(.control) { result.insert(.maskControl) }
        if contains(.option) { result.insert(.maskAlternate) }
        if contains(.command) { result.insert(.maskCommand) }
        return result
    }
}

extension NSScreen {
    fileprivate var displayUuid: String? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = unsafe CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
        else { return nil }
        return (CFUUIDCreateString(nil, uuid) as String?)?.uppercased()
    }
}
