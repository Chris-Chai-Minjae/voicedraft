// Portions adapted from humanitas-labs/parrot (Sources/ParrotCore/Audio/AudioCapture.swift, SilenceTrimmer.swift @ 473bdee11c017cac084af24d63381207d7a3437b)
// Copyright (c) 2026 Humanitas Labs
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: streaming custom 44B RIFF WAV writer, single quantization pass, SHA-256 verification, sibling recovery/ lifecycle.

import CryptoKit
import Darwin
import Foundation

public struct AudioRMSMetrics: Sendable {
    public static let vadFrameSamples = 160 // 10 ms at 16 kHz
    public static let minimumSpeechRMS: Float = 0.003
    public static let relativeSpeechThreshold: Float = 0.05

    public static func rms(of samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples {
            let v = Double(sample)
            sum += v * v
        }
        return Float(sqrt(sum / Double(samples.count)))
    }

    public static func rms(of samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { rms(of: $0) }
    }

    public static func normalizedLevel(rms: Float) -> Float {
        min(1.0, max(0.0, rms * 8.0))
    }

    public static func detectSpeech(in pcm16le: Data, minimumRMS: Float = minimumSpeechRMS) -> Bool {
        let sampleCount = pcm16le.count / 2
        guard sampleCount >= vadFrameSamples else {
            return rmsOfPCM16LE(pcm16le) >= minimumRMS
        }
        var offset = pcm16le.startIndex
        let frameBytes = vadFrameSamples * 2
        while offset + frameBytes <= pcm16le.endIndex {
            let slice = pcm16le[offset..<(offset + frameBytes)]
            if rmsOfPCM16LE(slice) >= minimumRMS {
                return true
            }
            offset += frameBytes
        }
        return false
    }

    public static func rmsOfPCM16LE(_ data: Data) -> Float {
        let sampleCount = data.count / 2
        guard sampleCount > 0 else { return 0 }
        var sum: Double = 0
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<sampleCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1])
                let signed = Int16(bitPattern: lo | (hi << 8))
                let normalized = Double(signed) / 32768.0
                sum += normalized * normalized
            }
        }
        return Float(sqrt(sum / Double(sampleCount)))
    }
}

public struct RecoveryWAVReceipt: Codable, Equatable, Sendable {
    public let operationID: UUID
    public let url: URL
    public let pcmByteCount: Int
    public let sampleCount: Int
    public let pcmSHA256Hex: String
    public let durationSeconds: Double

    public init(
        operationID: UUID,
        url: URL,
        pcmByteCount: Int,
        sampleCount: Int,
        pcmSHA256Hex: String,
        durationSeconds: Double
    ) {
        self.operationID = operationID
        self.url = url
        self.pcmByteCount = pcmByteCount
        self.sampleCount = sampleCount
        self.pcmSHA256Hex = pcmSHA256Hex
        self.durationSeconds = durationSeconds
    }
}

public struct RecoveryAudioEntry: Equatable, Sendable {
    public let operationID: UUID
    public let url: URL
    public let byteSize: Int64
    public let modifiedAt: Date
}

public struct RecoveryRetryRecord: Codable, Equatable, Sendable {
    public let operationID: UUID
    public var documentID: UUID?
    public let fileName: String
    public let pcmByteCount: Int
    public let sampleCount: Int
    public let pcmSHA256Hex: String
    public let durationSeconds: Double
    public var providerID: String
    public var language: String
    public var confidentialLocalOnly: Bool
    public var attemptCount: Int
    public var lastErrorCode: String?
    public let createdAt: Date
    public var updatedAt: Date
    public let ttlExpiresAt: Date

