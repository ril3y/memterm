import SwiftTerm
import MemtermCore

extension LocalProcessTerminalView {
    /// Every pty start in memterm goes through here. SwiftTerm's child
    /// closes nothing before execve, so first every descriptor memterm has
    /// open is marked close-on-exec: other tabs' masters (one SwiftTerm's
    /// reader still owns after an instant exit included) and helper pipes
    /// stay out of the new shell. Then the new master is marked too, so
    /// children started before the next sweep never see it either.
    func startProcessKeepingMasterPrivate(executable: String, args: [String] = [], environment: [String]? = nil,
                                          execName: String? = nil, currentDirectory: String? = nil) {
        PtyDescriptors.closeOnExecAll()
        startProcess(executable: executable, args: args, environment: environment,
                     execName: execName, currentDirectory: currentDirectory)
        if process.running { PtyDescriptors.closeOnExec(process.childfd) }
    }
}
