import Foundation

public enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case text, markdown, srt, word, pdf
    public var id: String { rawValue }
    public var title: String {
        switch self { case .text: "텍스트"; case .markdown: "Markdown"; case .srt: "SRT 자막"; case .word: "Word"; case .pdf: "PDF" }
    }
    public var fileExtension: String {
        switch self { case .text: "txt"; case .markdown: "md"; case .srt: "srt"; case .word: "docx"; case .pdf: "pdf" }
    }
}

public enum DocumentExporter {
    public static func text(_ document: LibraryDocument, format: ExportFormat, translated: Bool = false) -> String {
        if format == .srt {
            let selected = segments(document, translated: translated)
            return selected.enumerated().map { index, segment in
                let text = segment.text
                return "\(index + 1)\n\(timestamp(segment.start)) --> \(timestamp(segment.end))\n\(text)\n"
            }.joined(separator: "\n")
        }
        let transcript = document.segments.isEmpty ? document.original : segments(document, translated: translated).map { segment in
            let name = document.speakerNames[segment.speaker] ?? segment.speaker
            let label = name.isEmpty ? "" : "\(name): "
            let translation = segment.text
            return "[\(timestamp(segment.start).prefix(8))] \(label)\(translation)"
        }.joined(separator: "\n")
        let heading = format == .markdown ? "# \(document.title)" : document.title
        let resultHeading = format == .markdown ? "## 정리" : "정리"
        let transcriptHeading = format == .markdown ? "## 전사" : "전사"
        return [heading, document.summary.isEmpty ? "" : "요약\n" + document.summary, document.result.isEmpty ? "" : resultHeading + "\n" + document.result,
                transcript.isEmpty ? "" : transcriptHeading + "\n" + transcript].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
    private static func segments(_ document: LibraryDocument, translated: Bool) -> [TranscriptSegment] {
        let ordered = document.segments.sorted { $0.start < $1.start }
        guard translated else { return ordered }
        let translatedParts = Set(ordered.filter { !$0.translation.isEmpty }.compactMap(\.transcriptionPart))
        return ordered.compactMap { segment in
            var block = segment
            if let part = segment.transcriptionPart, translatedParts.contains(part) {
                guard !segment.translation.isEmpty else { return nil }
                block.end = ordered.filter { $0.transcriptionPart == part }.map(\.end).max() ?? segment.end
            }
            if !block.translation.isEmpty { block.text = block.translation }
            return block
        }
    }
    public static func timestamp(_ seconds: Double) -> String {
        let bounded = min(max(0, seconds.isFinite ? seconds : 0), Double(Int.max / 1000 - 1))
        let value = Int((bounded * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", value / 3_600_000, value / 60_000 % 60, value / 1000 % 60, value % 1000)
    }
    public static func safeFilename(_ title: String) -> String {
        let filtered = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters)).joined(separator: " ")
        let value = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "VoiceDraft" : String(value.prefix(100))
    }
    public static func wordParts(_ document: LibraryDocument) -> [String: Data] {
        func xml(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
                .unicodeScalars.filter { $0.value == 9 || $0.value == 10 || $0.value == 13 || $0.value >= 32 }.map(String.init).joined()
        }
        let paragraphs = text(document, format: .text, translated: document.kind == .translation).components(separatedBy: "\n").map {
            "<w:p><w:r><w:rPr><w:lang w:val=\"ko-KR\"/></w:rPr><w:t xml:space=\"preserve\">\(xml($0))</w:t></w:r></w:p>"
        }.joined()
        return [
            "[Content_Types].xml": Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/></Types>".utf8),
            "_rels/.rels": Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/></Relationships>".utf8),
            "word/document.xml": Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>\(paragraphs)<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/></w:sectPr></w:body></w:document>".utf8)
        ]
    }
}
