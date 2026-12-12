import Foundation
import Testing
@testable import VoiceDraftCore

@Test func lanSharingRejectsWrongPathsPublicPeersAndExpiredLinks() {
    let body = ShareHTTP.html("<script>한국어</script>")
    let request = Data("GET /share/example HTTP/1.1\r\n\r\n".utf8)
    #expect(String(decoding: ShareHTTP.response(request: request, path: "/share/example", body: body, expired: false, privatePeer: true), as: UTF8.self).contains("200 OK"))
    #expect(!String(decoding: body, as: UTF8.self).contains("<script>"))
    #expect(String(decoding: ShareHTTP.response(request: request, path: "/wrong", body: body, expired: false, privatePeer: true), as: UTF8.self).contains("404"))
    #expect(String(decoding: ShareHTTP.response(request: request, path: "/share/example", body: body, expired: true, privatePeer: true), as: UTF8.self).contains("410"))
    #expect(!ShareHTTP.isPrivateAddress("8.8.8.8")); #expect(ShareHTTP.isPrivateAddress("192.168.1.4"))
}
