import CryptoKit
import Foundation
internal import Hub
internal import Tokenizers
internal import VocelloMetal4Core
import VocelloQwen3Core

/// Adapts `swift-transformers`'s `PreTrainedTokenizer` to `VocelloMetal4Core`'s
/// dependency-free `Metal4TextTokenizer` protocol.
struct Metal4TokenizersAdapter: Metal4TextTokenizer {
    private let tokenizer: any Tokenizer

    init(tokenizer: any Tokenizer) {
        self.tokenizer = tokenizer
    }

    func encode(text: String) -> [Int] {
        tokenizer.encode(text: text)
    }
}

/// Loads a Qwen3 BPE tokenizer from a verified `PowerBeef02/*-hybrid-attn` model
/// directory without ever writing into the model directory itself (preserving
/// `vocello models verify` integrity receipts).
///
/// Shipping Qwen3 checkpoints carry `vocab.json`, `merges.txt`, and
/// `tokenizer_config.json` without a prebuilt `tokenizer.json`. This loader
/// synthesizes the fast `tokenizer.json` once into `cacheDirectory/metal4_tokenizers/`
/// keyed by the format version and every input, including any prebuilt file.
/// Only a prebuilt matching the old materializer exactly can be superseded.
enum Metal4TokenizerLoader {
    private static let synthesisVersion = 2

    @concurrent static func load(
        fromModelDirectory modelDirectory: URL,
        cacheDirectory: URL
    ) async throws -> any Metal4TextTokenizer {
        let tokenizerConfigURL = modelDirectory.appendingPathComponent("tokenizer_config.json")
        guard FileManager.default.fileExists(atPath: tokenizerConfigURL.path) else {
            throw MLXTTSEngineError.modelUnavailable(
                "Missing tokenizer_config.json in model directory."
            )
        }

        let hub = HubApi.shared
        let tokenizerConfig = try hub.configuration(fileURL: tokenizerConfigURL)
        func open(_ url: URL) throws -> Metal4TokenizersAdapter {
            let data = try hub.configuration(fileURL: url)
            // Upstream BPE indexes both fields of each merge without a
            // bounds check. Accept its legacy and tokenizer 0.20+ forms.
            guard let merges = data.model.merges.array(), merges.allSatisfy({ row in
                if let line: String = row.get() {
                    let fields = line.unicodeScalars.split(separator: " ", omittingEmptySubsequences: false)
                    return fields.count == 2 && !fields[0].isEmpty && !fields[1].isEmpty
                }
                guard let fields: [String] = row.get() else { return false }
                return fields.count == 2 && !fields[0].isEmpty && !fields[1].isEmpty
            }) else {
                throw MLXTTSEngineError.modelUnavailable("The Qwen tokenizer has an invalid merge table.")
            }
            return try Metal4TokenizersAdapter(tokenizer: PreTrainedTokenizer(
                tokenizerConfig: tokenizerConfig, tokenizerData: swiftTokenizerData(data), strict: true
            ))
        }

        let derived = try resolveTokenizerJSON(
            in: modelDirectory, tokenizerConfigURL: tokenizerConfigURL, cacheDirectory: cacheDirectory
        )
        do {
            return try open(derived.url)
        } catch where derived.wasHit {
            // Only retry a derived hit. Errors in the source model are never
            // repaired in place, and a failed fresh build cannot loop.
            try Task.checkCancellation()
            let replacement = try resolveTokenizerJSON(
                in: modelDirectory, tokenizerConfigURL: tokenizerConfigURL, cacheDirectory: cacheDirectory,
                forceRebuild: true
            )
            do {
                return try open(replacement.url)
            } catch {
                throw MLXTTSEngineError.modelUnavailable("The regenerated Qwen tokenizer could not be opened.")
            }
        }
    }

