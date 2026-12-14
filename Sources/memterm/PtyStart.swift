import SwiftTerm
import MemtermCore

extension LocalProcessTerminalView {
    /// Every pty start in memterm goes through here: start, then mark the
    /// master close-on-exec so shells started later never inherit it (see
    /// PtyDescriptors). The start and the mark both run on the main thread,
    /// and nothing else forks from it in between.
    func startProcessKeepingMasterPrivate(executable: String, args: [String] = [], environment: [String]? = nil,
                                          execName: String? = nil, currentDirectory: String? = nil) {
        startProcess(executable: executable, args: args, environment: environment,
                     execName: execName, currentDirectory: currentDirectory)
        if process.running { PtyDescriptors.closeOnExec(process.childfd) }
    }
}
