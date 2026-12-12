import Darwin
import Foundation

public enum GroqCredential {
    public static let maxCredentialFileBytes: off_t = 65_536

    public static func load(from path: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw CredentialError.unreadable }
        let fd = Darwin.open(trimmed, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ELOOP {
                throw CredentialError.unsafeFile
            }
            throw CredentialError.unreadable
        }
        defer { Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            throw CredentialError.unreadable
        }
        // Reject non-regular files, files > 64 KiB, and group/world-readable credential files.
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0,
              info.st_size <= maxCredentialFileBytes,
              (info.st_mode & 0o077) == 0 else {
            throw CredentialError.unsafeFile
        }

        let count = Int(info.st_size)
        var data = Data(count: count)
        let bytesRead = data.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return -1 }
            var total = 0
            while total < count {
                let n = Darwin.read(fd, base.advanced(by: total), count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if n == 0 { break }
                total += n
            }
            return total
        }
        guard bytesRead == count else {
            throw CredentialError.unreadable
        }
        defer { data.resetBytes(in: 0..<data.count) }
        guard let contents = String(data: data, encoding: .utf8) else {
            throw CredentialError.unreadable
        }
        return try parse(contents)
    }

    public static func parse(_ contents: String) throws -> String {
        var result: String?
        for line in contents.components(separatedBy: .newlines) {
            var entry = line.trimmingCharacters(in: .whitespaces)
            if entry.hasPrefix("export ") { entry = String(entry.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
            guard !entry.hasPrefix("#"), let separator = entry.firstIndex(of: "=") else { continue }
            let name = entry[..<separator].trimmingCharacters(in: .whitespaces)
            guard name == "GROQ_API_KEY" else { continue }
            guard result == nil else { throw CredentialError.invalid }
            var value = entry[entry.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            if value.first == "\"" || value.first == "'" {
                let quote = value.removeFirst()
                guard let end = value.firstIndex(of: quote) else { throw CredentialError.invalid }
                let suffix = value[value.index(after: end)...].trimmingCharacters(in: .whitespaces)
                guard suffix.isEmpty || suffix.hasPrefix("#") else { throw CredentialError.invalid }
                value = String(value[..<end])
            } else if let comment = value.range(of: " #") { value = String(value[..<comment.lowerBound]) }
            guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0.isNewline }) else {
                throw CredentialError.invalid
            }
            result = value
        }
        guard let result else { throw CredentialError.invalid }
        return result
    }

    public enum CredentialError: LocalizedError, Equatable {
        case unreadable, invalid, unsafeFile
        public var errorDescription: String? {
            switch self {
            case .unreadable: "Groq env 파일을 읽지 못했습니다. 설정에서 파일 위치를 확인해 주세요."
            case .invalid: "env 파일에 올바른 GROQ_API_KEY 항목이 하나 있어야 합니다."
            case .unsafeFile: "보안상 안전하지 않은 env 파일(심볼릭 링크, 크기 초과 또는 권한 0o600 아님)입니다. Keychain으로 이관해 주세요."
            }
        }
    }
}
