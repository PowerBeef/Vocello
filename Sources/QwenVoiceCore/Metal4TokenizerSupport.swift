import CryptoKit
import Foundation
internal import Hub
internal import Tokenizers
internal import VocelloMetal4Core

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
/// keyed by the format version and the SHA-256 digest of those three files.
enum Metal4TokenizerLoader {
    private static let synthesisVersion = 1
    private static let qwenSplitRegex =
        "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"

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
                tokenizerConfig: tokenizerConfig, tokenizerData: data, strict: true
            ))
        }

        let direct = modelDirectory.appendingPathComponent("tokenizer.json")
        if FileManager.default.fileExists(atPath: direct.path) {
            return try open(direct)
        }
        let derived = try ensureSynthesizedTokenizerJSON(
            in: modelDirectory, tokenizerConfigURL: tokenizerConfigURL, cacheDirectory: cacheDirectory
        )
        do {
            return try open(derived.url)
        } catch where derived.wasHit {
            // Only retry a derived hit. Errors in the source model are never
            // repaired in place, and a failed fresh build cannot loop.
            try Task.checkCancellation()
            let replacement = try ensureSynthesizedTokenizerJSON(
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

    private static func ensureSynthesizedTokenizerJSON(
        in modelDirectory: URL,
        tokenizerConfigURL: URL,
        cacheDirectory: URL,
        forceRebuild: Bool = false
    ) throws -> (url: URL, wasHit: Bool) {
        let vocabURL = modelDirectory.appendingPathComponent("vocab.json")
        let mergesURL = modelDirectory.appendingPathComponent("merges.txt")
        let fm = FileManager.default
        guard fm.fileExists(atPath: vocabURL.path),
              fm.fileExists(atPath: mergesURL.path) else {
            throw MLXTTSEngineError.modelUnavailable(
                "Model directory is missing tokenizer.json and vocab.json/merges.txt."
            )
        }

        let configData = try Data(contentsOf: tokenizerConfigURL)
        let vocabData = try Data(contentsOf: vocabURL)
        let mergesData = try Data(contentsOf: mergesURL)

        var hasher = SHA256()
        hasher.update(data: Data("vocello-qwen-bpe-v\(synthesisVersion)".utf8))
        for input in [configData, vocabData, mergesData] {
            hasher.update(data: Data("\(input.count):".utf8))
            hasher.update(data: input)
        }
        let digestHex = hexString(for: hasher.finalize())

        let cacheRoot = cacheDirectory.appendingPathComponent("metal4_tokenizers", isDirectory: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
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

        guard let vocabDict = try JSONSerialization.jsonObject(with: vocabData) as? [String: Int] else {
            throw MLXTTSEngineError.modelUnavailable("Invalid vocab.json format in model directory.")
        }
        guard let mergesText = String(data: mergesData, encoding: .utf8) else {
            throw MLXTTSEngineError.modelUnavailable("Invalid UTF-8 merges.txt in model directory.")
        }
        let mergeLines = mergesText
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        var addedTokens: [[String: Any]] = []
        if let cfgDict = try JSONSerialization.jsonObject(with: configData) as? [String: Any],
           let decoder = cfgDict["added_tokens_decoder"] as? [String: [String: Any]] {
            for (idStr, info) in decoder {
                guard let tokenID = Int(idStr),
                      let content = info["content"] as? String else { continue }
                addedTokens.append([
                    "id": tokenID,
                    "content": content,
                    "single_word": info["single_word"] as? Bool ?? false,
                    "lstrip": info["lstrip"] as? Bool ?? false,
                    "rstrip": info["rstrip"] as? Bool ?? false,
                    "normalized": info["normalized"] as? Bool ?? false,
                    "special": info["special"] as? Bool ?? true,
                ])
            }
            addedTokens.sort { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) }
        }

        let tokenizerJSON: [String: Any] = [
            "version": "1.0",
            "truncation": NSNull(),
            "padding": NSNull(),
            "added_tokens": addedTokens,
            "normalizer": NSNull(),
            "pre_tokenizer": [
                "type": "Sequence",
                "pretokenizers": [
                    [
                        "type": "Split",
                        "pattern": ["Regex": qwenSplitRegex],
                        "behavior": "Isolated",
                        "invert": false,
                    ] as [String: Any],
                    [
                        "type": "ByteLevel",
                        "add_prefix_space": false,
                        "trim_offsets": true,
                        "use_regex": false,
                    ] as [String: Any],
                ] as [[String: Any]],
            ] as [String: Any],
            "post_processor": NSNull(),
            "decoder": [
                "type": "ByteLevel",
                "add_prefix_space": true,
                "trim_offsets": true,
                "use_regex": true,
            ] as [String: Any],
            "model": [
                "type": "BPE",
                "dropout": NSNull(),
                "unk_token": NSNull(),
                "continuing_subword_prefix": "",
                "end_of_word_suffix": "",
                "fuse_unk": false,
                "byte_fallback": false,
                "ignore_merges": false,
                "vocab": vocabDict,
                "merges": mergeLines,
            ] as [String: Any],
        ]

        let encoded = try JSONSerialization.data(withJSONObject: tokenizerJSON, options: [.sortedKeys])
        try Task.checkCancellation()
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
