import Foundation
import GRDB
import QwenVoiceCore
import XCTest

/// Populated historical schemas are upgraded by the shipped migrator, rather
/// than recreating a current-schema database and only testing its readers.
final class GenerationMigrationUpgradeTests: XCTestCase {
    func testPopulatedV1UpgradesWithoutChangingRetainedHistory() throws {
        try assertUpgrade(from: "v1_create_generations")
    }

    func testPopulatedV2UpgradesWithoutChangingRetainedHistory() throws {
        try assertUpgrade(from: "v2_add_sortOrder")
    }

    func testPopulatedV5UpgradesWithoutChangingLongFormHistory() throws {
        try assertUpgrade(from: "v5_add_long_form_project", hasLongFormColumns: true)
    }

    func testPopulatedV7UpgradeRetainsSignedSeedAndUnknownReceipt() throws {
        let queue = try seededQueue(upTo: "v7_index_generations_audioPath")
        try queue.write { db in
            try db.execute(sql: "UPDATE generations SET seed = ? WHERE id = 41", arguments: [Int64.min])
        }
        let migrator = GenerationMigrations.makeMigrator()
        try migrator.migrate(queue)
        try migrator.migrate(queue)
        try queue.read { db in
            let rows = try Generation.order(Generation.Columns.id).fetchAll(db)
            XCTAssertEqual(rows.map(\.id), [3, 41])
            XCTAssertEqual(rows[1].samplingSeed, UInt64(1) << 63)
            XCTAssertTrue(rows.allSatisfy { $0.completionReceipt == nil })
            XCTAssertEqual(try sequence(in: db), 41)
        }
    }

