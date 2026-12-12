import Darwin
import Foundation

public enum PrivateAtomicFileIO {
    private static let macOSSystemRootSymlinks: Set<String> = ["var", "tmp", "etc"]

    private static func standardizedAbsoluteComponents(_ url: URL) throws -> [String] {
        let rawPath = url.path
        guard !rawPath.isEmpty, !rawPath.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let rawParts = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var resolved: [String] = []
        for comp in rawParts {
            if comp == "." || comp.isEmpty { continue }
            if comp == ".." {
                throw WorkspaceError.invalidAsset
            }
            resolved.append(comp)
        }
        return resolved
    }

    private static func normalizedRootComponents(_ components: [String]) -> [String] {
        guard let first = components.first, macOSSystemRootSymlinks.contains(first) else {
            return components
        }
        var rootLinkStat = stat()
        if Darwin.lstat("/" + first, &rootLinkStat) == 0,
           (rootLinkStat.st_mode & S_IFMT) == S_IFLNK {
            return ["private"] + components
        }
        return components
    }

    private static func openVerifiedRelativePath(
        from startFD: Int32,
        components: [String],
        createIfMissing: Bool,
        permissions: mode_t,
        chmodFinal: Bool
    ) throws -> Int32 {
        var currentFD = Darwin.dup(startFD)
        guard currentFD >= 0 else {
            throw WorkspaceError.storageUnavailable
        }
        for (index, comp) in components.enumerated() {
            var created = false
            var nextFD = Darwin.openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if nextFD < 0 && createIfMissing && errno == ENOENT {
                if Darwin.mkdirat(currentFD, comp, permissions) == 0 {
                    created = true
                    nextFD = Darwin.openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                } else if errno == EEXIST {
                    nextFD = Darwin.openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                }
            }
            guard nextFD >= 0 else {
                let err = errno
                Darwin.close(currentFD)
                if err == ELOOP || err == ENOTDIR {
                    throw WorkspaceError.invalidAsset
                }
                throw WorkspaceError.storageUnavailable
            }
            if created || (createIfMissing && chmodFinal && index == components.count - 1) {
                _ = Darwin.fchmod(nextFD, permissions)
            }
            Darwin.close(currentFD)
            currentFD = nextFD
        }
        return currentFD
    }

    static func openVerifiedDirectoryFD(
        at directory: URL,
        trustedBase: URL? = nil,
        createIfMissing: Bool = false,
        permissions: mode_t = 0o700
    ) throws -> Int32 {
        let targetComponents = normalizedRootComponents(try standardizedAbsoluteComponents(directory))
        let rootFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard rootFD >= 0 else {
            throw WorkspaceError.storageUnavailable
        }
        defer { Darwin.close(rootFD) }

        if let trustedBase {
            let baseComponents = normalizedRootComponents(try standardizedAbsoluteComponents(trustedBase))
            guard targetComponents.count >= baseComponents.count,
                  Array(targetComponents.prefix(baseComponents.count)) == baseComponents else {
                throw WorkspaceError.invalidAsset
            }
            let remainder = Array(targetComponents.dropFirst(baseComponents.count))
            let baseFD = try openVerifiedRelativePath(
                from: rootFD,
                components: baseComponents,
                createIfMissing: createIfMissing,
                permissions: permissions,
                chmodFinal: remainder.isEmpty
            )
            if remainder.isEmpty {
                return baseFD
            }
            defer { Darwin.close(baseFD) }
            return try openVerifiedRelativePath(
                from: baseFD,
                components: remainder,
                createIfMissing: createIfMissing,
                permissions: permissions,
                chmodFinal: true
            )
        }

        return try openVerifiedRelativePath(
            from: rootFD,
            components: targetComponents,
            createIfMissing: createIfMissing,
            permissions: permissions,
            chmodFinal: true
        )
    }

    enum ItemPresence {
        case present(mode: mode_t)
        case missing
    }

    static func probeItemNoFollow(_ url: URL) throws -> ItemPresence {
        var st = stat()
        if Darwin.lstat(url.path, &st) == 0 {
            return .present(mode: st.st_mode & S_IFMT)
        }
        switch errno {
        case ENOENT:
            return .missing
        case ELOOP, ENOTDIR:
            throw WorkspaceError.invalidAsset
        default:
            throw WorkspaceError.storageUnavailable
        }
    }