    // Swift matches a CRLF pair as a single Character. The reference Qwen
    // split treats both scalars as line endings. Spell out that alternative
    // for the known recipe so a number sign and its CRLF can merge. Only the
    // in-memory split changes, leaving model and cache bytes portable.
    private static func swiftTokenizerData(_ data: Config) -> Config {
        guard var root = data.dictionary(),
              var sequence = root["pre_tokenizer"]?.dictionary(),
              sequence["type"]?.string() == "Sequence",
              var steps = sequence["pretokenizers"]?.array(),
              var split = steps.first?.dictionary(), split["type"]?.string() == "Split",
              var pattern = split["pattern"]?.dictionary(), pattern.count == 1,
              let regex = pattern["Regex"]?.string(), regex == VocelloQwen3Runtime.qwenSplitRegex
        else { return data }
        pattern["Regex"] = Config(regex.replacingOccurrences(
            of: #"[\r\n]"#, with: #"(?:\r\n|\r|\n)"#, options: .literal
        ))
        split["pattern"] = Config(pattern)
        steps[0] = Config(split)
        sequence["pretokenizers"] = Config(steps)
        root["pre_tokenizer"] = Config(sequence)
        return Config(root)
    }

    private static func resolveTokenizerJSON(
        in modelDirectory: URL,
        tokenizerConfigURL: URL,
        cacheDirectory: URL,
        forceRebuild: Bool = false
    ) throws -> (url: URL, wasHit: Bool) {
        let vocabURL = modelDirectory.appendingPathComponent("vocab.json")
        let mergesURL = modelDirectory.appendingPathComponent("merges.txt")
        let fm = FileManager.default
        let direct = modelDirectory.appendingPathComponent("tokenizer.json")
        let hasPrebuilt = fm.fileExists(atPath: direct.path)
        guard fm.fileExists(atPath: vocabURL.path),
              fm.fileExists(atPath: mergesURL.path) else {
            if hasPrebuilt { return (direct, false) }
            throw MLXTTSEngineError.modelUnavailable(
                "Model directory is missing tokenizer.json and vocab.json/merges.txt."
            )
        }

        let configData = try Data(contentsOf: tokenizerConfigURL)
        let prebuilt = hasPrebuilt ? try Data(contentsOf: direct) : nil
        let vocabData: Data
        let mergesData: Data
        do {
            vocabData = try Data(contentsOf: vocabURL)
            mergesData = try Data(contentsOf: mergesURL)
        } catch where hasPrebuilt {
            return (direct, false)
        }

        var hasher = SHA256()
        hasher.update(data: Data("vocello-qwen-bpe-v\(synthesisVersion)".utf8))
        for input in [configData, vocabData, mergesData, prebuilt].compactMap({ $0 }) {
            hasher.update(data: Data("\(input.count):".utf8))
            hasher.update(data: input)
        }
        let digestHex = hexString(for: hasher.finalize())

        let cacheRoot = cacheDirectory.appendingPathComponent("metal4_tokenizers", isDirectory: true)
        let stem = "v\(synthesisVersion)-\(digestHex)"
        let cachedURL = cacheRoot.appendingPathComponent("\(stem).json")
        let checksumURL = cacheRoot.appendingPathComponent("\(stem).sha256")
        // Treat an interrupted pair of atomic writes as a miss. Never hand
        // unverified derived contents to a tokenizer that assumes valid BPE.
        if !forceRebuild,
           let checksum = try? Data(contentsOf: checksumURL),
           let bytes = try? Data(contentsOf: cachedURL, options: .mappedIfSafe),
           checksum == Data(SHA256.hash(data: bytes)) {
            return (cachedURL, true)
        }

        let encoded: Data
        do {
            guard let json = try VocelloQwen3Runtime.tokenizerJSONIfNeeded(
                vocabulary: vocabData, merges: mergesData, configuration: configData, prebuilt: prebuilt
            ) else { return (direct, false) }
            encoded = json
        } catch where hasPrebuilt {
            // Direct files do not need valid sidecars and must still pass
            // open(). Once a legacy recipe is recognized, cache failures
            // must propagate instead of silently returning obsolete tokens.
            return (direct, false)
        }
        try Task.checkCancellation()
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try encoded.write(to: cachedURL, options: .atomic)
        try Data(SHA256.hash(data: encoded)).write(to: checksumURL, options: .atomic)
        return (cachedURL, false)
    }

    private static func hexString(for digest: SHA256.Digest) -> String {
        let hexChars: [Character] = [
            "0", "1", "2", "3", "4", "5", "6", "7",
            "8", "9", "a", "b", "c", "d", "e", "f",
        ]
        var result = ""
        result.reserveCapacity(64)
        for byte in digest {
            result.append(hexChars[Int(byte >> 4)])
            result.append(hexChars[Int(byte & 0x0F)])
        }
        return result
    }
}
