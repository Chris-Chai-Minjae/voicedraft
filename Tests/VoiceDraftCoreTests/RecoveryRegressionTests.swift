import Foundation
import Testing
@testable import VoiceDraftCore

@Test func unchangedTranscriptPreservesAlignmentAndEditsInvalidateIt() throws {
    var document = LibraryDocument(kind: .dictation, title: "예시", original: "안녕. 다음.")
    document.segments = [TranscriptSegment(start: 0, end: 1, text: " 안녕."), TranscriptSegment(start: 1, end: 2, text: " 다음.")]
    document.replaceTranscript(document.original)
    #expect(document.segments.count == 2)
    document.replaceTranscript("수정된 인식")
    #expect(document.transcript == "수정된 인식")
    #expect(document.segments.isEmpty)
    #expect(DocumentExporter.text(document, format: .text).contains("수정된 인식"))
    document.translationTarget = "일본어"
    let restored = try JSONDecoder().decode(LibraryDocument.self, from: JSONEncoder().encode(document))
    #expect(restored.translationTarget == "일본어")
}
@Test func translatedWordAndTextUseTheSameTargetLanguage() throws {
    var document = LibraryDocument(kind: .translation, title: "번역")
    document.segments = [TranscriptSegment(start: 0, end: 2, text: "Hello", translation: "안녕하세요")]
    let parts = DocumentExporter.wordParts(document)
    #expect(String(decoding: parts["word/document.xml"]!, as: UTF8.self).contains("안녕하세요"))
    #expect(DocumentExporter.text(document, format: .text, translated: true).contains("안녕하세요"))
}
@MainActor @Test func backupMediaSurvivesPruningAndRestorationSurvivesRemoteDeletion() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-RecoveryTest-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WorkspaceStore(directory: root)
    let asset = try store.saveAsset(Data([1, 2, 3]), extension: "wav")
    var document = LibraryDocument(kind: .meeting, title: "복원")
    document.updatedAt = Date(timeIntervalSince1970: 1)
    document.audio = [AudioPart(asset: asset)]
    try store.update { $0.documents.append(document) }
    try store.deleteDocument(document.id)
    var remote = store.state
    #expect(try store.pruneUnreferencedAssets() == 0)
    #expect(FileManager.default.fileExists(atPath: try store.assetURL(asset).path))
    try store.restoreBackup()
    remote.merge(store.state)
    #expect(remote.documents.first?.id == document.id)
    #expect(remote.documents.first?.updatedAt ?? .distantPast > Date(timeIntervalSince1970: 1))
}

@MainActor @Test func backupRolloverReclaimsOnlyEligibleAssetsAndImportLeaseProtectsStaging() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-LeaseTest-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WorkspaceStore(directory: root)
    let asset = try store.saveAsset(Data([1]), extension: "png")
    let clip = ClipboardEntry(kind: .image, text: "예시", asset: asset)
    try store.update { $0.clips.append(clip) }
    try store.update { $0.clips.removeAll(); $0.deleted[clip.id] = Date() }
    #expect(FileManager.default.fileExists(atPath: try store.assetURL(asset).path))
    let lease = store.beginAssetImport()
    try store.update { $0.terms.append(DictionaryTerm(term: "다음 저장")) }
    #expect(throws: WorkspaceError.self) { try store.pruneUnreferencedAssets() }
    #expect(FileManager.default.fileExists(atPath: try store.assetURL(asset).path))
    // A concurrently imported record may now acquire the old owned asset.
    try store.update { $0.clips.append(clip) }
    store.endAssetImport(lease)
    #expect(FileManager.default.fileExists(atPath: try store.assetURL(asset).path))
    try store.update { $0.clips.removeAll() }
    try store.update { $0.terms.append(DictionaryTerm(term: "백업 회전")) }
    #expect(!FileManager.default.fileExists(atPath: try store.assetURL(asset).path))
}
@MainActor @Test func restoringSnapshotTombstonesRecordsItRollsBack() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-RollbackTest-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = WorkspaceStore(directory: root)
    try store.update { $0.terms = [] }
    let term = DictionaryTerm(term: "되돌릴 추가")
    try store.update { $0.terms.append(term) }
    var peer = store.state
    try store.restoreBackup()
    peer.merge(store.state)
    #expect(peer.terms.isEmpty)
}
