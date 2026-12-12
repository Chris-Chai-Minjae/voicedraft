import AppKit
import CoreText
import PDFKit
import VoiceDraftCore

@MainActor enum DocumentExport {
    static func save(_ document: LibraryDocument, format: ExportFormat) async throws {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = DocumentExporter.safeFilename(document.title) + "." + format.fileExtension
        guard await panel.begin() == .OK, let url = panel.url else { return }
        try write(document, format: format, to: url)
    }
    static func temporary(_ document: LibraryDocument) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(DocumentExporter.safeFilename(document.title) + ".txt")
        try write(document, format: .text, to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        // The sharing service may consume the file after the picker closes.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3600))
            try? FileManager.default.removeItem(at: directory)
        }
        return url
    }
    static func write(_ document: LibraryDocument, format: ExportFormat, to url: URL) throws {
        if format == .srt && document.segments.isEmpty { throw ExportError.noTimestamps }
        switch format {
        case .text, .markdown, .srt:
            try Data(DocumentExporter.text(document, format: format, translated: document.kind == .translation).utf8).write(to: url, options: .atomic)
        case .word:
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Word-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: temporary) }
            for (name, data) in DocumentExporter.wordParts(document) {
                let part = temporary.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try data.write(to: part)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: part.path)
            }
            let zip = temporary.appendingPathExtension("docx")
            defer { try? FileManager.default.removeItem(at: zip) }
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--norsrc", temporary.path, zip.path]
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw ExportError.failed }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: zip.path)
            try Data(contentsOf: zip).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        case .pdf:
            let text = DocumentExporter.text(document, format: .text, translated: document.kind == .translation)
            let attributed = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.black])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let data = NSMutableData()
            guard let consumer = CGDataConsumer(data: data as CFMutableData) else { throw ExportError.failed }
            var page = CGRect(x: 0, y: 0, width: 595, height: 842)
            guard let context = CGContext(consumer: consumer, mediaBox: &page, nil) else { throw ExportError.failed }
            var offset = 0
            repeat {
                context.beginPDFPage(nil)
                let path = CGPath(rect: page.insetBy(dx: 48, dy: 48), transform: nil)
                let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: offset, length: 0), path, nil)
                CTFrameDraw(frame, context)
                let visible = CTFrameGetVisibleStringRange(frame)
                guard visible.length > 0 || text.isEmpty else { context.endPDFPage(); context.closePDF(); throw ExportError.failed }
                offset += visible.length; context.endPDFPage()
            } while offset < attributed.length
            context.closePDF()
            guard PDFDocument(data: data as Data) != nil else { throw ExportError.failed }
            try (data as Data).write(to: url, options: .atomic)
        }
    }

    static func sweepTemporaryFiles(in baseDirectory: URL = FileManager.default.temporaryDirectory) {
        let entries = (try? FileManager.default.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix("VoiceDraft-Share-") || name.hasPrefix("VoiceDraft-Word-") {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}
enum ExportError: LocalizedError {
    case failed, noTimestamps
    var errorDescription: String? { self == .noTimestamps ? "수정된 전체 전사문에는 검증된 시각이 없습니다. SRT 대신 텍스트로 내보내거나 원본을 다시 전사해 주세요." : "문서 파일을 만들지 못했습니다." }
}