    public init(
        operationID: UUID,
        documentID: UUID? = nil,
        fileName: String,
        pcmByteCount: Int,
        sampleCount: Int,
        pcmSHA256Hex: String,
        durationSeconds: Double,
        providerID: String,
        language: String,
        confidentialLocalOnly: Bool,
        attemptCount: Int = 0,
        lastErrorCode: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        ttlExpiresAt: Date = Date().addingTimeInterval(24 * 3600)
    ) {
        self.operationID = operationID
        self.documentID = documentID
        self.fileName = fileName
        self.pcmByteCount = pcmByteCount
        self.sampleCount = sampleCount
        self.pcmSHA256Hex = pcmSHA256Hex
        self.durationSeconds = durationSeconds
        self.providerID = providerID
        self.language = language
        self.confidentialLocalOnly = confidentialLocalOnly
        self.attemptCount = attemptCount
        self.lastErrorCode = lastErrorCode
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.ttlExpiresAt = ttlExpiresAt
    }

    public init(
        receipt: RecoveryWAVReceipt,
        documentID: UUID? = nil,
        providerID: String,
        language: String,
        confidentialLocalOnly: Bool,
        lastErrorCode: String? = nil,
        ttlHours: Double = 24,
        now: Date = Date()
    ) {
        self.init(
            operationID: receipt.operationID,
            documentID: documentID,
            fileName: receipt.url.lastPathComponent,
            pcmByteCount: receipt.pcmByteCount,
            sampleCount: receipt.sampleCount,
            pcmSHA256Hex: receipt.pcmSHA256Hex,
            durationSeconds: receipt.durationSeconds,
            providerID: providerID,
            language: language,
            confidentialLocalOnly: confidentialLocalOnly,
            attemptCount: 0,
            lastErrorCode: lastErrorCode,
            createdAt: now,
            updatedAt: now,
            ttlExpiresAt: now.addingTimeInterval(max(0, ttlHours) * 3600)
        )
    }

    public func receipt(in recoveryDirectory: URL) -> RecoveryWAVReceipt {
        RecoveryWAVReceipt(
            operationID: operationID,
            url: recoveryDirectory.appendingPathComponent(fileName),
            pcmByteCount: pcmByteCount,
            sampleCount: sampleCount,
            pcmSHA256Hex: pcmSHA256Hex,
            durationSeconds: durationSeconds
        )
    }
}

public enum CustomWAVHeader {
    public static let headerSize = 44
    public static let sampleRate: UInt32 = 16_000
    public static let channels: UInt16 = 1
    public static let bitsPerSample: UInt16 = 16

    public static func makeHeader(pcmByteCount: UInt32) -> Data {
        var header = Data(capacity: headerSize)
        header.append(contentsOf: "RIFF".utf8)
        appendLE(&header, UInt32(36) &+ pcmByteCount)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(&header, UInt32(16))
        appendLE(&header, UInt16(1)) // PCM
        appendLE(&header, channels)
        appendLE(&header, sampleRate)
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        appendLE(&header, byteRate)
        let blockAlign = channels * (bitsPerSample / 8)
        appendLE(&header, blockAlign)
        appendLE(&header, bitsPerSample)
        header.append(contentsOf: "data".utf8)
        appendLE(&header, pcmByteCount)
        return header
    }

    private static func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

public final class StreamingWAVWriter {
    public let operationID: UUID
    public let url: URL

    private var fd: Int32
    private var dirFD: Int32
    private let directory: URL
    private let trustedBaseDirectory: URL?
    private let initialDirDev: dev_t
    private let initialDirIno: ino_t
    private let initialFileDev: dev_t
    private let initialFileIno: ino_t
    private let fileName: String
    private var hasher = SHA256()
    private var pcmByteCount: Int = 0
    private var closed = false

