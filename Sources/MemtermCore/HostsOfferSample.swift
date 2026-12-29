import Foundation

/// Codex review 2026-12-27 §4: the "Reopen as a Hosts tab" offer is decided
/// from a foreground-job sample the caller already took (argv read between
/// two start-time reads). argv decides first, with no system call: only a
/// plain `ssh host` the offer can carry reaches `confirm`, the caller's
/// kernel check that the executable really is a supported ssh and the
/// process is still the sampled one.
public enum HostsOfferSample {
    public static func endpoint(argv: [String], confirm: () -> Bool) -> HostEndpoint? {
        guard let endpoint = HostEndpoint.fromSSHArgv(argv), confirm() else { return nil }
        return endpoint
    }
}
