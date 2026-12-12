import Foundation
import Testing
@testable import VoiceDraftCore

@Suite struct ProductivityStatsCRDTTests {
    private static let fixedCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }()

    @Test func dailyByDeviceMonotoneMaxMergeIsCommutativeAssociativeAndIdempotent() {
        let devA = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let devB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let devC = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

        let day1 = Date(timeIntervalSince1970: 1_765_000_000) // 2025-12-06
        let day2 = day1.addingTimeInterval(86_400)
        let day3 = day2.addingTimeInterval(86_400)

        var a = ProductivityStats()
        a.recordSession(deviceID: devA, characters: 180, words: 45, durationSeconds: 30, at: day1, calendar: Self.fixedCalendar)
        a.recordSession(deviceID: devA, characters: 360, words: 90, durationSeconds: 60, at: day2, calendar: Self.fixedCalendar)

        var b = ProductivityStats()
        b.recordSession(deviceID: devA, characters: 540, words: 120, durationSeconds: 90, at: day1, calendar: Self.fixedCalendar)
        b.recordSession(deviceID: devB, characters: 400, words: 100, durationSeconds: 50, at: day2, calendar: Self.fixedCalendar)

        var c = ProductivityStats()
        c.recordSession(deviceID: devC, characters: 220, words: 55, durationSeconds: 40, at: day3, calendar: Self.fixedCalendar)

        // Commutativity: merge(a, b) == merge(b, a)
        var ab = a
        ab.merge(b, calendar: Self.fixedCalendar)
        var ba = b
        ba.merge(a, calendar: Self.fixedCalendar)
        #expect(ab == ba)

        // Monotone max per (deviceId, dayKey): day1 for devA took max(540, 180) = 540, not sum 720
        let day1Key = ProductivityStats.dayKey(for: day1, calendar: Self.fixedCalendar)
        let day2Key = ProductivityStats.dayKey(for: day2, calendar: Self.fixedCalendar)
        #expect(ab.dailyByDevice[devA]?[day1Key]?.characters == 540)
        #expect(ab.dailyByDevice[devA]?[day2Key]?.characters == 360)
        #expect(ab.dailyByDevice[devB]?[day2Key]?.characters == 400)
        #expect(ab.totalCharacters == 540 + 360 + 400)
        #expect(ab.totalSessions == 3)
        #expect(ab.bestStreakDays == 2)

        // Idempotency: merge(ab, ab) == ab and merge(ab, a) == ab
        var idem1 = ab
        idem1.merge(ab, calendar: Self.fixedCalendar)
        #expect(idem1 == ab)
        var idem2 = ab
        idem2.merge(a, calendar: Self.fixedCalendar)
        #expect(idem2 == ab)

        // Associativity: (a + b) + c == a + (b + c)
        var leftAssoc = ab
        leftAssoc.merge(c, calendar: Self.fixedCalendar)
        var bc = b
        bc.merge(c, calendar: Self.fixedCalendar)
        var rightAssoc = a
        rightAssoc.merge(bc, calendar: Self.fixedCalendar)
        #expect(leftAssoc == rightAssoc)
        #expect(leftAssoc.totalCharacters == 540 + 360 + 400 + 220)
        #expect(leftAssoc.bestStreakDays == 3)
    }

    @Test func resetAcrossPeersRemainsCommutativeAndPrunesPreResetBuckets() {
        let devA = UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!
        let devB = UUID(uuidString: "BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB")!
        let preResetDay = Date(timeIntervalSince1970: 1_765_000_000)
        let resetDate = preResetDay.addingTimeInterval(2 * 86_400)
        let postResetDay = resetDate.addingTimeInterval(86_400)

        var nodeBeforeReset = ProductivityStats()
        nodeBeforeReset.recordSession(deviceID: devA, characters: 900, words: 200, durationSeconds: 120, at: preResetDay, calendar: Self.fixedCalendar)

        var nodeResetAndPost = nodeBeforeReset
        nodeResetAndPost.reset(at: resetDate, calendar: Self.fixedCalendar)
        #expect(nodeResetAndPost.totalCharacters == 0)
        #expect(nodeResetAndPost.bestStreakDays == 0)
        nodeResetAndPost.recordSession(deviceID: devB, characters: 300, words: 75, durationSeconds: 60, at: postResetDay, calendar: Self.fixedCalendar)

        var mergeOrder1 = nodeBeforeReset
        mergeOrder1.merge(nodeResetAndPost, calendar: Self.fixedCalendar)

        var mergeOrder2 = nodeResetAndPost
        mergeOrder2.merge(nodeBeforeReset, calendar: Self.fixedCalendar)

        #expect(mergeOrder1 == mergeOrder2)
        #expect(mergeOrder1.resetAt == resetDate)
        #expect(mergeOrder1.totalCharacters == 300)
        #expect(mergeOrder1.totalSessions == 1)
        #expect(mergeOrder1.bestStreakDays == 1)
        #expect(mergeOrder1.dailyByDevice[devA] == nil)

        // Ignored stale local record before resetAt
        var staleWrite = mergeOrder1
        staleWrite.recordSession(deviceID: devA, characters: 500, words: 100, durationSeconds: 30, at: preResetDay, calendar: Self.fixedCalendar)
        #expect(staleWrite == mergeOrder1)
    }

    @Test func folderSyncAndRestoreBackupPreserveCRDTStatsAndStripEditMonitorCandidates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CRDT-Sync-\(UUID().uuidString)")
        let assetsA = root.appendingPathComponent("assets-a", isDirectory: true)
        let assetsB = root.appendingPathComponent("assets-b", isDirectory: true)
        let syncFolder = root.appendingPathComponent("sync", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: assetsA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assetsB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: syncFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let devA = UUID()
        let devB = UUID()
        let fixedNow = Date(timeIntervalSince1970: 1_765_400_000)

        var stateA = WorkspaceState()
        stateA.stats.recordSession(deviceID: devA, characters: 600, words: 150, durationSeconds: 60, at: fixedNow)
        stateA.dictionaryCandidates = [
            DictionaryCandidate(operationID: UUID(), appBundleID: "com.apple.Notes", rawSpan: "오인식", polishedSpan: "오인식", replacement: "기기전용후보", occurrences: 2)
        ]

        var stateB = WorkspaceState()
        stateB.stats.recordSession(deviceID: devB, characters: 900, words: 220, durationSeconds: 90, at: fixedNow)

        let folderSync = FolderSync()
        let afterA = try await folderSync.synchronize(state: stateA, localAssets: assetsA, folder: syncFolder, deviceID: devA)
        let afterB = try await folderSync.synchronize(state: stateB, localAssets: assetsB, folder: syncFolder, deviceID: devB)
        // Re-sync B -> same totals (idempotent, never double-counted) and zero local candidates leaked from A.
        let afterBTwice = try await folderSync.synchronize(state: afterB, localAssets: assetsB, folder: syncFolder, deviceID: devB)
        let afterASecond = try await folderSync.synchronize(state: afterA, localAssets: assetsA, folder: syncFolder, deviceID: devA)

        #expect(afterB.dictionaryCandidates.isEmpty)
        #expect(afterB.stats.totalCharacters == 1500)
        #expect(afterBTwice.stats.totalCharacters == 1500)
        #expect(afterASecond.stats.totalCharacters == 1500)

        // RestoreBackup retains CRDT stats monotone merge cleanly.
        let store = await MainActor.run { WorkspaceStore(directory: storeDir) }
        try await MainActor.run {
            try store.update { state in
                state.stats.recordSession(deviceID: devA, characters: 300, words: 75, durationSeconds: 30, at: fixedNow)
            }
            try store.update { state in
                state.stats.recordSession(deviceID: devA, characters: 450, words: 100, durationSeconds: 45, at: fixedNow)
            }
            try store.restoreBackup()
            #expect(store.state.stats.totalCharacters == 750)
            #expect(store.state.stats.totalSessions == 2)
        }
    }

    @Test func legacyV1BackfillAndPartialV2BackwardCompatibilityAreDeterministic() throws {
        let docID = UUID()
        let v1JSON = #"""
        {
          "version": 1,
          "documents": [
            {
              "id": "\#(docID.uuidString)",
              "updatedAt": 1700000000,
              "createdAt": 1700000000,
              "kind": "dictation",
              "title": "레거시 문서",
              "original": "안녕하세요 테스트 문장입니다",
              "result": "안녕하세요 테스트 문장입니다"
            }
          ],
          "terms": [],
          "commands": [],
          "profiles": [],
          "memories": [],
          "clips": [],
          "deleted": []
        }
        """#

        var migratedOne = try WorkspaceStore.decode(Data(v1JSON.utf8))
        let migratedTwo = try WorkspaceStore.decode(Data(v1JSON.utf8))
        #expect(migratedOne.version == 1)
        #expect(migratedOne.stats == migratedTwo.stats)
        #expect(migratedOne.stats.totalCharacters == "안녕하세요 테스트 문장입니다".count)
        #expect(migratedOne.stats.totalWords == 3)
        #expect(migratedOne.stats.totalSessions == 1)
        #expect(migratedOne.stats.dailyByDevice[ProductivityStats.legacyBackfillDeviceID] != nil)

        // Independent upgrades from same v1 JSON merge without doubling totals.
        migratedOne.merge(migratedTwo)
        #expect(migratedOne.stats.totalCharacters == migratedTwo.stats.totalCharacters)
        #expect(migratedOne.stats.totalSessions == 1)

        // v2 JSON with dailyByDevice present recomputes summary fields automatically on decode.
        let devID = UUID()
        let v2PartialStatsJSON = #"""
        {
          "version": 2,
          "documents": [],
          "terms": [],
          "commands": [],
          "profiles": [],
          "memories": [],
          "clips": [],
          "deleted": [],
          "stats": {
            "dailyByDevice": [
              "\#(devID.uuidString)",
              {
                "2026-12-10": {
                  "dayKey": "2026-12-10",
                  "sessions": 2,
                  "words": 50,
                  "characters": 360,
                  "durationSeconds": 60
                }
              }
            ]
          }
        }
        """#
        let decodedV2 = try WorkspaceStore.decode(Data(v2PartialStatsJSON.utf8))
        #expect(decodedV2.stats.totalCharacters == 360)
        #expect(decodedV2.stats.totalWords == 50)
        #expect(decodedV2.stats.totalSessions == 2)
        #expect(decodedV2.stats.averageCPM == 360)
        #expect(decodedV2.stats.averageWPM == 50)
        #expect(decodedV2.stats.estimatedSavedMinutes == 1.0)

        // Validation rejects negative DailyStats metrics.
        var badState = WorkspaceState()
        badState.stats.dailyByDevice[devID] = [
            "2026-12-10": DailyStats(dayKey: "2026-12-10", sessions: -1, words: 10, characters: 40, durationSeconds: 10)
        ]
        #expect(throws: WorkspaceError.invalidArchive) {
            try badState.validate()
        }
    }

    @Test func sameDayResetExcludesPreResetAggregatesPreservesPostResetRecordsAndSupportsLegacyBuckets() throws {
        let devA = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let devB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
        let devC = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

        // Fixed UTC day: 2026-12-10
        let preResetMorning = Date(timeIntervalSince1970: 1_796_893_200) // 2026-12-10 09:00:00Z
        let preResetLateMorning = preResetMorning.addingTimeInterval(1_800) // 09:30:00Z
        let resetAt10am = preResetMorning.addingTimeInterval(3_600) // 10:00:00Z
        let postReset11am = resetAt10am.addingTimeInterval(3_600) // 11:00:00Z
        let resetAtNoon = resetAt10am.addingTimeInterval(7_200) // 12:00:00Z
        let postReset1pm = resetAtNoon.addingTimeInterval(3_600) // 13:00:00Z
        let earlierDay = preResetMorning.addingTimeInterval(-86_400) // 2026-12-09
        let laterDay = preResetMorning.addingTimeInterval(86_400) // 2026-12-11

        // 1. Cross-device same-day reset: stale replica (20 chars) vs reset + post-reset (30 chars) => 30 (not 50).
        var staleReplica = ProductivityStats()
        staleReplica.recordSession(deviceID: devA, characters: 20, words: 5, durationSeconds: 10, at: preResetMorning, calendar: Self.fixedCalendar)

        var resetReplica = ProductivityStats()
        resetReplica.reset(at: resetAt10am, calendar: Self.fixedCalendar)
        resetReplica.recordSession(deviceID: devB, characters: 30, words: 8, durationSeconds: 15, at: postReset11am, calendar: Self.fixedCalendar)

        // Direct stale write on the same day before resetAt is rejected.
        var directCheck = resetReplica
        directCheck.recordSession(deviceID: devA, characters: 20, words: 5, durationSeconds: 10, at: preResetLateMorning, calendar: Self.fixedCalendar)
        #expect(directCheck.totalCharacters == 30)
        #expect(directCheck.totalSessions == 1)

        var mergeStaleIntoReset = resetReplica
        mergeStaleIntoReset.merge(staleReplica, calendar: Self.fixedCalendar)
        var mergeResetIntoStale = staleReplica
        mergeResetIntoStale.merge(resetReplica, calendar: Self.fixedCalendar)

        #expect(mergeStaleIntoReset == mergeResetIntoStale)
        #expect(mergeStaleIntoReset.totalCharacters == 30)
        #expect(mergeStaleIntoReset.totalSessions == 1)
        #expect(mergeStaleIntoReset.dailyByDevice[devA] == nil)

        // Repeated idempotent merge preserves 30.
        var idempotent = mergeStaleIntoReset
        idempotent.merge(staleReplica, calendar: Self.fixedCalendar)
        idempotent.merge(resetReplica, calendar: Self.fixedCalendar)
        #expect(idempotent == mergeStaleIntoReset)

        // 2. Same-device same-day reset: devA 20 chars -> reset -> devA 10 chars vs stale devA 20 chars => 10 (not max 20).
        var sameDeviceStale = ProductivityStats()
        sameDeviceStale.recordSession(deviceID: devA, characters: 20, words: 4, durationSeconds: 8, at: preResetMorning, calendar: Self.fixedCalendar)

        var sameDeviceReset = sameDeviceStale
        sameDeviceReset.reset(at: resetAt10am, calendar: Self.fixedCalendar)
        sameDeviceReset.recordSession(deviceID: devA, characters: 10, words: 2, durationSeconds: 4, at: postReset11am, calendar: Self.fixedCalendar)

        var sameOrder1 = sameDeviceReset
        sameOrder1.merge(sameDeviceStale, calendar: Self.fixedCalendar)
        var sameOrder2 = sameDeviceStale
        sameOrder2.merge(sameDeviceReset, calendar: Self.fixedCalendar)
        #expect(sameOrder1 == sameOrder2)
        #expect(sameOrder1.totalCharacters == 10)
        #expect(sameOrder1.totalSessions == 1)

        // 3. Second reset on the same day supersedes earlier same-day reset epoch.
        var firstResetEpoch = ProductivityStats()
        firstResetEpoch.reset(at: resetAt10am, calendar: Self.fixedCalendar)
        firstResetEpoch.recordSession(deviceID: devA, characters: 25, words: 6, durationSeconds: 12, at: postReset11am, calendar: Self.fixedCalendar)

        var secondResetEpoch = firstResetEpoch
        secondResetEpoch.reset(at: resetAtNoon, calendar: Self.fixedCalendar)
        secondResetEpoch.recordSession(deviceID: devB, characters: 15, words: 4, durationSeconds: 6, at: postReset1pm, calendar: Self.fixedCalendar)

        var twoResetsOrder1 = firstResetEpoch
        twoResetsOrder1.merge(secondResetEpoch, calendar: Self.fixedCalendar)
        var twoResetsOrder2 = secondResetEpoch
        twoResetsOrder2.merge(firstResetEpoch, calendar: Self.fixedCalendar)
        #expect(twoResetsOrder1 == twoResetsOrder2)
        #expect(twoResetsOrder1.totalCharacters == 15)
        #expect(twoResetsOrder1.totalSessions == 1)

        // 4. Three-replica associativity across earlier day, same day, and later day.
        var replicaA = ProductivityStats()
        replicaA.recordSession(deviceID: devA, characters: 100, words: 20, durationSeconds: 20, at: earlierDay, calendar: Self.fixedCalendar)
        replicaA.recordSession(deviceID: devA, characters: 20, words: 5, durationSeconds: 10, at: preResetMorning, calendar: Self.fixedCalendar)

        var replicaB = ProductivityStats()
        replicaB.reset(at: resetAt10am, calendar: Self.fixedCalendar)
        replicaB.recordSession(deviceID: devB, characters: 30, words: 8, durationSeconds: 15, at: postReset11am, calendar: Self.fixedCalendar)
        replicaB.recordSession(deviceID: devB, characters: 40, words: 10, durationSeconds: 20, at: laterDay, calendar: Self.fixedCalendar)

        var replicaC = ProductivityStats()
        replicaC.reset(at: resetAtNoon, calendar: Self.fixedCalendar)
        replicaC.recordSession(deviceID: devC, characters: 15, words: 4, durationSeconds: 6, at: postReset1pm, calendar: Self.fixedCalendar)
        replicaC.recordSession(deviceID: devC, characters: 50, words: 12, durationSeconds: 25, at: laterDay, calendar: Self.fixedCalendar)

        var leftAssoc = replicaA
        leftAssoc.merge(replicaB, calendar: Self.fixedCalendar)
        leftAssoc.merge(replicaC, calendar: Self.fixedCalendar)

        var bc = replicaB
        bc.merge(replicaC, calendar: Self.fixedCalendar)
        var rightAssoc = replicaA
        rightAssoc.merge(bc, calendar: Self.fixedCalendar)

        #expect(leftAssoc == rightAssoc)
        // Earlier day (100) pruned; 10am epoch (30 on same day) pruned by noon reset; laterDay buckets survive (40 + 50) + noon same-day (15).
        #expect(leftAssoc.totalCharacters == 15 + 40 + 50)
        #expect(leftAssoc.totalSessions == 3)
        #expect(leftAssoc.bestStreakDays == 2)

        // 5. Legacy JSON without resetEpoch decodes cleanly (resetEpoch == nil) and is pruned by same-day reset.
        let legacyV2SameDayJSON = #"""
        {
          "version": 2,
          "documents": [],
          "terms": [],
          "commands": [],
          "profiles": [],
          "memories": [],
          "clips": [],
          "deleted": [],
          "stats": {
            "dailyByDevice": [
              "\#(devA.uuidString)",
              {
                "2026-12-10": {
                  "dayKey": "2026-12-10",
                  "sessions": 1,
                  "words": 5,
                  "characters": 20,
                  "durationSeconds": 10
                }
              }
            ]
          }
        }
        """#
        let decodedLegacy = try WorkspaceStore.decode(Data(legacyV2SameDayJSON.utf8))
        #expect(decodedLegacy.stats.totalCharacters == 20)
        var mergedWithLegacy = resetReplica
        mergedWithLegacy.merge(decodedLegacy.stats, calendar: Self.fixedCalendar)
        #expect(mergedWithLegacy.totalCharacters == 30)
        #expect(mergedWithLegacy.dailyByDevice[devA] == nil)
    }
}