    init(
        operationID: UUID,
        url: URL,
        directory: URL,
        trustedBaseDirectory: URL?,
        directoryFD: Int32,
        fileName: String
    ) throws {
        self.operationID = operationID
        self.url = url
        self.directory = directory
        self.trustedBaseDirectory = trustedBaseDirectory
        self.fileName = fileName
        let dupDirFD = Darwin.dup(directoryFD)
        guard dupDirFD >= 0 else {
            throw WorkspaceError.storageUnavailable
        }
        var dirSt = stat()
        guard Darwin.fstat(dupDirFD, &dirSt) == 0, (dirSt.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(dupDirFD)
            throw WorkspaceError.invalidAsset
        }
        let fd = Darwin.openat(dupDirFD, fileName, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            let err = errno
            Darwin.close(dupDirFD)
            if err == ELOOP || err == ENOTDIR {
                throw WorkspaceError.invalidAsset
            }
            throw WorkspaceError.storageUnavailable
        }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            Darwin.close(dupDirFD)
            throw WorkspaceError.invalidAsset
        }
        _ = Darwin.fchmod(fd, 0o600)
        self.fd = fd
        self.dirFD = dupDirFD
        self.initialDirDev = dirSt.st_dev
        self.initialDirIno = dirSt.st_ino
        self.initialFileDev = st.st_dev
        self.initialFileIno = st.st_ino
        let placeholder = CustomWAVHeader.makeHeader(pcmByteCount: 0)
        do {
            try writeAll(placeholder)
        } catch {
            Darwin.close(fd)
            self.fd = -1
            _ = Darwin.unlinkat(dupDirFD, fileName, 0)
            Darwin.close(dupDirFD)
            self.dirFD = -1
            self.closed = true
            throw error
        }
    }

    deinit {
        if !closed && fd >= 0 {
            Darwin.close(fd)
        }
        if dirFD >= 0 {
            Darwin.close(dirFD)
        }
    }

    /// Performs a single Float32 -> Int16LE quantization pass, hashes the exact bytes, and writes them to disk.
    public func appendFloat32Samples(_ samples: UnsafeBufferPointer<Float>) throws -> Data {
        guard !closed, fd >= 0 else { throw WorkspaceError.storageUnavailable }
        guard !samples.isEmpty else { return Data() }

        var pcm = Data(count: samples.count * 2)
        pcm.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for i in 0..<samples.count {
                let clamped = max(-1.0, min(1.0, samples[i]))
                let scaled = (clamped * 32767.0).rounded()
                let intSample = Int16(max(-32768.0, min(32767.0, scaled)))
                let bits = UInt16(bitPattern: intSample)
                out[i * 2] = UInt8(bits & 0x00FF)
                out[i * 2 + 1] = UInt8((bits >> 8) & 0x00FF)
            }
        }
        try appendPCM16LE(pcm)
        return pcm
    }

    public func appendPCM16LE(_ data: Data) throws {
        guard !closed, fd >= 0 else { throw WorkspaceError.storageUnavailable }
        guard !data.isEmpty else { return }
        hasher.update(data: data)
        try writeAll(data)
        pcmByteCount += data.count
    }

    public func finish() throws -> RecoveryWAVReceipt {
        guard !closed, fd >= 0 else { throw WorkspaceError.storageUnavailable }
        defer {
            Darwin.close(fd)
            fd = -1
            if dirFD >= 0 {
                Darwin.close(dirFD)
                dirFD = -1
            }
            closed = true
        }
        let safePCMBytes = UInt32(clamping: pcmByteCount)
        var riffSize = (UInt32(36) &+ safePCMBytes).littleEndian
        var dataSize = safePCMBytes.littleEndian

        try writeAtOffset(4, value: &riffSize)
        try writeAtOffset(40, value: &dataSize)
        _ = Darwin.fsync(fd)
        _ = Darwin.fchmod(fd, 0o600)

        // Re-verify the entire directory chain and target file identity before vending a recovery receipt.
        let recheckDirFD = try PrivateAtomicFileIO.openVerifiedDirectoryFD(
            at: directory,
            trustedBase: trustedBaseDirectory
        )
        defer { Darwin.close(recheckDirFD) }
        var recheckDirStat = stat()
        guard Darwin.fstat(recheckDirFD, &recheckDirStat) == 0,
              recheckDirStat.st_dev == initialDirDev,
              recheckDirStat.st_ino == initialDirIno else {
            throw WorkspaceError.invalidAsset
        }
        var recheckFileStat = stat()
        guard Darwin.fstatat(recheckDirFD, fileName, &recheckFileStat, AT_SYMLINK_NOFOLLOW) == 0,
              (recheckFileStat.st_mode & S_IFMT) == S_IFREG,
              recheckFileStat.st_dev == initialFileDev,
              recheckFileStat.st_ino == initialFileIno else {
            throw WorkspaceError.invalidAsset
        }

        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let sampleCount = pcmByteCount / 2
        let duration = Double(sampleCount) / Double(CustomWAVHeader.sampleRate)
        return RecoveryWAVReceipt(
            operationID: operationID,
            url: url,
            pcmByteCount: pcmByteCount,
            sampleCount: sampleCount,
            pcmSHA256Hex: hex,
            durationSeconds: duration
        )
    }

    public func abortAndDelete() {
        if !closed && fd >= 0 {
            Darwin.close(fd)
            fd = -1
            closed = true
        }
        if dirFD >= 0 {
            _ = Darwin.unlinkat(dirFD, fileName, 0)
            Darwin.close(dirFD)
            dirFD = -1
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func writeAll(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WorkspaceError.storageUnavailable
                }
                written += n
            }
        }
    }

    private func writeAtOffset<T: FixedWidthInteger>(_ offset: off_t, value: inout T) throws {
        try withUnsafeBytes(of: &value) { raw in
            guard let base = raw.baseAddress else { return }
            let n = Darwin.pwrite(fd, base, MemoryLayout<T>.size, offset)
            guard n == MemoryLayout<T>.size else {
                throw WorkspaceError.storageUnavailable
            }
        }
    }
}

