import Foundation
import Testing
@testable import VoiceDraftCore

@Test func dictionaryReplacementsDoNotCascadeAndKeepUnicodeOffsets() {
    let result = TextProcessing.applyingDictionary("한글 이름과 API", terms: [DictionaryTerm(term: "한글 이름", replacement: "홍길동"), DictionaryTerm(term: "API", replacement: "한글 이름")])
    #expect(result == "홍길동과 한글 이름")
}
@Test func correctionRequiresShortSubstitution() {
    #expect(TextProcessing.correction(original: "안녕 어카", edited: "안녕 오르카")?.replacement == "오르카")
    #expect(TextProcessing.correction(original: "안녕", edited: "안녕 추가") == nil)
    let chunks = TextProcessing.chunks("안녕하세요 😀 한국어", maxCharacters: 4)
    #expect(chunks.joined() == "안녕하세요 😀 한국어")
}
@MainActor @Test func folderSyncMergesDevicesAndCopiesAttachments() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = WorkspaceStore(directory: root.appendingPathComponent("one"))
    let second = WorkspaceStore(directory: root.appendingPathComponent("two"))
    let folder = root.appendingPathComponent("shared")
    let asset = try first.saveAsset(Data([1, 2]), extension: "png")
    var doc = LibraryDocument(kind: .assistant, title: "첫 기기"); doc.attachments = [asset]
    try first.update { $0.documents.append(doc); $0.clips.append(ClipboardEntry(kind: .text, text: "비공유")) }
    let sync = FolderSync(), firstID = UUID(), secondID = UUID()
    _ = try await sync.synchronize(state: first.state, localAssets: first.assets, folder: folder, deviceID: firstID)
    let merged = try await sync.synchronize(state: second.state, localAssets: second.assets, folder: folder, deviceID: secondID)
    #expect(merged.documents.first?.id == doc.id); #expect(merged.clips.isEmpty)
    #expect(try Data(contentsOf: second.assetURL(asset)) == Data([1, 2]))
}

@MainActor @Test func folderSyncRetainsPeerAudioWhenOneDeviceLocksMeeting() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let a = WorkspaceStore(directory: root.appendingPathComponent("A"))
    let b = WorkspaceStore(directory: root.appendingPathComponent("B"))
    let c = WorkspaceStore(directory: root.appendingPathComponent("C"))
    let folder = root.appendingPathComponent("shared")
    let remote = folder.appendingPathComponent("VoiceDraft/assets")
    let sync = FolderSync(), idA = UUID(), idB = UUID()
    let first = try a.saveAsset(Data([1]), extension: "wav")
    var doc = LibraryDocument(kind: .meeting, title: "회의")
    doc.audio = [AudioPart(asset: first)]
    var stateA = WorkspaceState()
    stateA.documents = [doc]
    _ = try await sync.synchronize(state: stateA, localAssets: a.assets, folder: folder, deviceID: idA)
    var stateB = try await sync.synchronize(state: WorkspaceState(), localAssets: b.assets, folder: folder, deviceID: idB)
    let second = try b.saveAsset(Data([2]), extension: "wav")
    let attachment = try b.saveAsset(Data([3]), extension: "png")
    let secret = try b.saveAsset(Data([4]), extension: "wav")
    var privateDoc = LibraryDocument(kind: .meeting, title: "비공개", confidentialLocalOnly: true)
    privateDoc.audio = [AudioPart(asset: secret)]
    stateB.documents[0].updatedAt = doc.updatedAt.addingTimeInterval(1)
    stateB.documents[0].audio.append(AudioPart(asset: second))
    stateB.documents[0].attachments = [attachment]
    stateB.documents.append(privateDoc)
    _ = try await sync.synchronize(state: stateB, localAssets: b.assets, folder: folder, deviceID: idB)

    stateA.documents[0].setLocalOnlyFromUser(true)
    let locked = try await sync.synchronize(state: stateA, localAssets: a.assets, folder: folder, deviceID: idA)
    #expect(locked.documents == stateA.documents)
    #expect(!FileManager.default.fileExists(atPath: try a.assetURL(second).path))
    #expect(!FileManager.default.fileExists(atPath: remote.appendingPathComponent(secret).path))
    #expect(try Data(contentsOf: b.assetURL(secret)) == Data([4]))
    for name in [first, second, attachment] {
        #expect(FileManager.default.fileExists(atPath: remote.appendingPathComponent(name).path))
    }
    let fresh = try await sync.synchronize(state: WorkspaceState(), localAssets: c.assets, folder: folder, deviceID: UUID())
    #expect(fresh.documents == [stateB.documents[0]])
    for name in [first, second, attachment] {
        #expect(try Data(contentsOf: c.assetURL(name)) == Data(contentsOf: b.assetURL(name)))
    }
}