    func testReceiptPersistsWithRowAndRecoveryEntryWhileOldJournalsDecode() throws {
        let queue = try DatabaseQueue()
        try GenerationMigrations.makeMigrator().migrate(queue)
        let request = GenerationRequest(
            mode: .custom, modelID: "pro_custom_speed", text: "Receipt fixture.",
            outputPath: "/nonexistent/receipt.wav", shouldStream: false,
            languageHint: "french", payload: .custom(speakerID: "aiden", deliveryStyle: nil),
            seed: UInt64.max
        )
        let receipt = GenerationCompletionReceipt(
            request: GenerationRequestReceipt(
                request: request, generationID: UUID(), effectiveSeed: UInt64.max,
                warmState: .cold, predecessorIdentityDigest: nil, retryAttempt: 0, operationGeneration: 1
            ), outputWAVDigest: String(repeating: "a", count: 64),
            durationSeconds: 2, finishReason: .maxTokens, usedStreaming: false
        )
        var record = Generation(
            text: request.text, mode: "custom", modelTier: "speed", voice: "aiden", emotion: nil,
            speed: nil, audioPath: request.outputPath, duration: 2,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            seed: -1, completionReceipt: receipt
        )
        try queue.write { db in try record.insert(db) }
        let fetched = try queue.read { try Generation.fetchOne($0) }
        XCTAssertEqual(fetched, record)
        XCTAssertEqual(fetched?.samplingSeed, UInt64.max)
        let entry = GenerationHistoryOutboxEntry(operation: .append, generation: record)
        let encoded = try JSONEncoder().encode(entry)
        XCTAssertEqual(try JSONDecoder().decode(GenerationHistoryOutboxEntry.self, from: encoded), entry)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var generation = try XCTUnwrap(object["generation"] as? [String: Any])
        generation.removeValue(forKey: "completionReceipt")
        object["generation"] = generation
        let old = try JSONDecoder().decode(
            GenerationHistoryOutboxEntry.self, from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertNil(old.generation.completionReceipt)
        XCTAssertEqual(old.generation.samplingSeed, UInt64.max)

        try queue.write { db in
            try db.execute(sql: "UPDATE generations SET completionReceipt = 'malformed' WHERE id = ?", arguments: [record.id])
        }
        XCTAssertThrowsError(try queue.read { try Generation.fetchOne($0) })
    }

    func testV5UpgradePreservesDeletedAutoincrementHighWater() throws {
        let queue = try seededQueue(upTo: "v5_add_long_form_project")
        try insertAndDeleteHighWater(in: queue)

        try GenerationMigrations.makeMigrator().migrate(queue)

        try queue.write { db in
            XCTAssertEqual(try sequence(in: db), 900)
            try insertNext(in: db)
            XCTAssertEqual(db.lastInsertedRowID, 901, "Additive migrations preserve ids of deleted takes")
        }
    }

    /// DA-14: the v3 rebuild retains the live ids and carries the deleted
    /// take's sqlite_sequence bound over, so the first take after the upgrade
    /// takes a new id rather than one a deleted take held.
    func testV3RebuildKeepsTheDeletedHighWaterMark() throws {
        for version in ["v1_create_generations", "v2_add_sortOrder"] {
            let queue = try seededQueue(upTo: version)
            try insertAndDeleteHighWater(in: queue)

            try GenerationMigrations.makeMigrator().migrate(queue)

            try queue.write { db in
                XCTAssertEqual(try sequence(in: db), 900, version)
                try insertNext(in: db)
                XCTAssertEqual(db.lastInsertedRowID, 901, "\(version): ids stay monotonic across the v3 rebuild")
            }
        }
    }

    /// A History cleared before the upgrade copies no rows, so the rebuilt table
    /// has no sequence row of its own and the carried bound is inserted.
    func testV3RebuildOfAClearedHistoryKeepsTheDeletedHighWaterMark() throws {
        for version in ["v1_create_generations", "v2_add_sortOrder"] {
            let queue = try DatabaseQueue()
            try GenerationMigrations.makeMigrator().migrate(queue, upTo: version)
            try insertAndDeleteHighWater(in: queue)

            try GenerationMigrations.makeMigrator().migrate(queue)

            try queue.write { db in
                XCTAssertEqual(try sequence(in: db), 900, version)
                try insertNext(in: db)
                XCTAssertEqual(db.lastInsertedRowID, 901, version)
            }
        }
    }

    /// A database with no deleted takes keeps the bound its live rows give, and
    /// an empty one starts from nothing (SQLite may leave a zero sequence row
    /// after the empty copy), so its first take is id 1.
    func testV3RebuildWithoutADeletedTakeKeepsTheLiveBound() throws {
        let seeded = try seededQueue(upTo: "v2_add_sortOrder")
        try GenerationMigrations.makeMigrator().migrate(seeded)
        try seeded.write { db in
            XCTAssertEqual(try sequence(in: db), 41)
        }

        let empty = try DatabaseQueue()
        try GenerationMigrations.makeMigrator().migrate(empty, upTo: "v2_add_sortOrder")
        try GenerationMigrations.makeMigrator().migrate(empty)
        try empty.write { db in
            XCTAssertEqual(try sequence(in: db) ?? 0, 0)
            try insertNext(in: db)
            XCTAssertEqual(db.lastInsertedRowID, 1)
        }
    }

    private func assertUpgrade(from version: String, hasLongFormColumns: Bool = false) throws {
        let queue = try seededQueue(upTo: version)
        let retainedColumns = "id, text, mode, modelTier, voice, emotion, speed, audioPath, duration, createdAt"
            + (hasLongFormColumns ? ", longFormProjectID, longFormRole" : "")
        let retainedQuery = "SELECT \(retainedColumns) FROM generations ORDER BY id"
        let before = try queue.read { try Row.fetchAll($0, sql: retainedQuery) }

        let migrator = GenerationMigrations.makeMigrator()
        try migrator.migrate(queue)

        try queue.write { db in
            XCTAssertEqual(try Row.fetchAll(db, sql: retainedQuery), before, version)
            XCTAssertEqual(Set(try db.columns(in: "generations").map(\.name)), [
                "id", "text", "mode", "modelTier", "voice", "emotion", "speed", "audioPath",
                "duration", "createdAt", "longFormProjectID", "longFormRole", "seed", "completionReceipt",
            ])
            let rows = try Generation.order(Generation.Columns.id).fetchAll(db)
            XCTAssertEqual(rows.map(\.id), [3, 41])
            XCTAssertEqual(rows.map(\.audioPath), ["/nonexistent/shared-history.wav", "/nonexistent/shared-history.wav"])
            XCTAssertTrue(rows.allSatisfy { $0.seed == nil }, "Pre-v6 seeds must remain unknown")
            XCTAssertNil(rows[0].voice)
            XCTAssertNil(rows[0].emotion)
            XCTAssertNil(rows[0].speed)
            XCTAssertNil(rows[0].duration)
            XCTAssertNil(rows[0].longFormProjectID)
            XCTAssertNil(rows[0].longFormRole)
            XCTAssertEqual(rows[1].longFormProjectID, hasLongFormColumns ? "historical-project" : nil)
            XCTAssertEqual(rows[1].longFormRole, hasLongFormColumns ? "joined" : nil)
            try assertIndexes(in: db)
            XCTAssertEqual(try sequence(in: db), 41, "Live ids survive the table rebuild")
            try insertNext(in: db)
            XCTAssertEqual(db.lastInsertedRowID, 42)
            // The signed storage bit pattern must survive repeated migration;
            // nil stays nil for the historical row whose seed was not recorded.
            try db.execute(sql: "UPDATE generations SET seed = ? WHERE id = 41", arguments: [Int64.min])
        }

        let upgraded = try queue.read { try Generation.order(Generation.Columns.id).fetchAll($0) }
        let applied = try queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier") }
        XCTAssertEqual(applied.count, 8)
        try migrator.migrate(queue)
        try queue.read { db in
            XCTAssertEqual(try Generation.order(Generation.Columns.id).fetchAll(db), upgraded, "Repeated migration is idempotent")
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"), applied)
            XCTAssertEqual(try sequence(in: db), 42)
            XCTAssertEqual(upgraded[1].samplingSeed, UInt64(1) << 63)
            XCTAssertNil(upgraded[0].samplingSeed)
            try assertIndexes(in: db)
        }
    }

    private func seededQueue(upTo version: String) throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        try GenerationMigrations.makeMigrator().migrate(queue, upTo: version)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO generations (id, text, mode, modelTier, voice, emotion, speed, audioPath, duration, createdAt)
                VALUES (3, 'older retained take', 'custom', 'speed', NULL, NULL, NULL,
                        '/nonexistent/shared-history.wav', NULL, '2025-01-01 12:00:00'),
                       (41, 'newer retained take', 'design', 'quality', 'narrator', 'calm', 0.9,
                        '/nonexistent/shared-history.wav', 2.5, '2025-02-01 12:00:00')
                """)
            if version == "v2_add_sortOrder" {
                try db.execute(sql: "UPDATE generations SET sortOrder = CASE id WHEN 41 THEN 0 ELSE 1 END")
            }
            if version == "v5_add_long_form_project" {
                try db.execute(sql: """
                    UPDATE generations SET longFormProjectID = 'historical-project', longFormRole = 'joined' WHERE id = 41
                    """)
            }
        }
        return queue
    }

    private func insertAndDeleteHighWater(in queue: DatabaseQueue) throws {
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO generations (id, text, mode, modelTier, audioPath)
                VALUES (900, 'deleted take', 'custom', 'speed', '/nonexistent/deleted-history.wav')
                """)
            try db.execute(sql: "DELETE FROM generations WHERE id = 900")
            XCTAssertEqual(try sequence(in: db), 900)
        }
    }

    private func sequence(in db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'generations'")
    }

    private func insertNext(in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO generations (text, mode, modelTier, audioPath)
            VALUES ('post-upgrade take', 'custom', 'speed', '/nonexistent/post-upgrade.wav')
            """)
    }

    private func assertIndexes(in db: Database) throws {
        let indexes = try db.indexes(on: "generations")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: indexes.map { ($0.name, $0.columns) }), [
            "idx_generations_createdAt": ["createdAt"],
            "idx_generations_longFormProjectID": ["longFormProjectID"],
            "idx_generations_audioPath": ["audioPath"],
        ])
        XCTAssertFalse(try XCTUnwrap(indexes.first { $0.name == "idx_generations_audioPath" }).isUnique,
                       "Multiple takes can legitimately reference the same audio")
    }
}

/// PA-19: the History database service both apps share, opened on a private
/// directory through its root-directory seam. The page query, the long-form
/// acceptance journal and error classification have their own suites; these
/// tests hold the service's own CRUD, idempotence, supersession and fail-closed
/// open behavior against real SQLite.
final class DatabaseServiceTests: XCTestCase {
    private func makeRoot(creatingDirectory: Bool = true) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("DatabaseService-\(UUID().uuidString)", isDirectory: true)
        if creatingDirectory {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeService() throws -> DatabaseService {
        DatabaseService(rootDirectory: try makeRoot())
    }

    private func row(
        _ audioPath: String,
        text: String = "PA-19 fixture take",
        at seconds: TimeInterval,
        projectID: String? = nil,
        role: String? = nil
    ) -> Generation {
        Generation(
            id: nil,
            text: text,
            mode: "custom",
            modelTier: "speed",
            voice: "Aiden",
            emotion: nil,
            speed: nil,
            audioPath: audioPath,
            duration: 1.5,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 + seconds),
            longFormProjectID: projectID,
            longFormRole: role,
            seed: 42
        )
    }

    func testSavedRowsReadBackNewestFirstAndPageThroughTheService() throws {
        let service = try makeService()
        XCTAssertEqual(try service.fetchAllGenerations(), [])

        var saved: [Generation] = []
        for index in 0..<3 {
            var generation = row("/nonexistent/take-\(index).wav", text: "take \(index)", at: Double(index))
            try service.saveGeneration(&generation)
            XCTAssertNotNil(generation.id, "The insert assigns the row id")
            saved.append(generation)
        }

        XCTAssertEqual(try service.fetchAllGenerations().map(\.text), ["take 2", "take 1", "take 0"])
        XCTAssertEqual(try service.fetchAllGenerations().first?.id, saved[2].id)

        let page = try service.fetchGenerationPage(GenerationHistoryPageRequest(limit: 2))
        XCTAssertEqual(page.rows.map(\.text), ["take 2", "take 1"])
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.archiveCount, 3)
    }

    func testSaveGenerationsPersistsBatchAndSkipsEmptyInput() throws {
        // Empty input returns without opening the database.
        let uncreatedRoot = try makeRoot(creatingDirectory: false)
        let uncreatedService = DatabaseService(rootDirectory: uncreatedRoot)
        var emptyBatch: [Generation] = []
        XCTAssertNoThrow(try uncreatedService.saveGenerations(&emptyBatch))
        XCTAssertFalse(FileManager.default.fileExists(atPath: uncreatedRoot.path))

        // Non-empty batch fails closed when the database cannot open.
        var blockedBatch = [row("/nonexistent/blocked-batch.wav", at: 0)]
        XCTAssertThrowsError(try uncreatedService.saveGenerations(&blockedBatch)) { error in
            XCTAssertEqual((error as? HistoryPersistenceError)?.operation, .write)
        }

        // Batch persists every row in one write transaction and assigns IDs.
        let service = try makeService()
        var batch = (0..<5).map { index in
            row("/nonexistent/batch-\(index).wav", text: "batch \(index)", at: Double(index))
        }
        try service.saveGenerations(&batch)
        XCTAssertEqual(batch.compactMap(\.id).count, 5)
        XCTAssertEqual(Set(batch.compactMap(\.id)).count, 5)
        XCTAssertEqual(
            try service.fetchAllGenerations().map(\.text),
            ["batch 4", "batch 3", "batch 2", "batch 1", "batch 0"]
        )
    }

    @concurrent func testSaveIfMissingIsIdempotentByAudioPath() async throws {
        let service = try makeService()
        let first = try await service.saveGenerationIfMissingAsync(row("/nonexistent/same.wav", text: "original", at: 0))
        let firstID = try XCTUnwrap(first.id)

        // A retried outbox commit for the same audio returns the stored row unchanged.
        let retried = try await service.saveGenerationAsync(row("/nonexistent/same.wav", text: "retried", at: 5))
        XCTAssertEqual(retried.id, firstID)
        XCTAssertEqual(retried.text, "original")

        let other = try await service.saveGenerationAsync(row("/nonexistent/other.wav", at: 10))
        XCTAssertNotEqual(other.id, firstID)
        XCTAssertEqual(try service.fetchAllGenerations().count, 2)
    }

    @concurrent func testReplacingTheJoinedOutputSupersedesOnlyThatProjectsJoinedRow() async throws {
        let service = try makeService()
        _ = try await service.saveGenerationAsync(
            row("/nonexistent/p-segment.wav", at: 0, projectID: "project-p", role: "segment")
        )
        let firstJoined = try await service.replaceLongFormJoinedGenerationAsync(
            row("/nonexistent/p-joined-1.wav", at: 1, projectID: "project-p", role: "joined")
        )
        let otherProject = try await service.replaceLongFormJoinedGenerationAsync(
            row("/nonexistent/q-joined.wav", at: 2, projectID: "project-q", role: "joined")
        )

        let replacement = try await service.replaceLongFormJoinedGenerationIfMissingAsync(
            row("/nonexistent/p-joined-2.wav", at: 3, projectID: "project-p", role: "joined")
        )
        var roles = Dictionary(
            uniqueKeysWithValues: try service.fetchAllGenerations().map { ($0.audioPath, $0.longFormRole) }
        )
        XCTAssertEqual(roles["/nonexistent/p-joined-1.wav"], "superseded", "The older joined output stays deletable")
        XCTAssertEqual(roles["/nonexistent/p-joined-2.wav"], "joined")
        XCTAssertEqual(roles["/nonexistent/p-segment.wav"], "segment", "Segments are untouched")
        XCTAssertEqual(roles["/nonexistent/q-joined.wav"], "joined", "Another project's joined output is untouched")
        XCTAssertNotEqual(replacement.id, firstJoined.id)
        XCTAssertNotNil(otherProject.id)

        // Replaying the accepted replacement is a no-op: it returns the stored row.
        let replayed = try await service.replaceLongFormJoinedGenerationAsync(
            row("/nonexistent/p-joined-2.wav", at: 4, projectID: "project-p", role: "joined")
        )
        XCTAssertEqual(replayed.id, replacement.id)
        roles = Dictionary(
            uniqueKeysWithValues: try service.fetchAllGenerations().map { ($0.audioPath, $0.longFormRole) }
        )
        XCTAssertEqual(roles["/nonexistent/p-joined-2.wav"], "joined")
        XCTAssertEqual(try service.fetchAllGenerations().count, 4)
    }

    func testReferencedAudioPathsReachEveryQueryChunk() throws {
        let service = try makeService()
        XCTAssertEqual(try service.referencedAudioPaths(among: []), [])

        let candidates = (0..<1_203).map { "/nonexistent/candidate-\($0).wav" }
        let referenced: Set<String> = [candidates[0], candidates[499], candidates[500], candidates[1_202]]
        for (offset, path) in referenced.sorted().enumerated() {
            var generation = row(path, at: Double(offset))
            try service.saveGeneration(&generation)
        }
        var unrelated = row("/nonexistent/not-a-candidate.wav", at: 100)
        try service.saveGeneration(&unrelated)

        // 1 203 paths query in three 500-path chunks.
        XCTAssertEqual(try service.referencedAudioPaths(among: candidates), referenced)
    }

    func testDeletesRemoveOneRowOrABoundedClear() throws {
        let service = try makeService()
        var ids: [Int64] = []
        for index in 0..<3 {
            var generation = row("/nonexistent/delete-\(index).wav", at: Double(index))
            try service.saveGeneration(&generation)
            ids.append(try XCTUnwrap(generation.id))
        }

        try service.deleteGeneration(id: ids[1])
        XCTAssertEqual(
            try service.fetchAllGenerations().map(\.audioPath),
            ["/nonexistent/delete-2.wav", "/nonexistent/delete-0.wav"]
        )
        try service.deleteGeneration(id: ids[1])
        XCTAssertEqual(try service.fetchAllGenerations().count, 2, "Deleting a missing row is harmless")

        // Clear-all is bounded by the newest id it saw: it removes those rows,
        // reports their audio, and keeps a take saved after the bound (AUD-05).
        let bound = ids[2]
        var later = row("/nonexistent/delete-later.wav", at: 10)
        try service.saveGeneration(&later)
        let removed = try service.deleteGenerations(throughID: bound)
        XCTAssertEqual(Set(removed), ["/nonexistent/delete-0.wav", "/nonexistent/delete-2.wav"])
        XCTAssertEqual(try service.fetchAllGenerations().map(\.audioPath), ["/nonexistent/delete-later.wav"])
        XCTAssertEqual(try service.deleteGenerations(throughID: bound), [], "A resumed clear deletes nothing twice")
    }

    // MARK: - Long-form recovery (PA-30)

    private struct InjectedFailure: Error {}

    /// A long-form acceptance a suspended History interrupted, prepared under the
    /// service's root with its journal marked resumable.
    private func interruptedAcceptance(in root: URL) throws -> LongFormHistoryAcceptanceTests.Fixture {
        let f = try LongFormHistoryAcceptanceTests.makeFixture(
            in: root,
            journalRoot: root.appendingPathComponent("history-outbox/long-form", isDirectory: true)
        )
        XCTAssertThrowsError(try f.queue.write { db in
            try f.store.prepare(f.input, in: db)
            throw InjectedFailure()
        })
        XCTAssertTrue(try f.store.markResumable(f.input))
        return f
    }

    func testLongFormRecoveryCompletesAnInterruptedAcceptanceInOneCall() throws {
        let root = try makeRoot().resolvingSymlinksInPath()
        let f = try interruptedAcceptance(in: root)
        let service = DatabaseService(rootDirectory: root)

        try service.reconcileLongFormRecovery()

        XCTAssertFalse(f.store.hasPendingRecovery, "The rows commit, then the journal retires, in one call")
        let rows = try service.fetchAllGenerations()
        XCTAssertEqual(rows.count, 4, "The prior joined output, both segments and the new joined output")
        XCTAssertEqual(rows.filter { $0.longFormRole == "joined" }.map(\.audioPath), [f.input.joined.audioPath])
        XCTAssertEqual(rows.filter { $0.longFormRole == "superseded" }.map(\.audioPath), [f.oldJoined.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.input.joined.audioPath), "The audio is kept")
        XCTAssertNotEqual(try Data(contentsOf: f.input.manifestURL), f.oldManifest, "The new manifest stays")
        XCTAssertNoThrow(try service.reconcileLongFormRecovery(), "Nothing is left to settle")
        XCTAssertEqual(try service.fetchAllGenerations().count, 4)
    }

    func testParallelLineNamesAtOneInstantKeepIndependentAudioAndHistory() async throws {
        let root = try makeRoot()
        let service = DatabaseService(rootDirectory: root)
        let instant = Date(timeIntervalSince1970: 1_790_431_387.25)
        let ids = (0 ..< 4).map { _ in UUID() }
        let files = ids.map {
            root.appendingPathComponent(GenerationOutputFileName.batchName(generationID: $0, date: instant))
        }
        XCTAssertEqual(Set(files).count, ids.count)
        for (i, file) in files.enumerated() {
            XCTAssertTrue(file.lastPathComponent.contains(ids[i].uuidString.lowercased()))
            XCTAssertEqual(GenerationOutputFileName.exportName(forTakeNamed: file.lastPathComponent),
                           GenerationOutputFileName.make(date: instant))
            try Data([UInt8(i)]).write(to: file, options: .atomic)
            let saved = try await service.saveGenerationIfMissingAsync(row(file.path, text: "\(i)", at: 0))
            XCTAssertEqual(saved.text, "\(i)")
        }
        let rows = try service.fetchAllGenerations()
        XCTAssertEqual(rows.count, files.count)
        for item in rows {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: item.audioPath)), Data([try XCTUnwrap(UInt8(item.text))]))
        }
    }

    func testLongFormRecoveryWithNothingPendingMakesNoWrite() throws {
        // No database can be opened under a missing directory, so any write
        // would throw: with nothing pending the service never reaches one.
        let root = try makeRoot(creatingDirectory: false)
        let service = DatabaseService(rootDirectory: root)
        XCTAssertNoThrow(try service.reconcileLongFormRecovery())
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testLongFormRecoveryFailsClosedOnAnUnreadableJournal() throws {
        let root = try makeRoot()
        let service = DatabaseService(rootDirectory: root)
        var standalone = row("/nonexistent/standalone.wav", at: 0)
        try service.saveGeneration(&standalone)
        let journals = root.appendingPathComponent("history-outbox/long-form", isDirectory: true)
        try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: true)
        let journal = journals.appendingPathComponent(String(repeating: "0", count: 64) + ".json")
        let damaged = Data("damaged fixture journal".utf8)
        try damaged.write(to: journal)

        // The first pass throws, so the call ends there rather than retrying.
        XCTAssertThrowsError(try service.reconcileLongFormRecovery()) { error in
            XCTAssertEqual((error as? HistoryPersistenceError)?.operation, .write)
        }
        XCTAssertEqual(try Data(contentsOf: journal), damaged, "The journal stays for Retry or export")
        XCTAssertEqual(
            try service.fetchAllGenerations().map(\.audioPath),
            ["/nonexistent/standalone.wav"],
            "Unrelated History stays readable"
        )
    }

    @concurrent func testDiscardingUnreadableLongFormRecoveryUnblocksHistoryWrites() async throws {
        let root = try makeRoot()
        let service = DatabaseService(rootDirectory: root)
        let journals = root.appendingPathComponent("history-outbox/long-form", isDirectory: true)
        try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: true)
        let journal = journals.appendingPathComponent(String(repeating: "0", count: 64) + ".json")
        let damaged = Data("damaged fixture journal".utf8)
        try damaged.write(to: journal)
        let take = row("/nonexistent/queued.wav", at: 1)
        do {
            _ = try await service.saveGenerationIfMissingAsync(take)
            XCTFail("A write reconciles first, so the damaged journal blocks it")
        } catch {}

        XCTAssertEqual(try service.setAsideUnresolvableLongFormRecovery(), 1)

        _ = try await service.saveGenerationIfMissingAsync(take)
        XCTAssertEqual(try service.fetchAllGenerations().map(\.audioPath), ["/nonexistent/queued.wav"])
        let kept = try FileManager.default.contentsOfDirectory(at: journals, includingPropertiesForKeys: nil)
        XCTAssertEqual(kept.map(\.pathExtension), ["unreadable"])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(kept.first)), damaged, "Set aside, never deleted")
    }

    /// F-16: Discard completes an acceptance a suspended History interrupted
    /// instead of setting it aside; its journal retires on the next pass.
    func testDiscardCompletesAResumableAcceptanceInsteadOfSettingItAside() throws {
        let root = try makeRoot().resolvingSymlinksInPath()
        let f = try interruptedAcceptance(in: root)
        let service = DatabaseService(rootDirectory: root)

        XCTAssertEqual(try service.setAsideUnresolvableLongFormRecovery(), 0)
        XCTAssertEqual(try f.queue.read { db in try Generation.fetchCount(db) }, 4, "Its rows commit in Discard's write")
        XCTAssertTrue(f.store.hasPendingRecovery, "The journal stays until a later pass sees them committed")

        try service.reconcileLongFormRecovery()
        XCTAssertFalse(f.store.hasPendingRecovery)
        XCTAssertEqual(try f.queue.read { db in try Generation.fetchCount(db) }, 4)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.input.joined.audioPath))
    }

    /// F-16 ownership: while a long-form journal Retry cannot resolve is
    /// pending, a single delete and clear-all fail closed and delete nothing.
    /// Once Discard sets it aside they run, clear-all never hands back the
    /// audio the set-aside journal names (no row holds it), and a relaunched
    /// History writes normally.
    func testAnUnresolvableJournalHoldsDeleteAndClearUntilDiscardThenKeepsItsAudio() throws {
        let root = try makeRoot().resolvingSymlinksInPath()
        let f = try LongFormHistoryAcceptanceTests.makeFixture(
            in: root,
            journalRoot: root.appendingPathComponent("history-outbox/long-form", isDirectory: true)
        )
        try f.queue.write { db in try f.store.prepare(f.input, in: db) }
        // Readable, but recovery may not overwrite an unrelated manifest edit.
        try Data("another accepted identity".utf8).write(to: f.input.manifestURL)
        let service = DatabaseService(rootDirectory: root)
        // History withholds project rows while the journal is pending; read the file directly.
        let storedPaths = { try f.queue.read { db in try Generation.fetchAll(db).map(\.audioPath) } }
        let priorID = try XCTUnwrap(try f.queue.read { db in try Generation.fetchOne(db)?.id })

        XCTAssertThrowsError(try service.deleteGeneration(id: priorID))
        XCTAssertThrowsError(try service.deleteGenerations(throughID: priorID))
        XCTAssertEqual(try storedPaths(), [f.oldJoined.path], "Nothing was deleted")

        XCTAssertEqual(try service.setAsideUnresolvableLongFormRecovery(), 1)
        XCTAssertEqual(try service.deleteGenerations(throughID: priorID), [f.oldJoined.path],
                       "Clear-all hands back only its rows' audio")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.input.joined.audioPath))
        XCTAssertEqual(f.store.setAsideAudioPaths()?.contains(f.input.joined.audioPath), true,
                       "The leftover review keeps the set-aside joined take")

        let relaunched = DatabaseService(rootDirectory: root)
        var take = row("/nonexistent/after-discard.wav", at: 2)
        try relaunched.saveGeneration(&take)
        XCTAssertEqual(try relaunched.fetchAllGenerations().map(\.audioPath), ["/nonexistent/after-discard.wav"])
    }

    /// A2-01: a restore or device migration moves the container, and the rows
    /// still name the old one.
    func testRowsUnderARootThatMovedAreRebasedWhenHistoryOpens() throws {
        let oldRoot = try makeRoot()
        let fileManager = FileManager.default
        let takes = oldRoot.appendingPathComponent("outputs/CustomVoice", isDirectory: true)
        try fileManager.createDirectory(at: takes, withIntermediateDirectories: true)
        let moved = takes.appendingPathComponent("take.wav")
        try Data("RIFF".utf8).write(to: moved)
        // A folder that still exists must keep its rows: a custom output folder, a diagnostics root.
        let elsewhere = try makeRoot().appendingPathComponent("outputs/kept.wav")
        try fileManager.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)

        do {
            let service = DatabaseService(rootDirectory: oldRoot)
            // The last row sits under a root that is gone and whose audio did not come along
            // (an unmounted volume): it must not be rewritten.
            let paths = [moved.path, elsewhere.path, "/nonexistent/take.wav", "/unmounted-volume/outputs/kept.wav"]
            for (index, path) in paths.enumerated() {
                var generation = row(path, at: Double(index))
                try service.saveGeneration(&generation)
            }
        }

        let newRoot = fileManager.temporaryDirectory
            .appendingPathComponent("DatabaseService-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: newRoot) }
        try fileManager.moveItem(at: oldRoot, to: newRoot)

        let reopened = DatabaseService(rootDirectory: newRoot)
        let paths = Set(try reopened.fetchAllGenerations().map(\.audioPath))
        let rebased = newRoot.path + "/outputs/CustomVoice/take.wav"
        XCTAssertEqual(
            paths,
            [rebased, elsewhere.path, "/nonexistent/take.wav", "/unmounted-volume/outputs/kept.wav"]
        )
        XCTAssertTrue(fileManager.fileExists(atPath: rebased), "The rebased row reaches the audio that moved with it")

        // Opening again changes nothing.
        let again = DatabaseService(rootDirectory: newRoot)
        XCTAssertEqual(Set(try again.fetchAllGenerations().map(\.audioPath)), paths)
    }

    /// SEC-5 (BKL-09): History's connection turns secure delete on, from the
    /// first open of a fresh database.
    func testAFreshHistoryOpensWithSecureDeleteOn() throws {
        let root = try makeRoot()
        let queue = try DatabaseService.openQueue(
            at: root.appendingPathComponent("history.sqlite").path,
            rootDirectory: root
        )
        XCTAssertEqual(try queue.read { try Int.fetchOne($0, sql: "PRAGMA secure_delete") }, 1)
    }

    /// SEC-5: a deleted take's script is gone from the database file, both the
    /// part in the table's page and the end of a long script, which SQLite
    /// keeps on overflow pages that a delete moves to the free list. The kept
    /// take's script is found, so the scan reads the committed file.
    func testADeletedTakesScriptDoesNotStayInTheDatabaseFile() throws {
        let root = try makeRoot()
        let service = DatabaseService(rootDirectory: root)
        let token = UUID().uuidString
        let kept = "SEC5 kept \(token)"
        let short = "SEC5 short \(token)"
        let longStart = "SEC5 long start \(token)"
        let longEnd = "SEC5 long end \(token)"
        let long = longStart + String(repeating: " lorem ipsum", count: 2_000) + " " + longEnd

        var keptTake = row("/nonexistent/kept.wav", text: kept, at: 0)
        var shortTake = row("/nonexistent/short.wav", text: short, at: 1)
        var longTake = row("/nonexistent/long.wav", text: long, at: 2)
        try service.saveGeneration(&keptTake)
        try service.saveGeneration(&shortTake)
        try service.saveGeneration(&longTake)
        let shortID = try XCTUnwrap(shortTake.id)
        let longID = try XCTUnwrap(longTake.id)
        try service.deleteGeneration(id: shortID)
        try service.deleteGeneration(id: longID)

        let bytes = try Data(contentsOf: root.appendingPathComponent("history.sqlite"))
        XCTAssertNotNil(bytes.range(of: Data(kept.utf8)), "The kept take's script is in the file")
        for deleted in [short, longStart, longEnd] {
            XCTAssertNil(bytes.range(of: Data(deleted.utf8)), "\(deleted) stayed in the file")
        }
    }

    // MARK: - Long-form project delete (A4)

    /// A long-form project in a real History: its joined row and two segment
    /// rows, an older joined output a newer one replaced, and an unrelated
    /// take, each with an audio file, plus the delete path both screens run.
    private struct ProjectFixture {
        let service: DatabaseService
        let outbox: GenerationHistoryOutboxStore
        let audioDirectory: URL
        let coordinator: GenerationHistoryRecoveryCoordinator
        let engine: HistoryDeletionEngine
        let unit: HistoryDeletionUnitStore
        let joined: Generation
        let segments: [Generation]
        let replaced: Generation
        let standalone: Generation

        func delete(_ row: Generation) async -> HistoryDeletionResult {
            await coordinator.deleteUnit(
                recordID: row.id, audioPath: row.audioPath, using: engine, unit: unit,
                localization: VocelloLocalization()
            )
        }

        func remainingPaths() throws -> Set<String> {
            Set(try service.fetchAllGenerations().map(\.audioPath))
        }
    }

    private func makeProjectFixture() throws -> ProjectFixture {
        let root = try makeRoot()
        let service = DatabaseService(rootDirectory: root)
        let audio = root.appendingPathComponent("outputs", isDirectory: true)
        let outboxRoot = root.appendingPathComponent("outbox", isDirectory: true)
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outboxRoot, withIntermediateDirectories: true)
        let outbox = GenerationHistoryOutboxStore(rootURL: outboxRoot)

        func saved(
            _ name: String, at seconds: TimeInterval, projectID: String? = nil, role: String? = nil
        ) throws -> Generation {
            let url = audio.appendingPathComponent(name)
            try Data([0x52, 0x49, 0x46, 0x46]).write(to: url)
            var generation = row(url.path, text: name, at: seconds, projectID: projectID, role: role)
            try service.saveGeneration(&generation)
            return generation
        }
        let standalone = try saved("standalone.wav", at: 0)
        let replaced = try saved("joined-old.wav", at: 1, projectID: "project-a", role: "superseded")
        let segments = try [
            saved("segment-1.wav", at: 2, projectID: "project-a", role: "segment"),
            saved("segment-2.wav", at: 3, projectID: "project-a", role: "segment"),
        ]
        let joined = try saved("joined.wav", at: 4, projectID: "project-a", role: "joined")
        // Another project's segment never goes with this one.
        _ = try saved("other-segment.wav", at: 5, projectID: "project-b", role: "segment")

        let coordinator = GenerationHistoryRecoveryCoordinator(
            store: outbox,
            commitGeneration: { @concurrent _, generation in try await service.saveGenerationIfMissingAsync(generation) },
            fetchAllGenerations: { @concurrent in try service.fetchAllGenerationsForClear() },
            deleteGenerationsThrough: { @concurrent in try service.deleteGenerations(throughID: $0) },
            referencedAudioPaths: { @concurrent in try service.referencedAudioPaths(among: $0) }
        )
        let engine = HistoryDeletionEngine(
            deleteRecord: { try service.deleteGeneration(id: $0) },
            removeFile: { path in
                try GenerationHistoryAudioFile.removeUnreferenced(
                    atPath: path,
                    outbox: outbox,
                    referencedAudioPaths: { try service.referencedAudioPaths(among: $0) }
                )
            },
            fileExists: { FileManager.default.fileExists(atPath: $0) }
        )
        let unit = HistoryDeletionUnitStore(
            segmentRows: { try service.longFormSegmentRows(forJoinedRowID: $0) },
            deleteProject: { try service.deleteLongFormProject(joinedRowID: $0, segmentRowIDs: $1) }
        )
        return ProjectFixture(
            service: service, outbox: outbox, audioDirectory: audio,
            coordinator: coordinator, engine: engine, unit: unit,
            joined: joined, segments: segments, replaced: replaced, standalone: standalone
        )
    }

    func testOnlyAProjectsCurrentJoinedRowNamesSegmentsToDeleteWithIt() throws {
        let f = try makeProjectFixture()
        let joinedID = try XCTUnwrap(f.joined.id)

        XCTAssertEqual(
            try f.service.longFormSegmentRows(forJoinedRowID: joinedID),
            f.segments.map { HistoryDeletionRow(id: $0.id ?? -1, audioPath: $0.audioPath) },
            "The project's own segments, oldest first"
        )
        XCTAssertEqual(try f.service.longFormSegmentCount(forJoinedRowID: joinedID), 2)
        for other in [f.standalone, f.replaced, f.segments[0]] {
            let id = try XCTUnwrap(other.id)
            XCTAssertEqual(try f.service.longFormSegmentRows(forJoinedRowID: id), [], other.text)
            XCTAssertEqual(try f.service.longFormSegmentCount(forJoinedRowID: id), 0, other.text)
        }
    }

    /// D-4: deleting a long-form project removes its joined row, its segment
    /// rows and their audio, and nothing else.
    @concurrent func testDeletingALongFormProjectRemovesItsSegmentsAndTheirAudio() async throws {
        let f = try makeProjectFixture()
        let before = try f.remainingPaths()

        let result = await f.delete(f.joined)

        let project = [f.joined] + f.segments
        XCTAssertEqual(result.outcome, .deleted)
        XCTAssertEqual(Set(result.deletedRowIDs), Set(project.compactMap(\.id)))
        XCTAssertEqual(result.deletedAudioPaths, project.map(\.audioPath))
        for row in project {
            XCTAssertTrue(result.removesAudio(heldByPlayerAt: row.audioPath), row.text)
        }
        XCTAssertFalse(result.removesAudio(heldByPlayerAt: f.standalone.audioPath))
        XCTAssertEqual(result.unremovedAudioPaths, [])
        XCTAssertEqual(try f.remainingPaths(), before.subtracting(project.map(\.audioPath)))
        for row in project {
            XCTAssertFalse(FileManager.default.fileExists(atPath: row.audioPath), row.text)
        }
        for kept in [f.standalone, f.replaced] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: kept.audioPath), kept.text)
        }
        XCTAssertEqual(try f.outbox.loadPendingAudioRemovals(), [], "Every removed file left the pending list")
    }

    /// Any row that is not a project's current joined row is deleted alone.
    @concurrent func testDeletingAnOrdinaryTakeASegmentOrAReplacedOutputDeletesThatRowAlone() async throws {
        let f = try makeProjectFixture()
        var expected = try f.remainingPaths()

        for row in [f.standalone, f.segments[0], f.replaced] {
            let result = await f.delete(row)
            XCTAssertEqual(
                result,
                HistoryDeletionResult(
                    outcome: .deleted, deletedRowIDs: [row.id ?? -1], deletedAudioPaths: [row.audioPath],
                    unremovedAudioPaths: []
                ),
                row.text
            )
            expected.remove(row.audioPath)
            XCTAssertEqual(try f.remainingPaths(), expected, row.text)
            XCTAssertFalse(FileManager.default.fileExists(atPath: row.audioPath), row.text)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.joined.audioPath), "The project's output stays")
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.segments[1].audioPath), "Its other segment stays")
    }

    /// The rows go in one transaction: when it fails, the joined row, the
    /// segments and every audio file stay, and nothing is left listed.
    @concurrent func testAProjectDeleteThatFailsInTheDatabaseDeletesNothing() async throws {
        let f = try makeProjectFixture()
        let before = try f.remainingPaths()
        struct Refused: Error {}
        var unit = f.unit
        unit.deleteProject = { _, _ in throw Refused() }

        let result = await f.coordinator.deleteUnit(
            recordID: f.joined.id, audioPath: f.joined.audioPath, using: f.engine, unit: unit,
            localization: VocelloLocalization()
        )

        guard case .databaseFailure = result.outcome else {
            return XCTFail("Expected the database failure, got \(result.outcome)")
        }
        XCTAssertEqual(result.deletedRowIDs, [])
        XCTAssertFalse(result.unitChanged, "A storage failure is not a project that changed")
        XCTAssertEqual(try f.remainingPaths(), before)
        for row in [f.joined] + f.segments {
            XCTAssertTrue(FileManager.default.fileExists(atPath: row.audioPath), row.text)
        }
        XCTAssertEqual(try f.outbox.loadPendingAudioRemovals(), [], "The rows stayed, so no audio is listed")
    }

    /// The segment rows are read in one write and deleted in another, and a
    /// long-form save can land between them. A segment that joined the
    /// project after the read stops the delete: every row and every file
    /// stays, nothing is left listed for removal, and the result says the
    /// project changed, with the "busy, retry" guidance to show.
    @concurrent func testASegmentAddedBetweenTheReadAndTheDeleteDeletesNothing() async throws {
        let f = try makeProjectFixture()
        let service = f.service
        let addedURL = f.audioDirectory.appendingPathComponent("segment-3.wav")
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: addedURL)
        let added = row(addedURL.path, text: "segment-3.wav", at: 6, projectID: "project-a", role: "segment")
        var unit = f.unit
        unit.segmentRows = { joinedRowID in
            let rows = try service.longFormSegmentRows(forJoinedRowID: joinedRowID)
            // The other writer lands here, after the read and before the delete.
            var landed = added
            try service.saveGeneration(&landed)
            return rows
        }

        let result = await f.coordinator.deleteUnit(
            recordID: f.joined.id, audioPath: f.joined.audioPath, using: f.engine, unit: unit,
            localization: VocelloLocalization()
        )

        XCTAssertEqual(
            result,
            HistoryDeletionResult(
                outcome: .databaseFailure(
                    HistoryPersistenceError(operation: .delete, failure: .locked)
                        .interfaceMessage(VocelloLocalization())
                ),
                deletedRowIDs: [],
                deletedAudioPaths: [],
                unremovedAudioPaths: [],
                unitChanged: true
            )
        )
        let project = [f.joined] + f.segments
        let paths = try f.remainingPaths()
        XCTAssertTrue(paths.isSuperset(of: project.map(\.audioPath)), "Every row of the project stays")
        XCTAssertTrue(paths.contains(addedURL.path), "The segment that landed stays")
        for path in project.map(\.audioPath) + [addedURL.path] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), path)
        }
        XCTAssertEqual(try f.outbox.loadPendingAudioRemovals(), [], "The rows stayed, so no audio is listed")
    }

    /// The delete's own transaction refuses a row that is no longer the
    /// project's current joined row, and a segment list that is no longer the
    /// project's, whichever way it differs. Nothing is deleted.
    func testAProjectDeleteRefusesASupersededJoinedRowAndAStaleSegmentList() throws {
        let f = try makeProjectFixture()
        let before = try f.remainingPaths()
        let joinedID = try XCTUnwrap(f.joined.id)
        let replacedID = try XCTUnwrap(f.replaced.id)
        let segmentIDs = f.segments.compactMap(\.id)
        XCTAssertEqual(segmentIDs.count, 2)

        let stale: [(joined: Int64, segments: [Int64], why: String)] = [
            (replacedID, segmentIDs, "a newer joined output replaced the row"),
            (joinedID, [segmentIDs[0]], "the project holds a segment that was not read"),
            (joinedID, segmentIDs + [replacedID], "a row that was read is no longer one of its segments"),
            (joinedID, [], "the project has segments and none was read"),
        ]
        for attempt in stale {
            XCTAssertThrowsError(
                try f.service.deleteLongFormProject(joinedRowID: attempt.joined, segmentRowIDs: attempt.segments),
                attempt.why
            ) { error in
                XCTAssertTrue(error is HistoryDeletionUnitChanged, "\(attempt.why): \(error)")
            }
            XCTAssertEqual(try f.remainingPaths(), before, attempt.why)
        }

        // The list that is still the project's deletes it.
        try f.service.deleteLongFormProject(joinedRowID: joinedID, segmentRowIDs: segmentIDs.reversed())
        XCTAssertEqual(
            try f.remainingPaths(),
            before.subtracting(([f.joined] + f.segments).map(\.audioPath))
        )
    }

    func testAFailedOpenStaysFailedUntilAnExplicitReopen() throws {
        // The directory does not exist yet, so SQLite cannot create the database.
        let root = try makeRoot(creatingDirectory: false)
        let service = DatabaseService(rootDirectory: root)

        XCTAssertThrowsError(try service.fetchAllGenerations()) { error in
            XCTAssertEqual((error as? HistoryPersistenceError)?.operation, .read)
        }
        var generation = row("/nonexistent/blocked.wav", at: 0)
        XCTAssertThrowsError(try service.saveGeneration(&generation)) { error in
            XCTAssertEqual((error as? HistoryPersistenceError)?.operation, .write)
        }
        XCTAssertThrowsError(try service.deleteGenerations(throughID: 1)) { error in
            XCTAssertEqual((error as? HistoryPersistenceError)?.operation, .delete)
        }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertThrowsError(try service.fetchAllGenerations(), "The failure is kept until the user retries")

        try service.reopenIfNeeded()
        XCTAssertEqual(try service.fetchAllGenerations(), [])
        try service.saveGeneration(&generation)
        XCTAssertEqual(try service.fetchAllGenerations().map(\.audioPath), ["/nonexistent/blocked.wav"])
    }
}