public struct RecoveryAudioStore: Sendable {
    public let directory: URL
    private let trustedBaseDirectory: URL?

    public init(baseDirectory: URL) {
        self.trustedBaseDirectory = baseDirectory
        self.directory = baseDirectory.appendingPathComponent("recovery", isDirectory: true)
    }

    public init(recoveryDirectory: URL) {
        self.trustedBaseDirectory = nil
        self.directory = recoveryDirectory
    }

    public func prepareDirectory() throws {
        try PrivateAtomicFileIO.ensurePrivateDirectory(
            directory,
            trustedBase: trustedBaseDirectory,
            permissions: 0o700
        )

        var mutableDir = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutableDir.setResourceValues(values)

        let noIndex = directory.appendingPathComponent(".metadata_never_index")
        try PrivateAtomicFileIO.assertNotSymlinkIfExists(noIndex, trustedBase: trustedBaseDirectory)
        var noIndexStat = stat()
        if Darwin.lstat(noIndex.path, &noIndexStat) != 0 {
            try PrivateAtomicFileIO.writeAtomicPrivateFile(
                Data(),
                to: noIndex,
                permissions: 0o600,
                trustedBase: trustedBaseDirectory
            )
        } else {
            try PrivateAtomicFileIO.chmodRegularFileNoFollow(at: noIndex, permissions: 0o600, trustedBase: trustedBaseDirectory)
        }
    }

    public func fileURL(for operationID: UUID) -> URL {
        directory.appendingPathComponent("\(operationID.uuidString).wav")
    }

    public func beginWriter(operationID: UUID) throws -> StreamingWAVWriter {
        try prepareDirectory()
        let dirFD = try PrivateAtomicFileIO.openVerifiedDirectoryFD(
            at: directory,
            trustedBase: trustedBaseDirectory
        )
        defer { Darwin.close(dirFD) }
        return try StreamingWAVWriter(
            operationID: operationID,
            url: fileURL(for: operationID),
            directory: directory,
            trustedBaseDirectory: trustedBaseDirectory,
            directoryFD: dirFD,
            fileName: "\(operationID.uuidString).wav"
        )
    }

