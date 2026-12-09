import AppKit
import Common

struct WorkspaceBackAndForthCommand: Command {
    let args: WorkspaceBackAndForthCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = false

    func run(_ env: CmdEnv, _ io: CmdIo) -> BinaryExitCode {
        guard let prevFocusedWorkspace else { return .fail }
        if isNativeSpacesMode {
            return switchToNativeSpace(prevFocusedWorkspace).map { .fail(io.err($0)) } ?? .succ
        }
        return .from(bool: prevFocusedWorkspace.focusWorkspace())
    }
}
