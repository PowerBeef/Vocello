import CryptoKit
import Darwin
import Foundation
import os
@testable import QwenVoiceCore
import XCTest

final class SharedModelComponentStoreTests: XCTestCase {
    private enum ProbeError: Error { case failed }

    func testContentAndCompatibilityIdentitiesAreDeterministicAndIndependent() throws {
        let first = try identity(path: "codec/config.json", bytes: Data("config".utf8))
        let second = try identity(path: "codec/weights.safetensors", bytes: Data("weights".utf8))
        let contentA = try SharedComponentContentIdentity(files: [first, second])
        let contentB = try SharedComponentContentIdentity(files: [second, first])
        XCTAssertEqual(contentA, contentB)

        let decoder = try compatibility(content: contentA, capability: .decoderOnly)
        let encoder = try compatibility(content: contentA, capability: .encoderAndDecoder)
        XCTAssertNotEqual(decoder.digest, contentA.digest)
        XCTAssertNotEqual(decoder.digest, encoder.digest)
        XCTAssertTrue(encoder.satisfies(decoder))
        XCTAssertFalse(decoder.satisfies(encoder))

        let profileChange = try SharedComponentCompatibilityIdentity(
            contentDigest: contentA.digest,
            componentSchemaVersion: 1,
            loaderABI: "qwen3-loader-v1",
            runtimeProfileSignature: "profile-b",
            encoderCapability: .decoderOnly
        )
        XCTAssertFalse(profileChange.satisfies(decoder))
    }

    /// RF-59: on a nearly full iPhone the earlier models go before a new one is installed; the update
    /// pins keep the shared blobs they held, so the new model still reuses them, until released.
    func testUpdatePinsKeepSharedBlobsThroughAnEarlyRemovalUntilReleased() throws {
        let root = try temporaryDirectory("update-pins")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let sharedBytes = Data("speech-tokenizer".utf8)
        let shared = try identity(path: "speech_tokenizer/model.safetensors", bytes: sharedBytes)
        let store = SharedModelComponentStore(modelsRoot: models)
        let model = models.appendingPathComponent("old-4bit", isDirectory: true)
        try write(sharedBytes, to: model.appendingPathComponent(shared.relativePath))
        try write(Data("weights".utf8), to: model.appendingPathComponent("model.safetensors"))
        let content = try SharedComponentContentIdentity(files: [shared])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "old-4bit", contentIdentity: content,
            compatibilityIdentity: try compatibility(content: content, capability: .encoderAndDecoder)
        )
        _ = try store.migrate(try SharedComponentMigrationPlan(modelFolder: "old-4bit", manifest: manifest)) { _ in }
        let blob = try store.blobURL(for: shared.sha256)