    public func verifyIntegrity(receipt: RecoveryWAVReceipt) throws -> Data {
        let data: Data
        do {
            data = try PrivateAtomicFileIO.readRegularFileNoFollow(
                receipt.url,
                maxBytes: 128_000_000,
                trustedBase: trustedBaseDirectory
            )
        } catch {
            throw STTProviderError.invalidWAVIntegrity
        }

        guard data.count == CustomWAVHeader.headerSize + receipt.pcmByteCount,
              data.count >= CustomWAVHeader.headerSize else {
            throw STTProviderError.invalidWAVIntegrity
        }

        let riff = String(decoding: data[0..<4], as: UTF8.self)
        let wave = String(decoding: data[8..<12], as: UTF8.self)
        let fmt = String(decoding: data[12..<16], as: UTF8.self)
        let dataTag = String(decoding: data[36..<40], as: UTF8.self)
        guard riff == "RIFF", wave == "WAVE", fmt == "fmt ", dataTag == "data" else {
            throw STTProviderError.invalidWAVIntegrity
        }

        let dataSize = readUInt32LE(data, offset: 40)
        guard Int(dataSize) == receipt.pcmByteCount,
              receipt.pcmByteCount == receipt.sampleCount * 2 else {
            throw STTProviderError.invalidWAVIntegrity
        }

        let payload = data[CustomWAVHeader.headerSize...]
        let actualHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        guard actualHex == receipt.pcmSHA256Hex else {
            throw STTProviderError.invalidWAVIntegrity
        }
        return data
    }

    public var retryIndexURL: URL {
        directory.appendingPathComponent("recovery-index.json")
    }

    private func directoryExistsOnDisk() -> Bool {
        var st = stat()
        return Darwin.lstat(directory.path, &st) == 0
    }

    public func delete(operationID: UUID) throws {
        guard directoryExistsOnDisk() else { return }
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(directory, trustedBase: trustedBaseDirectory)
        let target = fileURL(for: operationID)
        _ = try PrivateAtomicFileIO.unlinkFileIfExists(at: target, trustedBase: trustedBaseDirectory)
        try? removeRetryRecord(operationID: operationID)
    }

