import Foundation

/// FR-68/69: the Mac side of the helper wire contract (see HostHelperScript).
public enum HostHelperError: Error, Equatable {
    case invalidRequest(String)
    case malformedResponse(String)
    case responseTooLarge
    /// The helper ran and refused, with its reason.
    case helper(String)
}

public struct HostHelperRequest: Equatable, Sendable {
    public static let allowedKeys: Set<String> = ["root", "ws", "rev", "path", "name", "pid", "start", "store", "head", "keep", "digest", "pdigest", "tty"]

    public var op: String
    public var fields: [(key: String, value: String)]
    public var payload: Data?

    public init(op: String, fields: [(key: String, value: String)] = [], payload: Data? = nil) {
        self.op = op
        self.fields = fields
        self.payload = payload
    }

    public static func == (a: HostHelperRequest, b: HostHelperRequest) -> Bool {
        a.op == b.op && a.payload == b.payload
            && a.fields.map(\.key) == b.fields.map(\.key) && a.fields.map(\.value) == b.fields.map(\.value)
    }

    /// The stdin bytes. Every value is checked here so one value per line is
    /// unambiguous on the host; the helper checks again.
    public func encode() throws -> Data {
        guard op.range(of: "^[a-z][a-z-]{0,31}$", options: .regularExpression) != nil else {
            throw HostHelperError.invalidRequest("op")
        }
        var text = op + "\n"
        for (key, value) in fields {
            guard Self.allowedKeys.contains(key) else { throw HostHelperError.invalidRequest("key \(key)") }
            guard value.utf8.count <= HostRecord.maxPathBytes,
                  !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else {
                throw HostHelperError.invalidRequest("value for \(key)")
            }
            text += "\(key)=\(value)\n"
        }
        if let payload {
            guard payload.count <= HostRecord.maxRecordBytes,
                  !payload.contains(UInt8(ascii: "\n")), !payload.contains(UInt8(ascii: "\r")),
                  !payload.contains(0) else {
                throw HostHelperError.invalidRequest("payload")
            }
            text += "len=\(payload.count)\n\n"
            var data = Data(text.utf8)
            data.append(payload)
            data.append(UInt8(ascii: "\n"))
            return data
        }
        return Data((text + "\n").utf8)
    }
}

public struct HostHelperFrame: Equatable, Sendable {
    public let key: String
    public let value: Data
    public var text: String? { String(data: value, encoding: .utf8) }
}

public struct HostHelperResponse: Equatable, Sendable {
    public static let maxBytes = 1 << 20
    public static let maxFrames = 8192

    public let frames: [HostHelperFrame]

    /// Strict parse: the response must start with the begin marker (a login
    /// banner or MOTD before it voids the response), every frame must be
    /// complete, and the end marker's count must match. A helper `error`
    /// frame becomes `.helper(reason)`.
    public static func parse(_ data: Data) throws -> HostHelperResponse {
        guard data.count <= maxBytes else { throw HostHelperError.responseTooLarge }
        let bytes = [UInt8](data)
        var i = 0
        func line() throws -> String {
            guard let nl = bytes[i...].firstIndex(of: 10) else { throw HostHelperError.malformedResponse("truncated") }
            guard let s = String(bytes: bytes[i..<nl], encoding: .utf8) else {
                throw HostHelperError.malformedResponse("header encoding")
            }
            i = nl + 1
            return s
        }
        guard try line() == "B mth1" else { throw HostHelperError.malformedResponse("begin marker") }
        var frames: [HostHelperFrame] = []
        while true {
            let header = try line()
            let parts = header.split(separator: " ", omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == "E" {
                guard let n = Int(parts[1]), n == frames.count else { throw HostHelperError.malformedResponse("count") }
                guard i == bytes.count else { throw HostHelperError.malformedResponse("trailing bytes") }
                break
            }
            guard parts.count == 3, parts[0] == "F",
                  parts[1].range(of: "^[a-z][a-z0-9_]{0,31}$", options: .regularExpression) != nil,
                  parts[2].allSatisfy(\.isASCII), let len = Int(parts[2]), len >= 0, len <= maxBytes else {
                throw HostHelperError.malformedResponse("frame header")
            }
            guard frames.count < maxFrames else { throw HostHelperError.malformedResponse("too many frames") }
            guard i + len < bytes.count, bytes[i + len] == 10 else { throw HostHelperError.malformedResponse("frame body") }
            frames.append(HostHelperFrame(key: String(parts[1]), value: Data(bytes[i..<(i + len)])))
            i += len + 1
        }
        if let error = frames.first(where: { $0.key == "error" }) {
            throw HostHelperError.helper(error.text ?? "error")
        }
        return HostHelperResponse(frames: frames)
    }

    public func value(_ key: String) -> String? { frames.first { $0.key == key }?.text }
    public func values(_ key: String) -> [String] { frames.filter { $0.key == key }.compactMap(\.text) }
    public func data(_ key: String) -> Data? { frames.first { $0.key == key }?.value }
    public var capabilities: Set<String> { Set(values("cap")) }
}

extension HostStorageClass {
    /// From a helper `storage` response: an unusable target (dangling link,
    /// not a directory) is unverified, whatever its parent sits on.
    public static func classify(response: HostHelperResponse) -> HostStorageClass {
        if response.value("unusable") != nil { return .unverified }
        return classify(fstype: response.value("fstype"))
    }

    /// Classifies the filesystem type the helper reported for a directory.
    /// RAM-backed types are volatile; ordinary disk and network filesystems
    /// are only a persistent *candidate* until the same store marker is seen
    /// across distinct boots; layered/unknown types are unverified.
    public static func classify(fstype: String?) -> HostStorageClass {
        guard let t = fstype?.lowercased(), !t.isEmpty else { return .unverified }
        switch t {
        case "rootfs", "tmpfs", "ramfs", "devtmpfs":
            return .volatile
        case "ext2", "ext3", "ext4", "xfs", "btrfs", "zfs", "f2fs", "jfs", "reiserfs", "nilfs2",
             "apfs", "hfs", "ufs", "nfs", "nfs4", "cifs", "smb3", "smbfs":
            return .persistentCandidate
        default:
            return .unverified
        }
    }
}
