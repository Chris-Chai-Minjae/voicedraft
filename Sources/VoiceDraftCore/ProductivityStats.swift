import Foundation

public struct DailyStats: Codable, Equatable, Sendable {
    public var dayKey: String
    public var sessions: Int
    public var words: Int
    public var characters: Int
    public var durationSeconds: Double
    public var resetEpoch: Date?

    public init(
        dayKey: String,
        sessions: Int = 0,
        words: Int = 0,
        characters: Int = 0,
        durationSeconds: Double = 0,
        resetEpoch: Date? = nil
    ) {
        self.dayKey = dayKey
        self.sessions = sessions
        self.words = words
        self.characters = characters
        self.durationSeconds = durationSeconds
        self.resetEpoch = resetEpoch
    }

    private enum CodingKeys: String, CodingKey {
        case dayKey, sessions, words, characters, durationSeconds, resetEpoch
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dayKey = try container.decode(String.self, forKey: .dayKey)
        sessions = try container.decodeIfPresent(Int.self, forKey: .sessions) ?? 0
        words = try container.decodeIfPresent(Int.self, forKey: .words) ?? 0
        characters = try container.decodeIfPresent(Int.self, forKey: .characters) ?? 0
        durationSeconds = try container.decodeIfPresent(Double.self, forKey: .durationSeconds) ?? 0
        resetEpoch = try container.decodeIfPresent(Date.self, forKey: .resetEpoch)
    }
}

public struct ProductivityStats: Codable, Equatable, Sendable {
    /// Deterministic device bucket used when backfilling legacy v1 documents so independent upgrades merge without double-counting.
    public static let legacyBackfillDeviceID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    public var totalCharacters: Int = 0
    public var totalWords: Int = 0
    public var totalDurationSeconds: Double = 0
    public var totalSessions: Int = 0
    public var dailyByDevice: [UUID: [String: DailyStats]] = [:]
    public var lastActiveDay: String? = nil
    public var currentStreakDays: Int = 0
    public var bestStreakDays: Int = 0
    public var lastUpdatedAt: Date = .distantPast
    public var resetAt: Date? = nil

    public init() {}

    public var averageWPM: Double {
        guard totalDurationSeconds > 0 else { return 0 }
        return Double(totalWords) / (totalDurationSeconds / 60.0)
    }

    public var averageCPM: Double {
        guard totalDurationSeconds > 0 else { return 0 }
        return Double(totalCharacters) / (totalDurationSeconds / 60.0)
    }

    public var estimatedSavedMinutes: Double {
        // Reference manual Korean typing baseline ~180 CPM vs speech output.
        let manualMinutes = Double(totalCharacters) / 180.0
        let speechMinutes = totalDurationSeconds / 60.0
        return max(0, manualMinutes - speechMinutes)
    }

    public mutating func recordSession(
        deviceID: UUID,
        characters: Int,
        words: Int,
        durationSeconds: Double,
        at date: Date = Date(),
        calendar: Calendar = .current
    ) {
        let key = Self.dayKey(for: date, calendar: calendar)
        let resetDayKey = resetAt.map { Self.dayKey(for: $0, calendar: calendar) }
        if let resetAt, let resetDayKey {
            if date < resetAt || key < resetDayKey {
                return
            }
        }
        let safeCharacters = max(0, characters)
        let safeWords = max(0, words)
        let safeDuration = durationSeconds.isFinite ? max(0, durationSeconds) : 0

        var bucket: DailyStats
        if let existing = dailyByDevice[deviceID, default: [:]][key],
           !Self.isBucketPrunedByReset(dayKey: key, bucket: existing, resetAt: resetAt, resetDayKey: resetDayKey) {
            bucket = existing
            if let resetAt {
                bucket.resetEpoch = Self.maxOptionalDate(bucket.resetEpoch, resetAt)
            }
        } else {
            bucket = DailyStats(dayKey: key, resetEpoch: resetAt)
        }
        bucket.sessions += 1
        bucket.words += safeWords
        bucket.characters += safeCharacters
        bucket.durationSeconds += safeDuration
        dailyByDevice[deviceID, default: [:]][key] = bucket
        lastUpdatedAt = max(lastUpdatedAt, date)
        recomputeFromBuckets(calendar: calendar)
    }

