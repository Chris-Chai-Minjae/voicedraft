import Foundation
import XCTest
import VoiceDraftCore
@testable import VoiceDraft

final class OAuthTests: XCTestCase {
    func testLoginCheckFindsInterpreterBesideCodexWithoutShellSetup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-OAuth-\(UUID().uuidString)/bin with spaces")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let codex = root.appendingPathComponent("codex")
        let runtime = root.appendingPathComponent("voicedraft-test-cli-runtime")
        try executable("#!/usr/bin/env voicedraft-test-cli-runtime\n", at: codex)
        try executable("#!/bin/sh\nprintf 'Logged in using ChatGPT\\n' >&2\n", at: runtime)
        let status = SettingsController.readOAuthStatus(configuration: CodexConfiguration(executable: codex.path, home: root.path))
        XCTAssertEqual(status, "ChatGPT OAuth 로그인됨")
    }

    func testExecutionFailuresDoNotAskForLogin() throws {
        try withCodex("#!/bin/sh\nexit 127\n") { config in
            XCTAssertTrue(SettingsController.readOAuthStatus(configuration: config).contains("상태 확인 실패"))
        }
    }

    func testExplicitSignedOutStillRequestsLogin() throws {
        try withCodex("#!/bin/sh\nprintf 'Not logged in\\n' >&2\nexit 1\n") { config in
            XCTAssertEqual(SettingsController.readOAuthStatus(configuration: config), "로그인이 필요합니다")
        }
    }

    func testConfigurationFailureDoesNotAskForLogin() throws {
        try withCodex("#!/bin/sh\nprintf 'Error loading configuration\\n' >&2\nexit 1\n") { config in
            XCTAssertTrue(SettingsController.readOAuthStatus(configuration: config).contains("상태 확인 실패"))
        }
    }

    private func withCodex(_ script: String, check: (CodexConfiguration) -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-OAuth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let codex = root.appendingPathComponent("codex")
        try executable(script, at: codex)
        check(CodexConfiguration(executable: codex.path, home: root.path))
    }

    private func executable(_ text: String, at url: URL) throws {
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}