    @discardableResult
    public func sweepExpired(ttlHours: Double = 24, now: Date = Date()) throws -> Int {
        guard directoryExistsOnDisk() else { return 0 }
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(directory, trustedBase: trustedBaseDirectory)
        let cutoff = now.addingTimeInterval(-max(0, ttlHours) * 3600)
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey]
        )
        var removed = 0
        for entry in entries where entry.pathExtension.lowercased() == "wav" {
            let info = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey])
            if info?.isSymbolicLink == true {
                if (try? PrivateAtomicFileIO.unlinkFileIfExists(at: entry, trustedBase: trustedBaseDirectory)) == true {
                    removed += 1
                }
                continue
            }
            let modified = info?.contentModificationDate ?? .distantPast
            if modified < cutoff {
                if (try? PrivateAtomicFileIO.unlinkFileIfExists(at: entry, trustedBase: trustedBaseDirectory)) == true {
                    removed += 1
                }
            }
        }
        var indexStat = stat()
        if Darwin.lstat(retryIndexURL.path, &indexStat) == 0 {
            let existing = (try? loadRetryRecords(now: now)) ?? []
            try? writeRetryRecords(existing)
        }
        return removed
    }

    @discardableResult
    public func purgeAll() throws -> Int {
        guard directoryExistsOnDisk() else { return 0 }
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(directory, trustedBase: trustedBaseDirectory)
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var removed = 0
        for entry in entries where entry.pathExtension.lowercased() == "wav" {
            if try PrivateAtomicFileIO.unlinkFileIfExists(at: entry, trustedBase: trustedBaseDirectory) {
                removed += 1
            }
        }
        var indexStat = stat()
        if Darwin.lstat(retryIndexURL.path, &indexStat) == 0 {
            _ = try PrivateAtomicFileIO.unlinkFileIfExists(at: retryIndexURL, trustedBase: trustedBaseDirectory)
        }
        return removed
    }

    public func saveRetryRecord(_ record: RecoveryRetryRecord) throws {
        guard Self.isSafeRecoveryWAVName(record.fileName) else {
            throw WorkspaceError.invalidAsset
        }
        try prepareDirectory()
        var current = (try? loadRetryRecords()) ?? []
        current.removeAll { $0.operationID == record.operationID }
        current.insert(record, at: 0)
        try writeRetryRecords(current)
    }

    public func loadRetryRecords(now: Date = Date()) throws -> [RecoveryRetryRecord] {
        guard directoryExistsOnDisk() else { return [] }
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(directory, trustedBase: trustedBaseDirectory)
        var indexStat = stat()
        guard Darwin.lstat(retryIndexURL.path, &indexStat) == 0 else { return [] }
        let data = try PrivateAtomicFileIO.readRegularFileNoFollow(retryIndexURL, maxBytes: 16_000_000, trustedBase: trustedBaseDirectory)
        guard !data.isEmpty else { return [] }
        let decoded = try JSONDecoder().decode([RecoveryRetryRecord].self, from: data)
        return decoded.filter { record in
            guard Self.isSafeRecoveryWAVName(record.fileName),
                  record.ttlExpiresAt > now else {
                return false
            }
            let wavURL = directory.appendingPathComponent(record.fileName)
            guard (try? PrivateAtomicFileIO.assertNotSymlinkIfExists(wavURL, trustedBase: trustedBaseDirectory)) != nil else {
                return false
            }
            var wavStat = stat()
            return Darwin.lstat(wavURL.path, &wavStat) == 0 && (wavStat.st_mode & S_IFMT) == S_IFREG
        }
        .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func recordRetryAttempt(operationID: UUID, errorCode: String?, now: Date = Date()) throws {
        var current = try loadRetryRecords(now: now)
        guard let index = current.firstIndex(where: { $0.operationID == operationID }) else { return }
        current[index].attemptCount += 1
        current[index].lastErrorCode = errorCode
        current[index].updatedAt = now
        try writeRetryRecords(current)
    }

    public func removeRetryRecord(operationID: UUID) throws {
        guard case .present = try PrivateAtomicFileIO.probeItemNoFollow(retryIndexURL) else { return }
        var current = try loadRetryRecords(now: .distantPast)
        current.removeAll { $0.operationID == operationID }
        try writeRetryRecords(current)
    }

    private func writeRetryRecords(_ records: [RecoveryRetryRecord]) throws {
        if records.isEmpty {
            if directoryExistsOnDisk() {
                try PrivateAtomicFileIO.assertDirectoryNotSymlink(directory, trustedBase: trustedBaseDirectory)
                _ = try? PrivateAtomicFileIO.unlinkFileIfExists(at: retryIndexURL, trustedBase: trustedBaseDirectory)
            }
            return
        }
        try prepareDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(records)
        try PrivateAtomicFileIO.writeAtomicPrivateFile(data, to: retryIndexURL, permissions: 0o600, trustedBase: trustedBaseDirectory)
    }

    private static func isSafeRecoveryWAVName(_ fileName: String) -> Bool {
        fileName.hasSuffix(".wav")
            && !fileName.isEmpty
            && fileName.count <= 100
            && !fileName.contains("/")
            && !fileName.contains("\\")
            && !fileName.contains("..")
            && !fileName.contains("\0")
    }

    public func listEntries() -> [RecoveryAudioEntry] {
        guard directoryExistsOnDisk(),
              (try? PrivateAtomicFileIO.assertDirectoryNotSymlink(directory, trustedBase: trustedBaseDirectory)) != nil else {
            return []
        }
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        )) ?? []
        return entries.compactMap { url -> RecoveryAudioEntry? in
            guard url.pathExtension.lowercased() == "wav" else { return nil }
            let base = url.deletingPathExtension().lastPathComponent
            guard let operationID = UUID(uuidString: base) else { return nil }
            let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey])
            guard info?.isSymbolicLink != true else { return nil }
            return RecoveryAudioEntry(
                operationID: operationID,
                url: url,
                byteSize: Int64(info?.fileSize ?? 0),
                modifiedAt: info?.contentModificationDate ?? .distantPast
            )
        }.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    public func totalBytes() -> Int64 {
        listEntries().reduce(0) { $0 + $1.byteSize }
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