    static func itemExistsNoFollow(_ url: URL) -> Bool {
        var st = stat()
        return Darwin.lstat(url.path, &st) == 0
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        var st = stat()
        return Darwin.lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func chmodRegularFileNoFollow(
        at url: URL,
        permissions: mode_t,
        trustedBase: URL? = nil
    ) throws {
        let leaf = url.lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let parentFD = try openVerifiedDirectoryFD(at: url.deletingLastPathComponent(), trustedBase: trustedBase)
        defer { Darwin.close(parentFD) }

        let fd = Darwin.openat(parentFD, leaf, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ELOOP || errno == ENOTDIR { throw WorkspaceError.invalidAsset }
            throw WorkspaceError.storageUnavailable
        }
        defer { Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw WorkspaceError.invalidAsset
        }
        guard Darwin.fchmod(fd, permissions) == 0 else {
            throw WorkspaceError.storageUnavailable
        }
    }

    @discardableResult
    static func unlinkFileIfExists(at url: URL, trustedBase: URL? = nil) throws -> Bool {
        let leaf = url.lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let parentFD = try openVerifiedDirectoryFD(at: url.deletingLastPathComponent(), trustedBase: trustedBase)
        defer { Darwin.close(parentFD) }

        var st = stat()
        if Darwin.fstatat(parentFD, leaf, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return false }
            throw WorkspaceError.storageUnavailable
        }
        guard (st.st_mode & S_IFMT) != S_IFDIR else {
            throw WorkspaceError.invalidAsset
        }
        if Darwin.unlinkat(parentFD, leaf, 0) == 0 {
            return true
        }
        if errno == ENOENT { return false }
        throw WorkspaceError.storageUnavailable
    }

    public static func ensurePrivateDirectory(
        _ directory: URL,
        trustedBase: URL? = nil,
        permissions: mode_t = 0o700
    ) throws {
        let fd = try openVerifiedDirectoryFD(
            at: directory,
            trustedBase: trustedBase,
            createIfMissing: true,
            permissions: permissions
        )
        Darwin.close(fd)
    }

