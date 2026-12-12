import Foundation
import Testing
@testable import VoiceDraftCore

@Test func subtitlesKeepOrderingAndCarryMilliseconds() {
    var document = LibraryDocument(kind: .translation, title: "예시")
    document.segments = [TranscriptSegment(start: 61.9996, end: 63, text: "두 번째", translation: "Second"), TranscriptSegment(start: 0, end: 1, text: "첫 번째")]
    let exported = DocumentExporter.text(document, format: .srt, translated: true)
    #expect(exported.hasPrefix("1\n00:00:00,000 --> 00:00:01,000\n첫 번째"))
    #expect(exported.contains("00:01:02,000 --> 00:01:03,000\nSecond"))
}
@Test func wordPackageEscapesDocumentContent() throws {
    let document = LibraryDocument(kind: .meeting, title: "A < B & C", result: "한국어 내용")
    let parts = DocumentExporter.wordParts(document)
    #expect(Set(parts.keys) == Set(["[Content_Types].xml", "_rels/.rels", "word/document.xml"]))
    let xml = String(decoding: try #require(parts["word/document.xml"]), as: UTF8.self)
    #expect(xml.contains("A &lt; B &amp; C")); #expect(xml.contains("한국어 내용"))
    #expect(!DocumentExporter.safeFilename("../../test\n").contains("/"))
}
