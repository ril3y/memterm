import Foundation
import SwiftTerm
import MemtermCore

extension LocalProcessTerminalView {
    /// Every pty start in memterm goes through here (PtyDescriptors has the
    /// why). Under the shared spawn lock: every open descriptor is marked
    /// close-on-exec, the shell starts, its new master is marked. A failed
    /// mark does not stop the tab, which would be worse than the leak; it is
    /// logged so it can be found.
    func startProcessKeepingMasterPrivate(executable: String, args: [String] = [], environment: [String]? = nil,
                                          execName: String? = nil, currentDirectory: String? = nil) {
        let protected = PtyDescriptors.startTerminal {
            startProcess(executable: executable, args: args, environment: environment,
                         execName: execName, currentDirectory: currentDirectory)
            return process.running ? process.childfd : nil
        }
        if !protected {
            NSLog("memterm: could not keep other descriptors out of a new terminal (%@)", executable)
        }
    }
}
