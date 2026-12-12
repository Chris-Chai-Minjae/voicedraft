import Foundation
import Testing
@testable import VoiceDraftCore

@Test func deletionPropagatesButNewerEditsSurviveSync() {
    var local = WorkspaceState(); var remote = WorkspaceState()
    var term = DictionaryTerm(term: "어카"); term.updatedAt = Date(timeIntervalSince1970: 10)
    local.terms = [term]; remote.deleted[term.id] = Date(timeIntervalSince1970: 20)
    local.merge(remote); #expect(local.terms.isEmpty)
    term.updatedAt = Date(timeIntervalSince1970: 30); remote.terms = [term]
    local.merge(remote); #expect(local.terms == [term])
}

@Test func archiveRejectsEscapingAssetAndInvalidTimeline() throws {
    var state = WorkspaceState(); var document = LibraryDocument(kind: .meeting, title: "예시")
    document.audio = [AudioPart(asset: "../outside.wav")]; state.documents = [document]
    #expect(throws: WorkspaceError.self) { try state.validate() }
    document.audio = []; document.segments = [TranscriptSegment(start: 4, end: 1, text: "예시")]
    state.documents = [document]; #expect(throws: WorkspaceError.self) { try state.validate() }
}

@MainActor @Test func corruptedLibraryBlocksWritesAndRestoresBackup() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = WorkspaceStore(directory: directory)
    try first.update { $0.terms.append(DictionaryTerm(term: "첫 번째")) }
    try first.update { $0.terms.append(DictionaryTerm(term: "두 번째")) }
    try Data("invalid".utf8).write(to: first.file)
    let broken = WorkspaceStore(directory: directory)
    #expect(broken.loadError != nil)
    #expect(throws: WorkspaceError.self) { try broken.update { $0.terms.removeAll() } }
    #expect(String(decoding: try Data(contentsOf: broken.file), as: UTF8.self) == "invalid")
    try broken.restoreBackup(); #expect(broken.state.terms.count == 1)
}

@MainActor @Test func libraryPersistsAndKeepsReferencedAssets() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = WorkspaceStore(directory: directory)
    let kept = try store.saveAsset(Data([1, 2, 3]), extension: "wav")
    _ = try store.saveAsset(Data([4]), extension: "wav")
    var document = LibraryDocument(kind: .meeting, title: "테스트"); document.audio = [AudioPart(asset: kept)]
    try store.update { $0.documents.append(document) }
    #expect(try store.pruneUnreferencedAssets() == 1)
    #expect(WorkspaceStore(directory: directory).state.documents.first?.id == document.id)
    #expect(try Data(contentsOf: store.assetURL(kept)) == Data([1, 2, 3]))
}