        XCTAssertEqual(store.pinSharedComponents(ofModelFolders: ["old-4bit", "absent"]), 1)
        // Every file the folder holds alone: all of them but the shared file, which the store links.
        let ownBytes = try FileManager.default.subpathsOfDirectory(atPath: model.path)
            .filter { $0 != shared.relativePath }
            .map { model.appendingPathComponent($0) }
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .reduce(Int64(0)) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        let result = store.reclaimRetiredFolders(["old-4bit"])
        XCTAssertEqual(result.removed, ["old-4bit"])
        XCTAssertEqual(result.freedBytes, ownBytes, "a file another link holds frees nothing")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path), "the pin keeps the blob through the removal")
        XCTAssertTrue(try store.containsVerified(content), "a new model still reuses it")

        store.releaseUpdatePins()
        _ = try store.reclaimUnreferencedComponents(gracePeriod: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path), "released, nothing holds it")
    }

    /// RF-59 (review of 2026-11-14, item 8): the Mac's "remove the earlier models first" pins the
    /// shared blobs the earlier folders hold, so an automatic reclamation keeps them for the new
    /// models until the pins are released; a removal that cannot record the plan removes nothing
    /// and leaves no pins.
    func testTheMacsRemovalBeforeTheUpdateKeepsSharedBlobsUntilReleased() throws {
        let root = try temporaryDirectory("make-room")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("models").path
            )
            try? FileManager.default.removeItem(at: root)
        }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let contract = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
        let registry = try ContractBackedModelRegistry(manifestURL: contract)
            .expandedForPlatform(.macOS, deviceClass: nil, includeBaseAliases: false)
        let earlier = "Qwen3-TTS-12Hz-1.7B-Base-8bit"
        let sharedBytes = Data("speech-tokenizer".utf8)
        let shared = try identity(path: "speech_tokenizer/model.safetensors", bytes: sharedBytes)
        let store = SharedModelComponentStore(modelsRoot: models)
        let model = models.appendingPathComponent(earlier, isDirectory: true)
        try write(sharedBytes, to: model.appendingPathComponent(shared.relativePath))
        try write(Data("weights".utf8), to: model.appendingPathComponent("model.safetensors"))
        let content = try SharedComponentContentIdentity(files: [shared])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: earlier, contentIdentity: content,
            compatibilityIdentity: try compatibility(content: content, capability: .encoderAndDecoder)
        )
        _ = try store.migrate(try SharedComponentMigrationPlan(modelFolder: earlier, manifest: manifest)) { _ in }
        let blob = try store.blobURL(for: shared.sha256)

        // No plan can be recorded (the models folder is read-only): nothing goes, no pin is left.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: models.path)
        let refused = registry.removeRetiredFoldersBeforeUpdate(in: models) { _ in false }
        XCTAssertEqual(refused.removed, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: model.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.updatePinsRoot.path), "the pins were released")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: models.path)

        let result = registry.removeRetiredFoldersBeforeUpdate(in: models) { _ in false }
        XCTAssertEqual(result.removed, [earlier])
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.path))
        _ = try store.reclaimUnreferencedComponents(gracePeriod: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path), "pinned through the removal and a reclamation")
        XCTAssertTrue(try store.containsVerified(content), "the new model still reuses it")

        registry.releaseModelUpdatePins(in: models)
        _ = try store.reclaimUnreferencedComponents(gracePeriod: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path), "released, nothing holds it")
    }

    /// RF-59: a retired package's folder goes through the store: the blob only it listed goes with
    /// it, the shared file the current model still lists stays linked, and a folder that cannot be
    /// removed is reported without stopping the others.
    func testRetiredFoldersAreReclaimedAndSharedFilesTheCurrentModelListsStay() throws {
        let root = try temporaryDirectory("retired")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let sharedBytes = Data("speech-tokenizer".utf8)
        let ownBytes = Data("only-the-retired-package".utf8)
        let shared = try identity(path: "speech_tokenizer/model.safetensors", bytes: sharedBytes)
        let own = try identity(path: "speech_tokenizer/old-only.bin", bytes: ownBytes)
        let store = SharedModelComponentStore(modelsRoot: models)
        for (folder, files) in [("old-4bit", [(shared, sharedBytes), (own, ownBytes)]), ("hybrid", [(shared, sharedBytes)])] {
            let model = models.appendingPathComponent(folder, isDirectory: true)
            for (file, bytes) in files {
                try write(bytes, to: model.appendingPathComponent(file.relativePath))
            }
            try write(Data("weights-\(folder)".utf8), to: model.appendingPathComponent("model.safetensors"))
            let content = try SharedComponentContentIdentity(files: files.map(\.0))
            let manifest = try SharedComponentInstalledModelManifest(
                modelIdentity: folder, contentIdentity: content,
                compatibilityIdentity: try compatibility(content: content, capability: .encoderAndDecoder)
            )
            _ = try store.migrate(try SharedComponentMigrationPlan(modelFolder: folder, manifest: manifest)) { _ in }
        }
        let ownBlob = try store.blobURL(for: own.sha256)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ownBlob.path))

        let result = store.reclaimRetiredFolders(["../escape", "old-4bit"])
        XCTAssertEqual(result.removed, ["old-4bit"], "the failure listed first stops nothing")
        XCTAssertEqual(Array(result.failed.keys), ["../escape"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("old-4bit").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownBlob.path), "the store released its own blob")
        let kept = models.appendingPathComponent("hybrid/\(shared.relativePath)")
        XCTAssertEqual(try Data(contentsOf: kept), sharedBytes)
        XCTAssertTrue(try sameFile(try store.blobURL(for: shared.sha256), kept))
        XCTAssertEqual(try store.audit(modelFolder: "hybrid").state, .healthy)
    }

    /// RF-59: the contract's retired folders decode, stay out of every current install folder, and
    /// become reclaimable, every model's, once any model's current artifact is verified.
    func testRetiredFoldersDecodeValidateAndWaitForTheCurrentModel() throws {
        let root = try temporaryDirectory("retired-contract")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
        func registry(_ edit: (inout [[String: Any]]) -> Void) throws -> ContractBackedModelRegistry {
            var contract = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: source)) as? [String: Any])
            var models = try XCTUnwrap(contract["models"] as? [[String: Any]])
            for index in models.indices { models[index].removeValue(forKey: "retiredFolders") }
            edit(&models)
            contract["models"] = models
            let url = root.appendingPathComponent("contract-\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: contract).write(to: url)
            return try ContractBackedModelRegistry(manifestURL: url)
        }

        let plain = try registry { _ in }
        XCTAssertTrue(plain.models.allSatisfy(\.retiredFolders.isEmpty), "absent in an older contract")

        let retiring = try registry { models in models[0]["retiredFolders"] = ["Old-Custom-4bit"] }
        let current = try XCTUnwrap(retiring.models.first)
        XCTAssertEqual(current.retiredFolders, ["Old-Custom-4bit"])
        let modelsDirectory = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(
            at: modelsDirectory.appendingPathComponent("Old-Custom-4bit"), withIntermediateDirectories: true
        )
        XCTAssertEqual(retiring.retiredFoldersToReclaim(in: modelsDirectory) { _ in false }, [],
                       "while no model is verified, every retired folder stays")
        XCTAssertEqual(retiring.retiredFoldersToReclaim(in: modelsDirectory) { $0.id == current.id }, ["Old-Custom-4bit"])
        let other = try XCTUnwrap(retiring.models.last)
        XCTAssertNotEqual(other.mode, current.mode)
        XCTAssertEqual(retiring.retiredFoldersToReclaim(in: modelsDirectory) { $0.id == other.id }, ["Old-Custom-4bit"],
                       "another mode's verified model frees them too (maintainer decision 2026-11-13)")
        // Every launch after the cleanup: folders listed, none left on disk, so nothing is verified.
        let emptyModels = root.appendingPathComponent("empty-models", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyModels, withIntermediateDirectories: true)
        for registry in [plain, retiring] {
            XCTAssertEqual(
                registry.retiredFoldersToReclaim(in: emptyModels) { _ in
                    XCTFail("nothing is verified when no retired folder is left")
                    return true
                },
                []
            )
        }
        XCTAssertEqual(
            retiring.expandedForPlatform(.macOS, deviceClass: nil, includeBaseAliases: true).models
                .filter { $0.mode == current.mode }.map(\.retiredFolders).first,
            ["Old-Custom-4bit"], "a resolved descriptor keeps them"
        )

        for bad in ["../models", "nested/folder", ".hidden", "", "with space", "Modèle"] {
            XCTAssertThrowsError(try registry { models in models[0]["retiredFolders"] = [bad] }, bad)
        }
        let currentFolder = try XCTUnwrap(plain.models.first?.folder)
        let variantFolder = try XCTUnwrap(plain.models.dropFirst().first?.variants.first?.folder)
        for current in [currentFolder, currentFolder.lowercased(), variantFolder, variantFolder.uppercased()] {
            XCTAssertThrowsError(try registry { models in models[2]["retiredFolders"] = [current] },
                                 "a current model or variant folder is never retired, in any case: \(current)")
        }

        // Only directories present on disk are returned.
        let presence = try registry { models in models[0]["retiredFolders"] = ["Old-Present", "Old-Absent", "Old-File"] }
        try FileManager.default.createDirectory(
            at: modelsDirectory.appendingPathComponent("Old-Present"), withIntermediateDirectories: true
        )
        try Data().write(to: modelsDirectory.appendingPathComponent("Old-File"))
        XCTAssertEqual(presence.retiredFoldersToReclaim(in: modelsDirectory) { _ in true }, ["Old-Present"])
        XCTAssertThrowsError(try registry { models in
            models[0]["retiredFolders"] = ["Twice"]
            models[1]["retiredFolders"] = ["twice"]
        }, "listed twice, whatever the case")
    }

    func testIdentityValidationRejectsTraversalDuplicateAndTamperedDigest() throws {
        XCTAssertThrowsError(try SharedComponentFileIdentity(
            relativePath: "../weights.bin",
            byteCount: 1,
            sha256: String(repeating: "a", count: 64)
        ))
        let file = try identity(path: "weights.bin", bytes: Data("a".utf8))
        XCTAssertThrowsError(try SharedComponentContentIdentity(files: [file, file]))

        let content = try SharedComponentContentIdentity(files: [file])
        let encoded = try JSONEncoder().encode(content)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["digest"] = String(repeating: "f", count: 64)
        let tampered = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try JSONDecoder().decode(SharedComponentContentIdentity.self, from: tampered))
    }

    func testPublishDeepVerifiesAndRepairsCorruptContentAddressedBlob() throws {
        let root = try temporaryDirectory("publish")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        try write(Data("immutable-component".utf8), to: source.appendingPathComponent("codec/weights.bin"))
        let file = try SharedComponentFileIdentity.verify(
            relativePath: "codec/weights.bin",
            fileURL: source.appendingPathComponent("codec/weights.bin")
        )
        let content = try SharedComponentContentIdentity(files: [file])
        let store = SharedModelComponentStore(modelsRoot: models)

        let first = try store.publish(content: content, from: source)
        XCTAssertEqual(first.publishedDigests, [file.sha256])
        XCTAssertTrue(first.reusedDigests.isEmpty)
        let blob = try store.blobURL(for: file.sha256)
        XCTAssertEqual(try Data(contentsOf: blob), Data("immutable-component".utf8))
        XCTAssertFalse(try blob.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink ?? true)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blob.path)
        try Data("corrupt-component".utf8).write(to: blob)
        let repaired = try store.publish(content: content, from: source)
        XCTAssertEqual(repaired.publishedDigests, [file.sha256])
        XCTAssertEqual(try Data(contentsOf: blob), Data("immutable-component".utf8))

        let reused = try store.publish(content: content, from: source)
        XCTAssertEqual(reused.reusedDigests, [file.sha256])
        XCTAssertTrue(reused.publishedDigests.isEmpty)
    }

    func testPublishRejectsSymbolicLinkSource() throws {
        let root = try temporaryDirectory("symlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        try write(Data("component".utf8), to: source.appendingPathComponent("real.bin"))
        try FileManager.default.createSymbolicLink(
            at: source.appendingPathComponent("linked.bin"),
            withDestinationURL: source.appendingPathComponent("real.bin")
        )
        let expected = try identity(path: "linked.bin", bytes: Data("component".utf8))
        let content = try SharedComponentContentIdentity(files: [expected])
        let store = SharedModelComponentStore(modelsRoot: root.appendingPathComponent("models"))

        XCTAssertThrowsError(try store.publish(content: content, from: source)) { error in
            XCTAssertEqual(
                error as? SharedModelComponentStoreError,
                .nonRegularFile(relativePath: "linked.bin")
            )
        }
    }

    func testPublishRejectsSymbolicLinkInIntermediatePath() throws {
        let root = try temporaryDirectory("symlink-ancestor")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try write(Data("component".utf8), to: outside.appendingPathComponent("weights.bin"))
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: source.appendingPathComponent("codec", isDirectory: true),
            withDestinationURL: outside
        )
        let expected = try identity(
            path: "codec/weights.bin",
            bytes: Data("component".utf8)
        )
        let store = SharedModelComponentStore(
            modelsRoot: root.appendingPathComponent("models", isDirectory: true)
        )

        XCTAssertThrowsError(try store.publish(
            content: SharedComponentContentIdentity(files: [expected]),
            from: source
        )) { error in
            XCTAssertEqual(
                error as? SharedModelComponentStoreError,
                .invalidRelativePath
            )
        }
    }

    func testMigrationUsesRegularHardLinksAndManifestDerivedLiveness() throws {
        let root = try temporaryDirectory("migration")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let componentBytes = Data("same-component-across-models".utf8)
        let component = try identity(path: "codec/shared.bin", bytes: componentBytes)
        let content = try SharedComponentContentIdentity(files: [component])
        let compatibility = try compatibility(content: content, capability: .encoderAndDecoder)
        let store = SharedModelComponentStore(modelsRoot: models)

        for (folder, modelIdentity) in [("model-a", "custom-speed"), ("model-b", "design-speed")] {
            let model = models.appendingPathComponent(folder, isDirectory: true)
            try write(componentBytes, to: model.appendingPathComponent(component.relativePath))
            try write(Data("unique-\(folder)".utf8), to: model.appendingPathComponent("model/weights.bin"))
            let manifest = try SharedComponentInstalledModelManifest(
                modelIdentity: modelIdentity,
                contentIdentity: content,
                compatibilityIdentity: compatibility
            )
            let plan = try SharedComponentMigrationPlan(modelFolder: folder, manifest: manifest)
            let result = try store.migrate(plan) { installed in
                guard FileManager.default.fileExists(
                    atPath: installed.appendingPathComponent("model/weights.bin").path
                ) else { throw ProbeError.failed }
            }
            XCTAssertEqual(result.linkedFileCount, 1)
        }

        let blob = try store.blobURL(for: component.sha256)
        let modelA = models.appendingPathComponent("model-a/codec/shared.bin")
        let modelB = models.appendingPathComponent("model-b/codec/shared.bin")
        XCTAssertTrue(try sameFile(blob, modelA))
        XCTAssertTrue(try sameFile(blob, modelB))
        XCTAssertFalse(try modelA.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink ?? true)
        XCTAssertEqual(try Data(contentsOf: models.appendingPathComponent("model-a/model/weights.bin")), Data("unique-model-a".utf8))
        XCTAssertEqual(
            try store.liveness(),
            SharedComponentLiveness(
                modelIdentities: ["custom-speed", "design-speed"],
                liveBlobDigests: [component.sha256]
            )
        )

        // The store publishes read-only inodes, so ordinary mutation fails.
        // If the owner deliberately changes inode permissions, every hard
        // link is affected; audits must fail closed until authenticated bytes
        // are republished and every model is relinked by repair.
        XCTAssertThrowsError(try FileHandle(forWritingTo: modelA))
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: modelA.path
        )
        let corruptHandle = try FileHandle(forWritingTo: modelA)
        try corruptHandle.truncate(atOffset: 0)
        try corruptHandle.write(contentsOf: Data("corrupt".utf8))
        try corruptHandle.close()
        XCTAssertEqual(try store.audit(modelFolder: "model-a").state, .corruptStore)
        XCTAssertEqual(try store.audit(modelFolder: "model-b").state, .corruptStore)

        let recovery = root.appendingPathComponent("authenticated-recovery", isDirectory: true)
        try write(componentBytes, to: recovery.appendingPathComponent(component.relativePath))
        _ = try store.publish(content: content, from: recovery)
        for folder in ["model-a", "model-b"] {
            _ = try store.repair(modelFolder: folder) { installed in
                guard FileManager.default.fileExists(
                    atPath: installed.appendingPathComponent("model/weights.bin").path
                ) else { throw ProbeError.failed }
            }
            XCTAssertEqual(try store.audit(modelFolder: folder).state, .healthy)
        }
        let repairedBlob = try store.blobURL(for: component.sha256)
        XCTAssertTrue(try sameFile(repairedBlob, modelA))
        XCTAssertTrue(try sameFile(repairedBlob, modelB))
        XCTAssertEqual(try Data(contentsOf: modelA), componentBytes)

        try store.deleteModel(modelFolder: "model-a")
        let firstPrune = try store.pruneUnreferencedComponents()
        XCTAssertTrue(firstPrune.removedDigests.isEmpty)
        XCTAssertEqual(firstPrune.preservedDigests, [component.sha256])
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))

        // The last model that listed the blob takes it with it (PA-22 / CORE-07).
        try store.deleteModel(modelFolder: "model-b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path))
        let finalPrune = try store.pruneUnreferencedComponents()
        XCTAssertTrue(finalPrune.removedDigests.isEmpty)
        XCTAssertTrue(finalPrune.preservedDigests.isEmpty)
    }

    func testValidationFailureAtomicallyRestoresOriginalModel() throws {
        let root = try temporaryDirectory("rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let model = models.appendingPathComponent("model-a", isDirectory: true)
        let componentBytes = Data("rollback-component".utf8)
        try write(componentBytes, to: model.appendingPathComponent("codec/shared.bin"))
        try write(Data("original-unique".utf8), to: model.appendingPathComponent("unique.bin"))
        let component = try identity(path: "codec/shared.bin", bytes: componentBytes)
        let content = try SharedComponentContentIdentity(files: [component])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "model-a",
            contentIdentity: content,
            compatibilityIdentity: compatibility(content: content, capability: .decoderOnly)
        )
        let store = SharedModelComponentStore(modelsRoot: models)

        XCTAssertThrowsError(try store.migrate(
            SharedComponentMigrationPlan(modelFolder: "model-a", manifest: manifest)
        ) { _ in
            throw ProbeError.failed
        }) { error in
            XCTAssertEqual(error as? SharedModelComponentStoreError, .validationFailed)
        }

        XCTAssertEqual(try Data(contentsOf: model.appendingPathComponent("codec/shared.bin")), componentBytes)
        XCTAssertEqual(try Data(contentsOf: model.appendingPathComponent("unique.bin")), Data("original-unique".utf8))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: model.appendingPathComponent(SharedComponentInstalledModelManifest.filename).path
        ))
        XCTAssertEqual(try store.audit(modelFolder: "model-a").state, .unmanaged)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: models.path)
            .filter { $0.contains("component-migration") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testRepairRestoresMissingAndCopiedComponentLinks() throws {
        let fixture = try migratedFixture(label: "repair")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let visible = fixture.model.appendingPathComponent(fixture.file.relativePath)
        try FileManager.default.removeItem(at: visible)
        try write(Data("standalone-copy".utf8), to: visible)

        let before = try fixture.store.audit(modelFolder: fixture.model.lastPathComponent)
        XCTAssertEqual(before.state, .repairable)
        XCTAssertEqual(before.copiedRelativePaths, [fixture.file.relativePath])

        _ = try fixture.store.repair(modelFolder: fixture.model.lastPathComponent) { installed in
            guard FileManager.default.fileExists(atPath: installed.appendingPathComponent("unique.bin").path) else {
                throw ProbeError.failed
            }
        }
        let blob = try fixture.store.blobURL(for: fixture.file.sha256)
        XCTAssertTrue(try sameFile(blob, visible))
        XCTAssertEqual(try fixture.store.audit(modelFolder: fixture.model.lastPathComponent).state, .healthy)

        try FileManager.default.removeItem(at: visible)
        XCTAssertEqual(try fixture.store.audit(modelFolder: fixture.model.lastPathComponent).state, .repairable)
        _ = try fixture.store.repair(modelFolder: fixture.model.lastPathComponent) { _ in }
        XCTAssertTrue(try sameFile(blob, visible))
    }

    func testCorruptStoreBlobFailsRepairClosed() throws {
        let fixture = try migratedFixture(label: "corrupt")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let blob = try fixture.store.blobURL(for: fixture.file.sha256)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blob.path)
        try Data("bad".utf8).write(to: blob)

        let audit = try fixture.store.audit(modelFolder: fixture.model.lastPathComponent)
        XCTAssertEqual(audit.state, .corruptStore)
        XCTAssertEqual(audit.corruptBlobDigests, [fixture.file.sha256])
        XCTAssertThrowsError(try fixture.store.repair(modelFolder: fixture.model.lastPathComponent) { _ in })
    }

    func testRepairRejectsSameSizeChangeOutsideCacheFingerprintSamples() throws {
        var payload = Data(repeating: 0xA5, count: 65_536)
        let fixture = try migratedFixture(label: "unsampled", bytes: payload)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let blob = try fixture.store.blobURL(for: fixture.file.sha256)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: blob.path)
        // Leave the first, middle and final 4 KiB unchanged.
        payload[16_384] ^= 1
        try payload.write(to: blob)
        let folder = fixture.model.lastPathComponent
        let audit = try fixture.store.audit(modelFolder: folder)
        XCTAssertEqual(audit.corruptBlobDigests, [fixture.file.sha256])
        XCTAssertThrowsError(try fixture.store.repair(modelFolder: folder) { _ in })
    }

    func testCorruptInstalledManifestPreventsPruning() throws {
        let fixture = try migratedFixture(label: "manifest")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let manifest = fixture.model.appendingPathComponent(SharedComponentInstalledModelManifest.filename)
        try Data("not-json".utf8).write(to: manifest, options: .atomic)
        let blob = try fixture.store.blobURL(for: fixture.file.sha256)

        XCTAssertThrowsError(try fixture.store.pruneUnreferencedComponents())
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
    }

    func testStagedInstallReusesVerifiedBlobPublishesHardLinksAndReclaimsBlobOnDelete() throws {
        let root = try temporaryDirectory("staged-install")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let stage = root.appendingPathComponent("stage", isDirectory: true)
        let componentBytes = Data("verified-component".utf8)
        try write(componentBytes, to: source.appendingPathComponent("speech_tokenizer/model.bin"))
        try write(Data("unique-model".utf8), to: stage.appendingPathComponent("model.bin"))
        let component = try SharedComponentFileIdentity.verify(
            relativePath: "speech_tokenizer/model.bin",
            fileURL: source.appendingPathComponent("speech_tokenizer/model.bin")
        )
        let content = try SharedComponentContentIdentity(files: [component])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "pro_custom:speed",
            contentIdentity: content,
            compatibilityIdentity: compatibility(content: content, capability: .encoderAndDecoder)
        )
        let plan = try SharedComponentMigrationPlan(modelFolder: "model-a", manifest: manifest)
        let store = SharedModelComponentStore(modelsRoot: models)
        _ = try store.publish(content: content, from: source)

        let result = try store.installStagedModel(plan, stagedModelURL: stage) { candidate in
            guard FileManager.default.fileExists(atPath: candidate.appendingPathComponent("model.bin").path),
                  FileManager.default.fileExists(
                      atPath: candidate.appendingPathComponent(component.relativePath).path
                  ) else { throw ProbeError.failed }
        }
        XCTAssertEqual(result.linkedFileCount, 1)
        let target = models.appendingPathComponent("model-a", isDirectory: true)
        let visible = target.appendingPathComponent(component.relativePath)
        let blob = try store.blobURL(for: component.sha256)
        XCTAssertTrue(try sameFile(blob, visible))
        let values = try visible.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        XCTAssertTrue(values.isRegularFile ?? false)
        XCTAssertFalse(values.isSymbolicLink ?? true)
        XCTAssertEqual(try store.audit(modelFolder: "model-a").state, .healthy)

        // No other model lists the component, so deleting its only model reclaims it.
        try store.deleteModel(modelFolder: "model-a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path))
    }

    func testStagedInstallValidationFailureLeavesExistingTargetAndStageUntouched() throws {
        let root = try temporaryDirectory("staged-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let stage = root.appendingPathComponent("stage", isDirectory: true)
        let target = models.appendingPathComponent("model-a", isDirectory: true)
        let componentBytes = Data("component".utf8)
        try write(componentBytes, to: source.appendingPathComponent("codec/shared.bin"))
        try write(Data("candidate".utf8), to: stage.appendingPathComponent("unique.bin"))
        try write(Data("original".utf8), to: target.appendingPathComponent("unique.bin"))
        let component = try SharedComponentFileIdentity.verify(
            relativePath: "codec/shared.bin",
            fileURL: source.appendingPathComponent("codec/shared.bin")
        )
        let content = try SharedComponentContentIdentity(files: [component])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "model-a",
            contentIdentity: content,
            compatibilityIdentity: compatibility(content: content, capability: .decoderOnly)
        )
        let plan = try SharedComponentMigrationPlan(modelFolder: "model-a", manifest: manifest)
        let store = SharedModelComponentStore(modelsRoot: models)
        _ = try store.publish(content: content, from: source)

        XCTAssertThrowsError(try store.installStagedModel(plan, stagedModelURL: stage) { _ in
            throw ProbeError.failed
        })
        XCTAssertEqual(
            try Data(contentsOf: target.appendingPathComponent("unique.bin")),
            Data("original".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: stage.appendingPathComponent("unique.bin")),
            Data("candidate".utf8)
        )
    }

    func testStagedInstallRejectsAnySymbolicLink() throws {
        let root = try temporaryDirectory("staged-symlink")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let stage = root.appendingPathComponent("stage", isDirectory: true)
        let bytes = Data("component".utf8)
        try write(bytes, to: stage.appendingPathComponent("codec/shared.bin"))
        try write(Data("unique".utf8), to: stage.appendingPathComponent("real.bin"))
        try FileManager.default.createSymbolicLink(
            at: stage.appendingPathComponent("linked.bin"),
            withDestinationURL: stage.appendingPathComponent("real.bin")
        )
        let component = try SharedComponentFileIdentity.verify(
            relativePath: "codec/shared.bin",
            fileURL: stage.appendingPathComponent("codec/shared.bin")
        )
        let content = try SharedComponentContentIdentity(files: [component])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "model-a",
            contentIdentity: content,
            compatibilityIdentity: compatibility(content: content, capability: .decoderOnly)
        )
        let store = SharedModelComponentStore(modelsRoot: models)

        XCTAssertThrowsError(try store.installStagedModel(
            SharedComponentMigrationPlan(modelFolder: "model-a", manifest: manifest),
            stagedModelURL: stage
        ) { _ in })
        XCTAssertFalse(FileManager.default.fileExists(atPath: models.appendingPathComponent("model-a").path))
    }

    func testInstalledIntegrityManifestReadsLegacySchemaAndRoundTripsSharedIdentity() throws {
        let legacy = Data(#"""
        {
          "schema_version": 1,
          "repo": "org/model",
          "revision": "revision",
          "target_folder": "model-a",
          "created_at_utc": "2026-07-17T00:00:00Z",
          "files": [{"path":"model.bin","size":3,"sha256":null}]
        }
        """#.utf8)
        let decodedLegacy = try JSONDecoder().decode(ModelAssetIntegrityManifest.self, from: legacy)
        XCTAssertEqual(decodedLegacy.schemaVersion, 1)
        XCTAssertNil(decodedLegacy.sharedComponentContentIdentity)
        XCTAssertNil(decodedLegacy.sharedComponentCompatibilityIdentity)

        let file = try identity(path: "codec/shared.bin", bytes: Data("shared".utf8))
        let content = try SharedComponentContentIdentity(files: [file])
        let compatibility = try compatibility(content: content, capability: .decoderOnly)
        let current = ModelAssetIntegrityManifest(
            repo: "org/model",
            revision: "revision",
            targetFolder: "model-a",
            createdAtUTC: "2026-07-17T00:00:00Z",
            files: [.init(path: "codec/shared.bin", size: file.byteCount, sha256: file.sha256)],
            sharedComponentContentIdentity: content,
            sharedComponentCompatibilityIdentity: compatibility
        )
        XCTAssertEqual(
            try JSONDecoder().decode(
                ModelAssetIntegrityManifest.self,
                from: JSONEncoder().encode(current)
            ),
            current
        )
    }

    @concurrent func testConcurrentPublishersConvergeOnOneVerifiedBlob() async throws {
        let root = try temporaryDirectory("concurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let bytes = Data(repeating: 0x5a, count: 32_768)
        try write(bytes, to: source.appendingPathComponent("codec/shared.bin"))
        let file = try SharedComponentFileIdentity.verify(
            relativePath: "codec/shared.bin",
            fileURL: source.appendingPathComponent("codec/shared.bin")
        )
        let content = try SharedComponentContentIdentity(files: [file])
        let models = root.appendingPathComponent("models", isDirectory: true)

        let results = try await withThrowingTaskGroup(of: SharedComponentPublicationResult.self) { @concurrent group in
            for _ in 0..<8 {
                group.addTask { @concurrent in
                    try SharedModelComponentStore(modelsRoot: models).publish(content: content, from: source)
                }
            }
            var results: [SharedComponentPublicationResult] = []
            for try await result in group { results.append(result) }
            return results
        }

        XCTAssertEqual(results.count, 8)
        XCTAssertEqual(results.flatMap(\.publishedDigests).count, 1)
        XCTAssertEqual(results.flatMap(\.reusedDigests).count, 7)
        let blob = try SharedModelComponentStore(modelsRoot: models).blobURL(for: file.sha256)
        XCTAssertEqual(try Data(contentsOf: blob), bytes)
    }

    @concurrent func testActorCoordinatorUsesSameStoreContract() async throws {
        let root = try temporaryDirectory("actor")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source", isDirectory: true)
        let bytes = Data("actor-safe".utf8)
        try write(bytes, to: source.appendingPathComponent("component.bin"))
        let file = try SharedComponentFileIdentity.verify(
            relativePath: "component.bin",
            fileURL: source.appendingPathComponent("component.bin")
        )
        let content = try SharedComponentContentIdentity(files: [file])
        let coordinator = SharedModelComponentStoreCoordinator(
            modelsRoot: root.appendingPathComponent("models", isDirectory: true)
        )

        let result = try await coordinator.publish(content: content, from: source)
        XCTAssertEqual(result.publishedDigests, [file.sha256])
        let liveness = try await coordinator.liveness()
        XCTAssertEqual(liveness.liveBlobDigests, [])
    }

    /// PA-22 / CORE-07: deleting a model reclaims the shared blobs no installed manifest still
    /// lists, and sweeps `trash/` and `staging/` entries interrupted operations left behind.
    func testDeleteReclaimsUnreferencedComponentsAndSweepsLeftovers() throws {
        let fixture = try migratedFixture(label: "reclaim")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let blob = try store.blobURL(for: fixture.file.sha256)
        let interruptedDelete = store.storeRoot.appendingPathComponent("trash/model-interrupted", isDirectory: true)
        let interruptedPublish = store.storeRoot.appendingPathComponent("staging/interrupted", isDirectory: true)
        try write(Data("tombstoned".utf8), to: interruptedDelete.appendingPathComponent("weights.bin"))
        try write(Data("partial".utf8), to: interruptedPublish.appendingPathComponent("blob.bin"))

        try store.deleteModel(modelFolder: fixture.model.lastPathComponent, componentGracePeriod: 0)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.model.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: interruptedDelete.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: interruptedPublish.path))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(
                atPath: store.storeRoot.appendingPathComponent("trash", isDirectory: true).path
            ),
            []
        )
    }

    /// PA-22 / CORE-07: unlinking the deleted model's own hard link refreshes its blob's ctime, so
    /// the grace period alone kept every blob a delete freed. With the default grace, the deleted
    /// model's blobs that nothing else links are reclaimed, while an unrelated blob published
    /// moments ago keeps its grace, and the model's cached prepared overlay goes with it.
    func testDeleteWithDefaultGraceReclaimsTheModelsOwnBlobsAndOverlay() throws {
        let fixture = try migratedFixture(label: "own-blobs")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let ownBlob = try store.blobURL(for: fixture.file.sha256)
        let source = fixture.root.appendingPathComponent("fresh-source", isDirectory: true)
        try write(Data("fresh-unrelated".utf8), to: source.appendingPathComponent("fresh.bin"))
        let fresh = try SharedComponentFileIdentity.verify(
            relativePath: "fresh.bin",
            fileURL: source.appendingPathComponent("fresh.bin")
        )
        _ = try store.publish(content: SharedComponentContentIdentity(files: [fresh]), from: source)
        let freshBlob = try store.blobURL(for: fresh.sha256)
        let overlay = PreparedModelOverlay.directory(
            forSourceDirectory: fixture.model,
            hubCacheDirectory: fixture.root.appendingPathComponent("cache/native_mlx", isDirectory: true)
        )
        try FileManager.default.createDirectory(at: overlay, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: overlay.appendingPathComponent("unique.bin").path,
            withDestinationPath: fixture.model.appendingPathComponent("unique.bin").path
        )
        let otherOverlay = overlay.deletingLastPathComponent()
            .appendingPathComponent("model-other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherOverlay, withIntermediateDirectories: true)

        try store.deleteModel(modelFolder: fixture.model.lastPathComponent)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.model.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownBlob.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshBlob.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: overlay.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherOverlay.path))
    }

    /// PA-22 / CORE-07: a delivery plan decides to reuse a stored blob, then downloads the rest.
    /// Meanwhile reclamation (engine start, another model's delete) runs. The downloader's pin, a
    /// hard link in its staging tree, keeps the orphan blob past any grace period, and the install
    /// then consumes the pinned blob. A blob that is already gone cannot be pinned, and the
    /// downloader fetches that file instead of failing the install after the transfer.
    func testDownloadReusePinKeepsPlannedBlobThroughReclaimUntilInstall() throws {
        let root = try temporaryDirectory("reuse-pin")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let filesRoot = root.appendingPathComponent("download-staging/files", isDirectory: true)
        let componentBytes = Data("reused-component".utf8)
        try write(componentBytes, to: source.appendingPathComponent("speech_tokenizer/model.bin"))
        try write(Data("unique-model".utf8), to: filesRoot.appendingPathComponent("model.bin"))
        let component = try SharedComponentFileIdentity.verify(
            relativePath: "speech_tokenizer/model.bin",
            fileURL: source.appendingPathComponent("speech_tokenizer/model.bin")
        )
        let content = try SharedComponentContentIdentity(files: [component])
        let plan = try SharedComponentMigrationPlan(
            modelFolder: "model-a",
            manifest: SharedComponentInstalledModelManifest(
                modelIdentity: "pro_custom:speed",
                contentIdentity: content,
                compatibilityIdentity: compatibility(content: content, capability: .encoderAndDecoder)
            )
        )
        let store = SharedModelComponentStore(modelsRoot: models)
        _ = try store.publish(content: content, from: source)
        let blob = try store.blobURL(for: component.sha256)
        XCTAssertTrue(try store.containsVerified(content), "the plan reuses the stored blob")

        let uniqueFile = HuggingFaceDownloader.RepoFile(path: "model.bin", size: 12, sha256: nil)
        let componentFile = HuggingFaceDownloader.RepoFile(
            path: component.relativePath,
            size: component.byteCount,
            sha256: component.sha256
        )
        let toDownload = try HuggingFaceDownloader.pinReusedSharedComponents(
            downloadFiles: [uniqueFile],
            installedFiles: [uniqueFile, componentFile],
            plan: plan,
            store: store,
            filesRoot: filesRoot
        )
        XCTAssertEqual(toDownload, [uniqueFile], "a pinned blob is not downloaded")
        let pinned = filesRoot.appendingPathComponent(component.relativePath)
        XCTAssertTrue(try sameFile(blob, pinned))

        // Orphan, older than any grace, one store link: only the pin protects it.
        XCTAssertEqual(
            try store.reclaimUnreferencedComponents(gracePeriod: 0).preservedDigests,
            [component.sha256]
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
        // Pinning again (a relaunched download) is idempotent.
        XCTAssertTrue(store.pinStoredComponent(component, at: pinned))

        _ = try store.installStagedModel(plan, stagedModelURL: filesRoot) { _ in }
        let visible = models.appendingPathComponent("model-a", isDirectory: true)
            .appendingPathComponent(component.relativePath)
        XCTAssertTrue(try sameFile(blob, visible))
        XCTAssertEqual(try store.audit(modelFolder: "model-a").state, .healthy)

        // A blob that vanished after planning is downloaded instead of pinned.
        let missing = try identity(path: component.relativePath, bytes: Data("never-published".utf8))
        let otherFilesRoot = root.appendingPathComponent("other-staging/files", isDirectory: true)
        let missingPin = otherFilesRoot.appendingPathComponent(missing.relativePath)
        XCTAssertFalse(store.pinStoredComponent(missing, at: missingPin))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingPin.path))
        let missingContent = try SharedComponentContentIdentity(files: [missing])
        let missingPlan = try SharedComponentMigrationPlan(
            modelFolder: "model-b",
            manifest: SharedComponentInstalledModelManifest(
                modelIdentity: "pro_design:speed",
                contentIdentity: missingContent,
                compatibilityIdentity: compatibility(content: missingContent, capability: .decoderOnly)
            )
        )
        let missingFile = HuggingFaceDownloader.RepoFile(
            path: missing.relativePath,
            size: missing.byteCount,
            sha256: missing.sha256
        )
        XCTAssertEqual(
            try HuggingFaceDownloader.pinReusedSharedComponents(
                downloadFiles: [uniqueFile],
                installedFiles: [uniqueFile, missingFile],
                plan: missingPlan,
                store: store,
                filesRoot: otherFilesRoot
            ),
            [uniqueFile, missingFile]
        )
    }

    /// A publication's `staging/<uuid>/` directory keeps its creation ctime while the blob inside
    /// is still being written or hashed; the sweep judges the entry by its newest child.
    func testStagingSweepJudgesAnEntryByItsNewestChild() throws {
        let root = try temporaryDirectory("staging-newest-child")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharedModelComponentStore(
            modelsRoot: root.appendingPathComponent("models", isDirectory: true)
        )
        let publication = store.storeRoot.appendingPathComponent("staging/in-progress", isDirectory: true)
        let blob = publication.appendingPathComponent("blob")
        try write(Data("partial".utf8), to: blob)
        Thread.sleep(forTimeInterval: 0.8)
        // Writing in place changes the file's ctime but not its directory's.
        let handle = try FileHandle(forWritingTo: blob)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("-more".utf8))
        try handle.close()

        _ = try store.reclaimUnreferencedComponents(gracePeriod: 0.5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: publication.path))

        _ = try store.reclaimUnreferencedComponents(gracePeriod: 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: publication.path))
    }

    /// Automatic reclamation never takes a component an install in flight may still need: a blob
    /// another hard link holds (the install replica) or one published within the grace period.
    /// It also never creates a store that does not exist yet.
    func testAutomaticReclaimProtectsInFlightAndFreshComponents() throws {
        let root = try temporaryDirectory("reclaim-protection")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        try write(Data("published-not-installed".utf8), to: source.appendingPathComponent("component.bin"))
        let file = try SharedComponentFileIdentity.verify(
            relativePath: "component.bin",
            fileURL: source.appendingPathComponent("component.bin")
        )
        let store = SharedModelComponentStore(modelsRoot: models)
        XCTAssertEqual(
            try store.reclaimUnreferencedComponents(gracePeriod: 0),
            SharedComponentPruneResult(removedDigests: [], preservedDigests: [])
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storeRoot.path))

        _ = try store.publish(content: SharedComponentContentIdentity(files: [file]), from: source)
        let blob = try store.blobURL(for: file.sha256)
        XCTAssertEqual(try store.reclaimUnreferencedComponents().preservedDigests, [file.sha256])
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))

        let replica = models.appendingPathComponent(".model-a.component-install.fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: replica, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: blob, to: replica.appendingPathComponent("component.bin"))
        XCTAssertEqual(try store.reclaimUnreferencedComponents(gracePeriod: 0).preservedDigests, [file.sha256])
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))

        try FileManager.default.removeItem(at: replica)
        XCTAssertEqual(try store.reclaimUnreferencedComponents(gracePeriod: 0).removedDigests, [file.sha256])
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path))
    }

    /// A process killed mid-install leaves its working directory beside the model folders, with
    /// a hard link to every shared blob. Reclamation keeps a fresh one (an install may be in
    /// flight) and removes an aged one together with the blob only it was holding.
    func testReclaimSweepsAgedInstallWorkingDirectoriesAndKeepsFreshOnes() throws {
        let root = try temporaryDirectory("abandoned-working-directories")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        try write(Data("linked-by-a-killed-install".utf8), to: source.appendingPathComponent("component.bin"))
        let file = try SharedComponentFileIdentity.verify(
            relativePath: "component.bin",
            fileURL: source.appendingPathComponent("component.bin")
        )
        let store = SharedModelComponentStore(modelsRoot: models)
        _ = try store.publish(content: SharedComponentContentIdentity(files: [file]), from: source)
        let blob = try store.blobURL(for: file.sha256)

        var abandoned: [URL] = []
        for kind in SharedModelComponentStore.WorkingDirectoryKind.allCases {
            let name = SharedModelComponentStore.workingDirectoryName(kind, forModelFolder: "model-a")
            XCTAssertTrue(SharedModelComponentStore.isWorkingDirectoryName(name), name)
            let directory = models.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.linkItem(at: blob, to: directory.appendingPathComponent("component.bin"))
            abandoned.append(directory)
        }
        // Not a name an install produces, so not the store's to remove at any age.
        let foreign = models.appendingPathComponent(".model-a.component-install.fixture", isDirectory: true)
        XCTAssertFalse(SharedModelComponentStore.isWorkingDirectoryName(foreign.lastPathComponent))
        XCTAssertFalse(SharedModelComponentStore.isWorkingDirectoryName(".component-install.\(UUID().uuidString)"))
        XCTAssertFalse(SharedModelComponentStore.isWorkingDirectoryName("model-a.installing.\(UUID().uuidString)"))
        try write(Data("kept".utf8), to: foreign.appendingPathComponent("note.txt"))

        // Fresh: nothing is swept and the links protect the blob.
        XCTAssertEqual(try store.reclaimUnreferencedComponents().preservedDigests, [file.sha256])
        for directory in abandoned {
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))

        // Aged: the working directories go, and the blob they held goes in the same pass.
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(try store.reclaimUnreferencedComponents(gracePeriod: 0.5).removedDigests, [file.sha256])
        for directory in abandoned {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
        let trash = store.storeRoot.appendingPathComponent("trash", isDirectory: true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: trash.path), [])
    }

    /// RB-09: releasing RF-59 `pins/model-update/` hard links immediately reclaims the orphaned
    /// shared blobs they held (even inside the ordinary 15-minute grace window), while leaving
    /// unrelated recent blobs protected by the grace period.
    func testReleaseUpdatePinsImmediatelyReclaimsUnreferencedSharedBlobs() throws {
        let fixture = try migratedFixture(label: "rb09-pin-release")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let pinnedBlob = try store.blobURL(for: fixture.file.sha256)

        // Publish an unrelated fresh blob that must stay protected by the grace period.
        let unrelatedSource = fixture.root.appendingPathComponent("unrelated", isDirectory: true)
        try write(Data("unrelated-fresh-blob".utf8), to: unrelatedSource.appendingPathComponent("fresh.bin"))
        let unrelated = try SharedComponentFileIdentity.verify(
            relativePath: "fresh.bin",
            fileURL: unrelatedSource.appendingPathComponent("fresh.bin")
        )
        _ = try store.publish(content: SharedComponentContentIdentity(files: [unrelated]), from: unrelatedSource)
        let unrelatedBlob = try store.blobURL(for: unrelated.sha256)

        // Pin the retired folder's shared component, then delete the retired folder (simulating
        // Make Room on a low-space iPhone). The blob stays alive via the update pin alone.
        XCTAssertEqual(store.pinSharedComponents(ofModelFolders: [fixture.model.lastPathComponent]), 1)
        try store.deleteModel(modelFolder: fixture.model.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinnedBlob.path), "update pin keeps blob alive")

        // User cancels/fails: releasing update pins immediately frees the 682 MB blob while
        // preserving unrelated fresh blobs.
        let released = store.releaseUpdatePins()
        XCTAssertEqual(released, [fixture.file.sha256])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinnedBlob.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedBlob.path))
    }

    /// RB-09: fallback age sweep inside `reclaimUnreferencedComponents` removes abandoned
    /// `pins/model-update/` hard links and their orphaned blobs once past `updatePinGracePeriod`,
    /// while preserving young update pins of an active update.
    func testReclaimUnreferencedComponentsSweepsAbandonedUpdatePinsPastGracePeriod() throws {
        let fixture = try migratedFixture(label: "rb09-pin-age-sweep")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let pinnedBlob = try store.blobURL(for: fixture.file.sha256)

        XCTAssertEqual(store.pinSharedComponents(ofModelFolders: [fixture.model.lastPathComponent]), 1)
        try store.deleteModel(modelFolder: fixture.model.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinnedBlob.path))

        // Young update pin stays protected even if regular gracePeriod is 0.
        let kept = try store.reclaimUnreferencedComponents(gracePeriod: 0, updatePinGracePeriod: 3_600)
        XCTAssertEqual(kept.preservedDigests, [fixture.file.sha256])
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinnedBlob.path))

        // Past updatePinGracePeriod, the abandoned pin directory and its orphaned blob are swept.
        let swept = try store.reclaimUnreferencedComponents(gracePeriod: 3_600, updatePinGracePeriod: 0)
        XCTAssertEqual(swept.removedDigests, [fixture.file.sha256])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinnedBlob.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.updatePinsRoot.path))
    }

    /// RB-07: multi-folder retired reclamation stops before taking another publication lock when
    /// the background-time expiration flag turns true.
    func testReclaimRetiredFoldersStopsWhenExpirationFlagFires() throws {
        let root = try temporaryDirectory("rb07-expiration-stop")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let first = models.appendingPathComponent("retired-a", isDirectory: true)
        let second = models.appendingPathComponent("retired-b", isDirectory: true)
        try write(Data("a".utf8), to: first.appendingPathComponent("model.safetensors"))
        try write(Data("b".utf8), to: second.appendingPathComponent("model.safetensors"))

        let flag = StorageBackgroundExpirationFlag()
        let store = SharedModelComponentStore(modelsRoot: models)
        let alreadyExpired = StorageBackgroundExpirationFlag()
        alreadyExpired.markExpired()
        let skipped = store.reclaimRetiredFolders(["retired-a", "retired-b"], shouldStop: { alreadyExpired.isExpired })
        XCTAssertEqual(skipped.removed, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))

        // Expire after the first check allows folder 1 so folder 2 is left untouched.
        let checkCount = OSAllocatedUnfairLock(initialState: 0)
        let partial = store.reclaimRetiredFolders(["retired-a", "retired-b"], shouldStop: {
            let count = checkCount.withLock { value -> Int in
                value += 1
                return value
            }
            if count >= 2 { flag.markExpired() }
            return flag.isExpired
        })
        XCTAssertEqual(partial.removed, ["retired-a"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    /// RB-07: if background time expires during `deleteModel`'s tombstone unlink, the immediate
    /// post-tombstone `reclaimUnreferencedComponents` pass (which would take a second publication
    /// lock) is skipped instead of risking `0xDEAD10CC`.
    func testDeleteModelSkipsImmediateReclamationWhenShouldStopTurnsTrue() throws {
        let fixture = try migratedFixture(label: "rb07-delete-stop")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let blob = try store.blobURL(for: fixture.file.sha256)

        try store.deleteModel(
            modelFolder: fixture.model.lastPathComponent,
            reclamation: .immediate,
            shouldStop: { true }
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.model.path))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: blob.path),
            "expired deleteModel must skip post-tombstone immediate reclamation lock"
        )
    }

    /// RB-09: background pin release unlinks `pins/model-update/` synchronously (keeping ordering
    /// atomic with `@MainActor` checks on macOS) and reclaims orphaned blobs asynchronously off-actor.
    func testReleaseUpdatePinsBackgroundScheduleUnlinksPinsAndReclaimsOffActor() async throws {
        let fixture = try migratedFixture(label: "rb09-pin-release-bg")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = fixture.store
        let pinnedBlob = try store.blobURL(for: fixture.file.sha256)

        XCTAssertEqual(store.pinSharedComponents(ofModelFolders: [fixture.model.lastPathComponent]), 1)
        try store.deleteModel(modelFolder: fixture.model.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinnedBlob.path))

        let released = store.releaseUpdatePins(reclaimUnreferenced: true, reclamation: .background)
        XCTAssertEqual(released, [fixture.file.sha256])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.updatePinsRoot.path))

        let deadline = ContinuousClock.now + .seconds(5)
        while FileManager.default.fileExists(atPath: pinnedBlob.path), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: pinnedBlob.path),
            "background pin reclamation must free orphaned shared blob asynchronously"
        )
    }

    /// RF-69 (E-03): `installStagedModel(..., allowedRelativePaths:)` installs only the
    /// exact allowed files (plus verified shared blobs and manifests), leaving stray files,
    /// stray directories, and stray symlinks out of the installed model directory.
    func testInstallStagedModelFiltersStrayFilesDirectoriesAndSymlinksWhenAllowedPathsProvided() throws {
        let root = try temporaryDirectory("rf69-e03-allowed-paths")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let stage = root.appendingPathComponent("staging", isDirectory: true)
        let sharedBytes = Data("shared-e03".utf8)
        try write(sharedBytes, to: stage.appendingPathComponent("codec/shared.bin"))
        try write(Data("unique".utf8), to: stage.appendingPathComponent("unique.bin"))
        try write(Data("meta".utf8), to: stage.appendingPathComponent("nested/meta.json"))
        try write(Data("stray".utf8), to: stage.appendingPathComponent("stray-old.bin"))
        try write(Data("junk".utf8), to: stage.appendingPathComponent("stale_dir/junk.txt"))
        try FileManager.default.createSymbolicLink(
            at: stage.appendingPathComponent("stray-link"),
            withDestinationURL: URL(fileURLWithPath: "/etc/hosts")
        )

        let sharedFile = try identity(path: "codec/shared.bin", bytes: sharedBytes)
        let content = try SharedComponentContentIdentity(files: [sharedFile])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "identity-e03",
            contentIdentity: content,
            compatibilityIdentity: compatibility(content: content, capability: .decoderOnly)
        )
        let plan = try SharedComponentMigrationPlan(modelFolder: "model-e03", manifest: manifest)
        let store = SharedModelComponentStore(modelsRoot: models)

        // Unsafe allowedRelativePaths fail closed before installing anything.
        XCTAssertThrowsError(
            try store.installStagedModel(
                plan,
                stagedModelURL: stage,
                allowedRelativePaths: ["../escape"]
            ) { _ in }
        ) { error in
            XCTAssertEqual(error as? SharedModelComponentStoreError, .invalidRelativePath)
        }

        let allowed: Set<String> = ["unique.bin", "nested/meta.json", "codec/shared.bin"]
        _ = try store.installStagedModel(
            plan,
            stagedModelURL: stage,
            allowedRelativePaths: allowed
        ) { candidate in
            XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("unique.bin").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("nested/meta.json").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("codec/shared.bin").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("stray-old.bin").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("stale_dir").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.appendingPathComponent("stray-link").path))
        }

        let installed = models.appendingPathComponent("model-e03", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.appendingPathComponent("unique.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.appendingPathComponent("nested/meta.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.appendingPathComponent("codec/shared.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.appendingPathComponent("stray-old.bin").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.appendingPathComponent("stale_dir").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.appendingPathComponent("stray-link").path))

        // An intra-root symlink placed directly at an allowed relative path must fail closed.
        let symlinkStage = root.appendingPathComponent("stage-symlink-allowed", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkStage, withIntermediateDirectories: true)
        try Data("target".utf8).write(to: symlinkStage.appendingPathComponent("real.bin"))
        try FileManager.default.createSymbolicLink(
            at: symlinkStage.appendingPathComponent("unique.bin"),
            withDestinationURL: symlinkStage.appendingPathComponent("real.bin")
        )
        try FileManager.default.createDirectory(
            at: symlinkStage.appendingPathComponent("codec", isDirectory: true),
            withIntermediateDirectories: true
        )
        try write(sharedBytes, to: symlinkStage.appendingPathComponent("codec/shared.bin"))
        XCTAssertThrowsError(
            try store.installStagedModel(
                try SharedComponentMigrationPlan(modelFolder: "model-e03-link", manifest: manifest),
                stagedModelURL: symlinkStage,
                allowedRelativePaths: ["unique.bin", "codec/shared.bin"]
            ) { _ in }
        ) { error in
            XCTAssertEqual(error as? SharedModelComponentStoreError, .nonRegularFile(relativePath: "unique.bin"))
        }
    }

    /// RF-69: `withPublicationLock` retries `flock(LOCK_EX)` while interrupted by `EINTR`
    /// and throws `lockFailed` on any non-`EINTR` error.
    func testAcquireFlockRetryingEINTRRetriesInterruptedAndFailsOnOtherErrors() throws {
        var attempts = 0
        try SharedModelComponentStore.acquireFlockRetryingEINTR {
            attempts += 1
            return attempts < 3 ? (-1, EINTR) : (0, 0)
        }
        XCTAssertEqual(attempts, 3)

        var failingAttempts = 0
        XCTAssertThrowsError(
            try SharedModelComponentStore.acquireFlockRetryingEINTR {
                failingAttempts += 1
                return failingAttempts == 1 ? (-1, EINTR) : (-1, EBADF)
            }
        ) { error in
            XCTAssertEqual(error as? SharedModelComponentStoreError, .lockFailed(code: EBADF))
        }
        XCTAssertEqual(failingAttempts, 2)
    }

    /// PA-22 / CORE-08: a model loaded by an earlier build carries the engine's overlay of
    /// absolute symlinks inside its folder. Migration and repair used to fail on it and fall back
    /// to a full re-download; they now drop the rebuildable overlay and succeed.
    func testMigrationAndRepairSucceedWithLegacyPreparedOverlayPresent() throws {
        let root = try temporaryDirectory("legacy-overlay")
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        let model = models.appendingPathComponent("model-legacy", isDirectory: true)
        let bytes = Data("shared-legacy".utf8)
        try write(bytes, to: model.appendingPathComponent("codec/shared.bin"))
        try write(Data("unique".utf8), to: model.appendingPathComponent("unique.bin"))
        try addLegacyOverlay(to: model)
        let file = try identity(path: "codec/shared.bin", bytes: bytes)
        let content = try SharedComponentContentIdentity(files: [file])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "identity-legacy",
            contentIdentity: content,
            compatibilityIdentity: compatibility(content: content, capability: .decoderOnly)
        )
        let store = SharedModelComponentStore(modelsRoot: models)
        let validate: @Sendable (URL) throws -> Void = { installed in
            guard FileManager.default.fileExists(atPath: installed.appendingPathComponent("unique.bin").path) else {
                throw ProbeError.failed
            }
        }

        _ = try store.migrate(
            SharedComponentMigrationPlan(modelFolder: model.lastPathComponent, manifest: manifest),
            validateInstalledModel: validate
        )
        XCTAssertEqual(try store.audit(modelFolder: model.lastPathComponent).state, .healthy)
        XCTAssertEqual(try Data(contentsOf: model.appendingPathComponent("unique.bin")), Data("unique".utf8))
        XCTAssertFalse(hasLegacyOverlayEntries(in: model))

        try addLegacyOverlay(to: model)
        try FileManager.default.removeItem(at: model.appendingPathComponent(file.relativePath))
        XCTAssertEqual(try store.audit(modelFolder: model.lastPathComponent).state, .repairable)
        _ = try store.repair(modelFolder: model.lastPathComponent, validateInstalledModel: validate)
        XCTAssertEqual(try store.audit(modelFolder: model.lastPathComponent).state, .healthy)
        XCTAssertFalse(hasLegacyOverlayEntries(in: model))

        // Idempotent: nothing left to remove is not an error.
        PreparedModelOverlay.removeLegacyOverlay(in: model)
        XCTAssertEqual(try store.audit(modelFolder: model.lastPathComponent).state, .healthy)
    }

    func testPreparedModelOverlayLivesUnderTheRuntimeCache() {
        let source = URL(fileURLWithPath: "/fixture/models/Qwen3-TTS-Fixture", isDirectory: true)
        let hubCache = URL(fileURLWithPath: "/fixture/cache/native_mlx", isDirectory: true)
        let overlay = PreparedModelOverlay.directory(forSourceDirectory: source, hubCacheDirectory: hubCache)
        XCTAssertEqual(overlay.path, "/fixture/cache/native_mlx/prepared_models/Qwen3-TTS-Fixture")
        XCTAssertFalse(overlay.path.hasPrefix(source.path + "/"))
    }

    /// The overlay layout builds before PA-22 wrote: absolute symlinks to the model's files,
    /// plus an interrupted rebuild next to it.
    private func addLegacyOverlay(to model: URL) throws {
        for directoryName in [
            PreparedModelOverlay.legacyDirectoryName,
            "\(PreparedModelOverlay.legacyDirectoryName).tmp.fixture",
        ] {
            let overlay = model.appendingPathComponent(directoryName, isDirectory: true)
            try FileManager.default.createDirectory(
                at: overlay.appendingPathComponent("codec", isDirectory: true),
                withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(
                atPath: overlay.appendingPathComponent("unique.bin").path,
                withDestinationPath: model.appendingPathComponent("unique.bin").path
            )
            try FileManager.default.createSymbolicLink(
                atPath: overlay.appendingPathComponent("codec/shared.bin").path,
                withDestinationPath: model.appendingPathComponent("codec/shared.bin").path
            )
        }
    }

    private func hasLegacyOverlayEntries(in model: URL) -> Bool {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: model.path)) ?? []
        return entries.contains { $0.hasPrefix(PreparedModelOverlay.legacyDirectoryName) }
    }

    private struct MigratedFixture {
        let root: URL
        let model: URL
        let store: SharedModelComponentStore
        let file: SharedComponentFileIdentity
    }

    private func migratedFixture(label: String, bytes supplied: Data? = nil) throws -> MigratedFixture {
        let root = try temporaryDirectory(label)
        let models = root.appendingPathComponent("models", isDirectory: true)
        let model = models.appendingPathComponent("model-\(label)", isDirectory: true)
        let bytes = supplied ?? Data("shared-\(label)".utf8)
        try write(bytes, to: model.appendingPathComponent("codec/shared.bin"))
        try write(Data("unique".utf8), to: model.appendingPathComponent("unique.bin"))
        let file = try identity(path: "codec/shared.bin", bytes: bytes)
        let content = try SharedComponentContentIdentity(files: [file])
        let manifest = try SharedComponentInstalledModelManifest(
            modelIdentity: "identity-\(label)",
            contentIdentity: content,
            compatibilityIdentity: compatibility(content: content, capability: .decoderOnly)
        )
        let store = SharedModelComponentStore(modelsRoot: models)
        _ = try store.migrate(
            SharedComponentMigrationPlan(modelFolder: model.lastPathComponent, manifest: manifest)
        ) { installed in
            guard FileManager.default.fileExists(atPath: installed.appendingPathComponent("unique.bin").path) else {
                throw ProbeError.failed
            }
        }
        return MigratedFixture(root: root, model: model, store: store, file: file)
    }

    private func compatibility(
        content: SharedComponentContentIdentity,
        capability: SharedComponentEncoderCapability
    ) throws -> SharedComponentCompatibilityIdentity {
        try SharedComponentCompatibilityIdentity(
            contentDigest: content.digest,
            componentSchemaVersion: 1,
            loaderABI: "qwen3-loader-v1",
            runtimeProfileSignature: "qwen3-runtime-v1",
            encoderCapability: capability
        )
    }

    private func identity(path: String, bytes: Data) throws -> SharedComponentFileIdentity {
        let digest = SHA256.hash(data: bytes).map { unsafe String(format: "%02x", $0) }.joined()
        return try SharedComponentFileIdentity(
            relativePath: path,
            byteCount: Int64(bytes.count),
            sha256: digest
        )
    }

    private func temporaryDirectory(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-component-store-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }

    private func sameFile(_ first: URL, _ second: URL) throws -> Bool {
        let lhs = try FileManager.default.attributesOfItem(atPath: first.path)
        let rhs = try FileManager.default.attributesOfItem(atPath: second.path)
        return (lhs[.systemNumber] as? NSNumber)?.uint64Value == (rhs[.systemNumber] as? NSNumber)?.uint64Value
            && (lhs[.systemFileNumber] as? NSNumber)?.uint64Value == (rhs[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}
