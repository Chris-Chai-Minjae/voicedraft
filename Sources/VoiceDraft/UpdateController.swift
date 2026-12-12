import AppKit
import Combine
import CryptoKit
import Foundation

enum UpdateError: LocalizedError {
    case invalidURL, insecureRedirect, tooManyRedirects, tooLarge(Int64), http(Int), invalidFeed, invalidVersion, invalidHash, checksum, empty, unchecked, network(Int)
    var errorDescription: String? {
        switch self {
        case .invalidURL: "사용자 이름·암호가 없는 올바른 HTTPS URL을 입력해 주세요."
        case .insecureRedirect: "HTTPS가 아닌 주소 또는 인증 정보가 포함된 주소로의 리디렉션을 차단했습니다."
        case .tooManyRedirects: "업데이트 서버의 리디렉션이 10회를 초과했습니다."
        case .tooLarge(let limit): "응답이 허용 크기 \(limit) bytes를 초과했습니다."
        case .http(let code): "업데이트 서버가 HTTP \(code)를 반환했습니다."
        case .invalidFeed: "JSON 피드는 version, url, sha256 문자열을 포함해야 합니다."
        case .invalidVersion: "피드의 version은 점으로 구분한 숫자 버전이어야 합니다."
        case .invalidHash: "피드의 sha256은 64자리 16진수여야 합니다."
        case .checksum: "SHA256이 일치하지 않아 다운로드를 폐기했습니다."
        case .empty: "업데이트 응답이 비어 있습니다."
        case .unchecked: "먼저 설정한 피드에서 업데이트를 확인해 주세요."
        case .network(let code): "네트워크 요청에 실패했습니다. URL 오류 코드: \(code)."
        }
    }
}

struct UpdateFeed: Decodable, Sendable {
    let version: String
    let url: String
    let sha256: String
    func validated() throws -> URL {
        _ = try Self.components(version)
        guard sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { throw UpdateError.invalidHash }
        return try Self.httpsURL(url)
    }
    static func httpsURL(_ text: String) throws -> URL {
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https",
              parts.host?.isEmpty == false, parts.user == nil, parts.password == nil,
              let url = parts.url else { throw UpdateError.invalidURL }
        return url
    }
    private static func components(_ value: String) throws -> [Int] {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 8, value.utf8.count <= 100,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } && Int($0) != nil }) else { throw UpdateError.invalidVersion }
        return parts.compactMap { Int($0) }
    }
    static func newer(_ remote: String, than local: String) throws -> Bool {
        let lhs = try components(remote), rhs = try components(local)
        for index in 0..<max(lhs.count, rhs.count) {
            let a = index < lhs.count ? lhs[index] : 0, b = index < rhs.count ? rhs[index] : 0
            if a != b { return a > b }
        }
        return false
    }
}

struct UpdateResponse: Sendable {
    let data: Data
    let sha256: String
    let count: Int64
}