    public mutating func reset(at date: Date = Date(), calendar: Calendar = .current) {
        resetAt = Self.maxOptionalDate(resetAt, date)
        dailyByDevice.removeAll()
        bestStreakDays = 0
        lastUpdatedAt = max(lastUpdatedAt, date)
        recomputeFromBuckets(calendar: calendar)
    }

    public mutating func merge(_ other: ProductivityStats) {
        merge(other, calendar: .current)
    }

    public mutating func merge(_ other: ProductivityStats, calendar: Calendar) {
        let mergedResetAt = Self.maxOptionalDate(resetAt, other.resetAt)
        let resetDayKey = mergedResetAt.map { Self.dayKey(for: $0, calendar: calendar) }

        var mergedBuckets: [UUID: [String: DailyStats]] = [:]
        func absorb(_ source: [UUID: [String: DailyStats]]) {
            for (deviceID, buckets) in source {
                var target = mergedBuckets[deviceID] ?? [:]
                for (dayKey, rawBucket) in buckets {
                    if Self.isBucketPrunedByReset(dayKey: dayKey, bucket: rawBucket, resetAt: mergedResetAt, resetDayKey: resetDayKey) {
                        continue
                    }
                    let safeDuration = rawBucket.durationSeconds.isFinite ? max(0, rawBucket.durationSeconds) : 0
                    let sanitized = DailyStats(
                        dayKey: dayKey,
                        sessions: max(0, rawBucket.sessions),
                        words: max(0, rawBucket.words),
                        characters: max(0, rawBucket.characters),
                        durationSeconds: safeDuration,
                        resetEpoch: rawBucket.resetEpoch
                    )
                    if let current = target[dayKey] {
                        target[dayKey] = DailyStats(
                            dayKey: dayKey,
                            sessions: max(current.sessions, sanitized.sessions),
                            words: max(current.words, sanitized.words),
                            characters: max(current.characters, sanitized.characters),
                            durationSeconds: max(current.durationSeconds, sanitized.durationSeconds),
                            resetEpoch: Self.maxOptionalDate(current.resetEpoch, sanitized.resetEpoch)
                        )
                    } else {
                        target[dayKey] = sanitized
                    }
                }
                if !target.isEmpty {
                    mergedBuckets[deviceID] = target
                }
            }
        }

        // Prune both sides against mergedResetAt before taking monotone max so same-day pre-reset data cannot resurrect.
        absorb(dailyByDevice)
        absorb(other.dailyByDevice)

        resetAt = mergedResetAt
        dailyByDevice = mergedBuckets
        lastUpdatedAt = max(lastUpdatedAt, other.lastUpdatedAt)
        recomputeFromBuckets(calendar: calendar)
    }

    public mutating func recomputeFromBuckets(calendar: Calendar = .current) {
        let resetDayKey: String? = resetAt.map { Self.dayKey(for: $0, calendar: calendar) }
        var chars = 0
        var words = 0
        var duration = 0.0
        var sessions = 0
        var activeDays: Set<String> = []

        for buckets in dailyByDevice.values {
            for (dayKey, stats) in buckets {
                if Self.isBucketPrunedByReset(dayKey: dayKey, bucket: stats, resetAt: resetAt, resetDayKey: resetDayKey) {
                    continue
                }
                chars += max(0, stats.characters)
                words += max(0, stats.words)
                duration += stats.durationSeconds.isFinite ? max(0, stats.durationSeconds) : 0
                sessions += max(0, stats.sessions)
                if stats.sessions > 0 || stats.characters > 0 {
                    activeDays.insert(dayKey)
                }
            }
        }

        totalCharacters = chars
        totalWords = words
        totalDurationSeconds = duration
        totalSessions = sessions
        lastActiveDay = activeDays.max()
        let streak = Self.longestAndCurrentStreak(days: activeDays)
        currentStreakDays = streak.current
        bestStreakDays = streak.best
    }

