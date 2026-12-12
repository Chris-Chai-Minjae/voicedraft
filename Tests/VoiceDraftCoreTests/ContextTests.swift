import Foundation
import Testing
@testable import VoiceDraftCore

@Test func longUnsegmentedDocumentsRetainRelevantContext() {
    var document = LibraryDocument(kind: .meeting, title: "긴 문서")
    document.original = String(repeating: "기본 정보. ", count: 10000) + "특별한결정 담당자는 김예시입니다."
    let context = TextProcessing.context(document, question: "특별한결정", maxCharacters: 5000)
    #expect(context.contains("김예시"))
    #expect(TextProcessing.context(document, question: "질문", maxCharacters: 0).isEmpty)
}
@Test func invalidDurationsAndFakePrivateAddressesFailClosed() throws {
    var state = WorkspaceState(), document = LibraryDocument(kind: .meeting, title: "예시")
    document.audio = [AudioPart(asset: "asset-safe.wav", duration: -.infinity)]
    state.documents = [document]
    #expect(throws: WorkspaceError.self) { try state.validate() }
    #expect(!ShareHTTP.isPrivateAddress("fcorp.example"))
    #expect(!ShareHTTP.isPrivateAddress("fdomain.example"))
    #expect(ShareHTTP.isPrivateAddress("fd00::1"))
    #expect(ShareHTTP.isPrivateAddress("fe80::12%en0"))
    #expect(!ShareHTTP.isPrivateAddress("2001:4860:4860::8888"))
}