/// A single transfer. Mutable state and file writes share one lock; URLSession never writes an unchecked whole response.
final class UpdateTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int64
    private let lock = NSLock()
    private var file: FileHandle?
    private var data = Data()
    private var count: Int64 = 0
    private var hasher = SHA256()
    private var redirects = 0
    private var issue: Error?
    private var finished = false
    private var cancelled = false
    private var continuation: CheckedContinuation<UpdateResponse, Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?

    init(limit: Int64, destination: URL? = nil) throws {
        self.limit = limit
        if let destination {
            guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            file = try FileHandle(forWritingTo: destination)
        }
    }
    func run(_ url: URL, configuration: URLSessionConfiguration = .ephemeral) async throws -> UpdateResponse {
        _ = try UpdateFeed.httpsURL(url.absoluteString)
        configuration.urlCache = nil; configuration.urlCredentialStorage = nil; configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30; configuration.timeoutIntervalForResource = 600
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                let start = lock.withLock {
                    guard !cancelled, !finished else { return false }
                    self.continuation = continuation; self.session = session; self.task = task
                    return true
                }
                if start { task.resume() }
                else { session.invalidateAndCancel(); continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: { self.cancel() }
    }
    func cancel() {
        let task = lock.withLock { cancelled = true; return self.task }
        complete(.failure(CancellationError()))
        task?.cancel()
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = lock.withLock {
            guard !finished else { return false }
            redirects += 1
            guard redirects <= 10 else { issue = UpdateError.tooManyRedirects; return false }
            guard let url = request.url, (try? UpdateFeed.httpsURL(url.absoluteString)) != nil else {
                issue = UpdateError.insecureRedirect; return false
            }
            return true
        }
        completionHandler(allowed ? request : nil)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let allowed = lock.withLock {
            guard !finished, issue == nil else { return false }
            guard let response = response as? HTTPURLResponse else { issue = UpdateError.invalidFeed; return false }
            guard let url = response.url, (try? UpdateFeed.httpsURL(url.absoluteString)) != nil else {
                issue = UpdateError.insecureRedirect; return false
            }
            guard response.statusCode == 200 else { issue = UpdateError.http(response.statusCode); return false }
            guard response.expectedContentLength <= limit else { issue = UpdateError.tooLarge(limit); return false }
            return true
        }
        completionHandler(allowed ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        let cancel = lock.withLock {
            guard !finished, issue == nil else { return true }
            guard Int64(bytes.count) <= limit - count else { issue = UpdateError.tooLarge(limit); return true }
            do {
                if let file { try file.write(contentsOf: bytes) } else { data.append(bytes) }
                count += Int64(bytes.count); hasher.update(data: bytes)
                return false
            } catch { issue = error; return true }
        }
        if cancel { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Result<UpdateResponse, Error> = lock.withLock {
            if let error = issue ?? error { return .failure(error) }
            guard count > 0 else { return .failure(UpdateError.empty) }
            return .success(UpdateResponse(data: data, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined(), count: count))
        }
        complete(result)
    }
    private func complete(_ result: Result<UpdateResponse, Error>) {
        let delivery = lock.withLock { () -> (CheckedContinuation<UpdateResponse, Error>?, Result<UpdateResponse, Error>, URLSession?)? in
            guard !finished else { return nil }
            finished = true
            var final = result
            do { try file?.close() } catch { final = .failure(error) }
            file = nil
            let delivery = (continuation, final, session)
            continuation = nil; session = nil; task = nil
            return delivery
        }
        if let delivery { delivery.0?.resume(with: delivery.1); delivery.2?.invalidateAndCancel() }
    }
}

@MainActor final class UpdateController: ObservableObject {
    @Published var feedURL: String {
        didSet {
            revision += 1; transfer?.cancel(); feed = nil; availableVersion = nil; downloadedURL = nil
            status = "피드가 변경되었습니다. 업데이트를 확인해 주세요."
            if !fixture {
                let value = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if value.isEmpty { UserDefaults.standard.removeObject(forKey: Self.feedKey) }
                else if (try? UpdateFeed.httpsURL(value)) != nil { UserDefaults.standard.set(value, forKey: Self.feedKey) }
            }
        }
    }
    @Published private(set) var status = "HTTPS 업데이트 피드 URL을 설정해 주세요."
    @Published private(set) var availableVersion: String?
    @Published private(set) var downloadedURL: URL?
    @Published private(set) var busy = false
    private static let feedKey = "VoiceDraft.updateFeedURL"
    static let downloadLimit: Int64 = 200 * 1024 * 1024
    private let fixture: Bool
    private var feed: UpdateFeed?
    private var transfer: UpdateTransfer?
    private var revision = 0

    init(fixture: Bool = false) {
        self.fixture = fixture
        feedURL = fixture ? "" : UserDefaults.standard.string(forKey: Self.feedKey) ?? ""
    }
    func check() async {
        guard !fixture else { status = "미리보기에서는 업데이트 서버에 연결하지 않습니다."; return }
        guard !busy else { return }
        busy = true
        let revision = revision
        defer { busy = false; transfer = nil }
        feed = nil; availableVersion = nil
        do {
            try Task.checkCancellation()
            let url = try UpdateFeed.httpsURL(feedURL.trimmingCharacters(in: .whitespacesAndNewlines))
            status = "업데이트 피드를 확인하고 있습니다…"
            let transfer = try UpdateTransfer(limit: 1024 * 1024)
            self.transfer = transfer
            let response = try await transfer.run(url)
            try Task.checkCancellation()
            let parsed: UpdateFeed
            do { parsed = try JSONDecoder().decode(UpdateFeed.self, from: response.data) } catch { throw UpdateError.invalidFeed }
            _ = try parsed.validated()
            guard revision == self.revision else { return }
            if let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
               !(try UpdateFeed.newer(parsed.version, than: current)) {
                status = "이 피드에서 더 새로운 버전을 찾지 못했습니다. 설치된 버전: \(current)."
                return
            }
            feed = parsed; availableVersion = parsed.version
            status = "배포 버전 \(parsed.version)을 확인했습니다. 다운로드를 검증한 뒤 설치 파일을 검토하고 직접 설치해 주세요."
        } catch { if revision == self.revision { status = Self.message(error) } }
    }
    func download() async {
        guard !fixture else { status = "미리보기에서는 업데이트를 다운로드하지 않습니다."; return }
        guard !busy else { return }
        guard let feed else { status = UpdateError.unchecked.localizedDescription; return }
        busy = true
        let revision = revision
        defer { busy = false; transfer = nil }
        downloadedURL = nil
        var directory: URL?
        do {
            try Task.checkCancellation()
            let url = try feed.validated()
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Update-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            directory = root
            let partial = root.appendingPathComponent("download.partial")
            let transfer = try UpdateTransfer(limit: Self.downloadLimit, destination: partial)
            self.transfer = transfer
            status = "업데이트 파일을 다운로드하고 SHA256을 계산하고 있습니다…"
            let response = try await transfer.run(url)
            try Task.checkCancellation()
            guard revision == self.revision else { throw CancellationError() }
            guard response.sha256 == feed.sha256.lowercased() else { throw UpdateError.checksum }
            let ext = url.pathExtension.lowercased()
            let safeExtension = !ext.isEmpty && ext.utf8.count <= 10 && ext.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) }) ? ext : "download"
            let final = root.appendingPathComponent("VoiceDraft-update." + safeExtension)
            try FileManager.default.moveItem(at: partial, to: final)
            try Task.checkCancellation()
            downloadedURL = final
            status = "SHA256 검증 완료 · \(response.count) bytes. Finder에서 설치 파일을 검토한 뒤 직접 설치해 주세요. 자동 설치하지 않습니다."
        } catch {
            var message = Self.message(error)
            if let directory {
                do { try FileManager.default.removeItem(at: directory) }
                catch { message += " 임시 다운로드를 삭제하지 못했습니다: " + error.localizedDescription }
            }
            if revision == self.revision { status = message }
        }
    }
    func reveal() {
        guard !fixture, let downloadedURL else { return }
        guard FileManager.default.fileExists(atPath: downloadedURL.path) else {
            self.downloadedURL = nil; status = "다운로드한 파일이 없습니다. 다시 다운로드해 주세요."; return
        }
        NSWorkspace.shared.activateFileViewerSelecting([downloadedURL])
    }
    private static func message(_ error: Error) -> String {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return "업데이트 작업이 취소되었습니다." }
        if let error = error as? URLError { return UpdateError.network(error.code.rawValue).localizedDescription }
        return error.localizedDescription
    }
}