    private static func isBucketPrunedByReset(
        dayKey: String,
        bucket: DailyStats,
        resetAt: Date?,
        resetDayKey: String?
    ) -> Bool {
        guard let resetAt, let resetDayKey else { return false }
        if dayKey < resetDayKey {
            return true
        }
        if dayKey == resetDayKey {
            guard let epoch = bucket.resetEpoch else { return true }
            return epoch < resetAt
        }
        return false
    }

    private static func maxOptionalDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case (.some(let l), .some(let r)): return max(l, r)
        case (.some(let l), .none): return l
        case (.none, .some(let r)): return r
        case (.none, .none): return nil
        }
    }

    public static func backfilledFromLegacyDocuments(
        _ documents: [LibraryDocument],
        calendar: Calendar = .current
    ) -> ProductivityStats {
        var stats = ProductivityStats()
        var latestDate = Date.distantPast
        for doc in documents {
            let raw = doc.result.isEmpty ? doc.original : doc.result
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let chars = doc.characterCount > 0 ? doc.characterCount : trimmed.count
            let words = doc.wordCount > 0 ? doc.wordCount : trimmed.split(whereSeparator: { $0.isWhitespace }).count
            let duration = doc.audio.reduce(0.0) { sum, part in
                guard part.duration.isFinite, part.duration > 0 else { return sum }
                return sum + part.duration
            }
            guard chars > 0 || words > 0 || duration > 0 else { continue }
            let key = dayKey(for: doc.createdAt, calendar: calendar)
            var bucket = stats.dailyByDevice[legacyBackfillDeviceID, default: [:]][key] ?? DailyStats(dayKey: key)
            bucket.sessions += 1
            bucket.words += max(0, words)
            bucket.characters += max(0, chars)
            bucket.durationSeconds += duration
            stats.dailyByDevice[legacyBackfillDeviceID, default: [:]][key] = bucket
            latestDate = max(latestDate, doc.updatedAt)
        }
        stats.lastUpdatedAt = latestDate
        stats.recomputeFromBuckets(calendar: calendar)
        return stats
    }

    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    private static func longestAndCurrentStreak(days: Set<String>) -> (current: Int, best: Int) {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let sortedDates = days.compactMap { formatter.date(from: $0) }.sorted()
        guard !sortedDates.isEmpty else { return (0, 0) }

        var best = 1
        var run = 1
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        for i in 1..<sortedDates.count {
            let diff = cal.dateComponents([.day], from: sortedDates[i - 1], to: sortedDates[i]).day ?? 0
            if diff == 1 {
                run += 1
                best = max(best, run)
            } else if diff > 1 {
                run = 1
            }
        }
        return (run, best)
    }

    private enum CodingKeys: String, CodingKey {
        case totalCharacters, totalWords, totalDurationSeconds, totalSessions
        case dailyByDevice, lastActiveDay, currentStreakDays, bestStreakDays, lastUpdatedAt, resetAt
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        totalCharacters = try value.decodeIfPresent(Int.self, forKey: .totalCharacters) ?? 0
        totalWords = try value.decodeIfPresent(Int.self, forKey: .totalWords) ?? 0
        totalDurationSeconds = try value.decodeIfPresent(Double.self, forKey: .totalDurationSeconds) ?? 0
        totalSessions = try value.decodeIfPresent(Int.self, forKey: .totalSessions) ?? 0
        dailyByDevice = try value.decodeIfPresent([UUID: [String: DailyStats]].self, forKey: .dailyByDevice) ?? [:]
        lastActiveDay = try value.decodeIfPresent(String.self, forKey: .lastActiveDay)
        currentStreakDays = try value.decodeIfPresent(Int.self, forKey: .currentStreakDays) ?? 0
        bestStreakDays = try value.decodeIfPresent(Int.self, forKey: .bestStreakDays) ?? 0
        lastUpdatedAt = try value.decodeIfPresent(Date.self, forKey: .lastUpdatedAt) ?? .distantPast
        resetAt = try value.decodeIfPresent(Date.self, forKey: .resetAt)
        if !dailyByDevice.isEmpty {
            recomputeFromBuckets()
        }
    }
}