    public static func assertNotSymlinkIfExists(_ url: URL, trustedBase: URL? = nil) throws {
        let leaf = url.lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let parent = url.deletingLastPathComponent()
        let parentFD = try openVerifiedDirectoryFD(at: parent, trustedBase: trustedBase)
        defer { Darwin.close(parentFD) }

        var st = stat()
        if Darwin.fstatat(parentFD, leaf, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw WorkspaceError.invalidAsset
            }
        } else if errno != ENOENT {
            throw WorkspaceError.invalidAsset
        }
    }

    public static func assertDirectoryNotSymlink(_ url: URL, trustedBase: URL? = nil) throws {
        let fd = try openVerifiedDirectoryFD(at: url, trustedBase: trustedBase)
        Darwin.close(fd)
    }

    public static func readRegularFileNoFollow(
        _ url: URL,
        maxBytes: Int,
        trustedBase: URL? = nil
    ) throws -> Data {
        let leaf = url.lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let parentFD = try openVerifiedDirectoryFD(at: url.deletingLastPathComponent(), trustedBase: trustedBase)
        defer { Darwin.close(parentFD) }

        let fd = Darwin.openat(parentFD, leaf, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ELOOP || errno == ENOTDIR { throw WorkspaceError.invalidAsset }
            throw WorkspaceError.storageUnavailable
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= off_t(maxBytes) else {
            throw WorkspaceError.invalidArchive
        }

        let length = Int(st.st_size)
        guard length > 0 else { return Data() }
        var buffer = Data(count: length)
        let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            var total = 0
            while total < length {
                let n = Darwin.read(fd, base.advanced(by: total), length - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if n == 0 { break }
                total += n
            }
            return total
        }
        guard bytesRead == length else { throw WorkspaceError.storageUnavailable }
        return buffer
    }

    static func validateRegularFileNoFollow(
        _ url: URL,
        maxBytes: Int64,
        trustedBase: URL? = nil
    ) throws {
        let leaf = url.lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let parentFD = try openVerifiedDirectoryFD(at: url.deletingLastPathComponent(), trustedBase: trustedBase)
        defer { Darwin.close(parentFD) }

        let fd = Darwin.openat(parentFD, leaf, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { throw WorkspaceError.missingAsset }
            if errno == ELOOP || errno == ENOTDIR { throw WorkspaceError.invalidAsset }
            throw WorkspaceError.storageUnavailable
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= off_t(maxBytes) else {
            throw WorkspaceError.invalidAsset
        }
    }

    public static func writeAtomicPrivateFile(
        _ data: Data,
        to destination: URL,
        permissions: mode_t = 0o600,
        trustedBase: URL? = nil
    ) throws {
        try writeAtomicPrivateFileImpl(data, to: destination, permissions: permissions, trustedBase: trustedBase, beforeCommitHook: {})
    }

    static func writeAtomicPrivateFile(
        _ data: Data,
        to destination: URL,
        permissions: mode_t = 0o600,
        trustedBase: URL? = nil,
        beforeCommitHook: () throws -> Void
    ) throws {
        try writeAtomicPrivateFileImpl(data, to: destination, permissions: permissions, trustedBase: trustedBase, beforeCommitHook: beforeCommitHook)
    }

    private static func writeAtomicPrivateFileImpl(
        _ data: Data,
        to destination: URL,
        permissions: mode_t,
        trustedBase: URL?,
        beforeCommitHook: () throws -> Void
    ) throws {
        let leaf = destination.lastPathComponent
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let parent = destination.deletingLastPathComponent()
        let parentFD = try openVerifiedDirectoryFD(at: parent, trustedBase: trustedBase)
        defer { Darwin.close(parentFD) }

        var initialParentStat = stat()
        guard Darwin.fstat(parentFD, &initialParentStat) == 0 else {
            throw WorkspaceError.storageUnavailable
        }

        var leafStat = stat()
        if Darwin.fstatat(parentFD, leaf, &leafStat, AT_SYMLINK_NOFOLLOW) == 0 {
            if (leafStat.st_mode & S_IFMT) != S_IFREG {
                throw WorkspaceError.invalidAsset
            }
        } else if errno != ENOENT {
            throw WorkspaceError.invalidAsset
        }

        let tempName = ".tmp-\(UUID().uuidString)"
        let fd = Darwin.openat(parentFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, permissions)
        guard fd >= 0 else {
            if errno == ELOOP { throw WorkspaceError.invalidAsset }
            throw WorkspaceError.storageUnavailable
        }

        var cleanupTemp = true
        var fdClosed = false
        defer {
            if !fdClosed {
                Darwin.close(fd)
            }
            if cleanupTemp {
                _ = Darwin.unlinkat(parentFD, tempName, 0)
            }
        }

        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return data.isEmpty }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                written += n
            }
            return true
        }
        guard ok else { throw WorkspaceError.storageUnavailable }
        _ = Darwin.fchmod(fd, permissions)
        _ = Darwin.fsync(fd)
        Darwin.close(fd)
        fdClosed = true

        try beforeCommitHook()

        // Re-verify the entire directory chain after temp preparation so parent directory swaps fail closed.
        let recheckFD = try openVerifiedDirectoryFD(at: parent, trustedBase: trustedBase)
        defer { Darwin.close(recheckFD) }
        var recheckStat = stat()
        guard Darwin.fstat(recheckFD, &recheckStat) == 0,
              recheckStat.st_dev == initialParentStat.st_dev,
              recheckStat.st_ino == initialParentStat.st_ino else {
            throw WorkspaceError.invalidAsset
        }
        var postLeafStat = stat()
        if Darwin.fstatat(parentFD, leaf, &postLeafStat, AT_SYMLINK_NOFOLLOW) == 0 {
            if (postLeafStat.st_mode & S_IFMT) != S_IFREG {
                throw WorkspaceError.invalidAsset
            }
        } else if errno != ENOENT {
            throw WorkspaceError.invalidAsset
        }

        guard Darwin.renameat(parentFD, tempName, parentFD, leaf) == 0 else {
            throw WorkspaceError.storageUnavailable
        }
        cleanupTemp = false
    }

    public static func copyOwnedRegularFile(
        from source: URL,
        to destination: URL,
        maxBytes: Int64 = 1_073_741_824,
        permissions: mode_t = 0o600,
        trustedSourceBase: URL? = nil,
        trustedDestBase: URL? = nil
    ) throws {
        try copyOwnedRegularFileImpl(
            from: source,
            to: destination,
            maxBytes: maxBytes,
            permissions: permissions,
            trustedSourceBase: trustedSourceBase,
            trustedDestBase: trustedDestBase,
            beforeCommitHook: {}
        )
    }

    static func copyOwnedRegularFile(
        from source: URL,
        to destination: URL,
        maxBytes: Int64 = 1_073_741_824,
        permissions: mode_t = 0o600,
        trustedSourceBase: URL? = nil,
        trustedDestBase: URL? = nil,
        beforeCommitHook: () throws -> Void
    ) throws {
        try copyOwnedRegularFileImpl(
            from: source,
            to: destination,
            maxBytes: maxBytes,
            permissions: permissions,
            trustedSourceBase: trustedSourceBase,
            trustedDestBase: trustedDestBase,
            beforeCommitHook: beforeCommitHook
        )
    }

    private static func copyOwnedRegularFileImpl(
        from source: URL,
        to destination: URL,
        maxBytes: Int64,
        permissions: mode_t,
        trustedSourceBase: URL?,
        trustedDestBase: URL?,
        beforeCommitHook: () throws -> Void
    ) throws {
        let sourceLeaf = source.lastPathComponent
        guard !sourceLeaf.isEmpty, sourceLeaf != ".", sourceLeaf != "..", !sourceLeaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let sourceParentFD = try openVerifiedDirectoryFD(at: source.deletingLastPathComponent(), trustedBase: trustedSourceBase)
        defer { Darwin.close(sourceParentFD) }

        let fd = Darwin.openat(sourceParentFD, sourceLeaf, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ELOOP || errno == ENOTDIR { throw WorkspaceError.invalidAsset }
            throw WorkspaceError.missingAsset
        }
        defer { Darwin.close(fd) }

        var info = stat()
        guard Darwin.fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= off_t(maxBytes) else {
            throw WorkspaceError.invalidAsset
        }

        let destLeaf = destination.lastPathComponent
        guard !destLeaf.isEmpty, destLeaf != ".", destLeaf != "..", !destLeaf.contains("\0") else {
            throw WorkspaceError.invalidAsset
        }
        let parent = destination.deletingLastPathComponent()
        let parentFD = try openVerifiedDirectoryFD(at: parent, trustedBase: trustedDestBase)
        defer { Darwin.close(parentFD) }

        var initialParentStat = stat()
        guard Darwin.fstat(parentFD, &initialParentStat) == 0 else {
            throw WorkspaceError.storageUnavailable
        }

        var leafStat = stat()
        if Darwin.fstatat(parentFD, destLeaf, &leafStat, AT_SYMLINK_NOFOLLOW) == 0 {
            if (leafStat.st_mode & S_IFMT) != S_IFREG {
                throw WorkspaceError.invalidAsset
            }
        } else if errno != ENOENT {
            throw WorkspaceError.invalidAsset
        }

        let tempName = ".copy-\(UUID().uuidString)"
        let outFD = Darwin.openat(parentFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, permissions)
        guard outFD >= 0 else {
            if errno == ELOOP { throw WorkspaceError.invalidAsset }
            throw WorkspaceError.storageUnavailable
        }

        var cleanupTemp = true
        var outFDClosed = false
        defer {
            if !outFDClosed {
                Darwin.close(outFD)
            }
            if cleanupTemp {
                _ = Darwin.unlinkat(parentFD, tempName, 0)
            }
        }

        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let readCount = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if readCount < 0 {
                if errno == EINTR { continue }
                throw WorkspaceError.storageUnavailable
            }
            if readCount == 0 { break }
            var written = 0
            while written < readCount {
                let w = chunk.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.write(outFD, base.advanced(by: written), readCount - written)
                }
                if w < 0 {
                    if errno == EINTR { continue }
                    throw WorkspaceError.storageUnavailable
                }
                written += w
            }
        }
        _ = Darwin.fchmod(outFD, permissions)
        _ = Darwin.fsync(outFD)
        Darwin.close(outFD)
        outFDClosed = true

        try beforeCommitHook()

        let recheckFD = try openVerifiedDirectoryFD(at: parent, trustedBase: trustedDestBase)
        defer { Darwin.close(recheckFD) }
        var recheckStat = stat()
        guard Darwin.fstat(recheckFD, &recheckStat) == 0,
              recheckStat.st_dev == initialParentStat.st_dev,
              recheckStat.st_ino == initialParentStat.st_ino else {
            throw WorkspaceError.invalidAsset
        }
        var postLeafStat = stat()
        if Darwin.fstatat(parentFD, destLeaf, &postLeafStat, AT_SYMLINK_NOFOLLOW) == 0 {
            if (postLeafStat.st_mode & S_IFMT) != S_IFREG {
                throw WorkspaceError.invalidAsset
            }
        } else if errno != ENOENT {
            throw WorkspaceError.invalidAsset
        }

        guard Darwin.renameat(parentFD, tempName, parentFD, destLeaf) == 0 else {
            throw WorkspaceError.storageUnavailable
        }
        cleanupTemp = false
    }
}
