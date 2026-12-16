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
    /// Only an adjacent live model transition may lend a verified tokenizer.
    /// This keeps the existing actor ownership and adds no global cache.
    struct Loaded: Metal4TextTokenizer {
        fileprivate let adapter: Metal4TokenizersAdapter
        fileprivate let verified: Identity?
        let reused: Bool

        func encode(text: String) -> [Int] { adapter.encode(text: text) }
    }

    fileprivate struct Identity: Equatable, Sendable {
        let source: String
        let encoded: Data
    }

    private static let synthesisVersion = 1
    private static let qwenSplitRegex =
        "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"

    /// A legacy merge uses exactly one ASCII space between nonempty fields.
    /// U+0020 cannot occur inside another scalar's UTF-8 representation.
    static func validLegacyMerge(_ line: String) -> Bool {
        var separated = false
        var hasContent = false
        for byte in line.utf8 {
            if byte == 0x20 {
                guard hasContent, !separated else { return false }
                separated = true
                hasContent = false
            } else {
                hasContent = true
            }
        }
        return separated && hasContent
    }

    @concurrent static func load(
        fromModelDirectory modelDirectory: URL,
        cacheDirectory: URL,
        reusing previous: Loaded? = nil
    ) async throws -> Loaded {
        try Task.checkCancellation()
        let tokenizerConfigURL = modelDirectory.appendingPathComponent("tokenizer_config.json")
        guard FileManager.default.fileExists(atPath: tokenizerConfigURL.path) else {
            throw MLXTTSEngineError.modelUnavailable(
                "Missing tokenizer_config.json in model directory."
            )
        }

        func open(_ url: URL, config: URL) throws -> Metal4TokenizersAdapter {
            try autoreleasepool { try parse(url, config: config) }
        }

        func parse(_ url: URL, config: URL) throws -> Metal4TokenizersAdapter {
            let hub = HubApi.shared
            let tokenizerConfig = try hub.configuration(fileURL: config)
            let data = try hub.configuration(fileURL: url)
            // Upstream BPE indexes both fields of each merge without a
            // bounds check. Accept its legacy and tokenizer 0.20+ forms.
            guard let merges = data.model.merges.array(), merges.allSatisfy({ row in
                if let line: String = row.get() {
                    return validLegacyMerge(line)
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
            return try Loaded(adapter: open(direct, config: tokenizerConfigURL), verified: nil, reused: false)
        }
        let configData = try Data(contentsOf: tokenizerConfigURL)
        func loadAdapter(_ file: URL, identity: Identity) throws -> Loaded {
            let adapter = try withVerifiedSnapshot(
                file: file, checksum: identity.encoded, config: configData, read: open
            )
            try Task.checkCancellation()
            return Loaded(adapter: adapter, verified: identity, reused: false)
        }
        // Release temporary Foundation objects from synthesis before opening
        // the large merge and vocabulary tables, including on a repair.
        func derivedFile(rebuilding: Bool) throws -> (url: URL, wasHit: Bool, identity: Identity) {
            try autoreleasepool {
                try ensureSynthesizedTokenizerJSON(
                    in: modelDirectory, configData: configData, cacheDirectory: cacheDirectory,
                    forceRebuild: rebuilding
                )
            }
        }
        let derived = try derivedFile(rebuilding: false)
        try Task.checkCancellation()
        if derived.wasHit, let previous, previous.verified == derived.identity {
            return Loaded(adapter: previous.adapter, verified: derived.identity, reused: true)
        }
        do {
            return try loadAdapter(derived.url, identity: derived.identity)
        } catch where derived.wasHit {
            // Only retry a derived hit. Errors in the source model are never
            // repaired in place, and a failed fresh build cannot loop.
            try Task.checkCancellation()
            let replacement = try derivedFile(rebuilding: true)
            do {
                return try loadAdapter(replacement.url, identity: replacement.identity)
            } catch {
                try Task.checkCancellation()
                throw MLXTTSEngineError.modelUnavailable("The regenerated Qwen tokenizer could not be opened.")
            }
        }
    }

    /// Hub accepts file URLs. Pin the configuration bytes used in the source
    /// digest and verify a private copy of the derived file before parsing.
    /// A concurrent cache repair can then replace either original safely.
    /// A verified live hit never needs to create this directory.
    static func withVerifiedSnapshot<Result>(
        file: URL, checksum: Data, config: Data, read: (URL, URL) throws -> Result
    ) throws -> Result {
        try Task.checkCancellation()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let configURL = folder.appendingPathComponent("tokenizer_config.json")
        let copy = folder.appendingPathComponent("tokenizer.json")
        try config.write(to: configURL)
        try fm.copyItem(at: file, to: copy)
        let info = try fm.attributesOfItem(atPath: copy.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              Data(SHA256.hash(data: try Data(contentsOf: copy, options: .mappedIfSafe))) == checksum else {
            throw MLXTTSEngineError.modelUnavailable("The tokenizer cache changed before it could be opened.")
        }
        try Task.checkCancellation()
        return try read(copy, configURL)
    }

    private static func ensureSynthesizedTokenizerJSON(
        in modelDirectory: URL,
        configData: Data,
        cacheDirectory: URL,
        forceRebuild: Bool
    ) throws -> (url: URL, wasHit: Bool, identity: Identity) {
        let vocabURL = modelDirectory.appendingPathComponent("vocab.json")
        let mergesURL = modelDirectory.appendingPathComponent("merges.txt")
        let fm = FileManager.default
        guard fm.fileExists(atPath: vocabURL.path),
              fm.fileExists(atPath: mergesURL.path) else {
            throw MLXTTSEngineError.modelUnavailable(
                "Model directory is missing tokenizer.json and vocab.json/merges.txt."
            )
        }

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
            return (cachedURL, true, Identity(source: stem, encoded: checksum))
        }

        // On a miss, decode IDs directly. Bridging the entire Qwen vocabulary
        // through NSDictionary and NSNumber adds work to the first request.
        guard let vocabDict = try? JSONDecoder().decode([String: Int].self, from: vocabData) else {
            throw MLXTTSEngineError.modelUnavailable("Invalid vocab.json format in model directory.")
        }
        guard let mergesText = String(data: mergesData, encoding: .utf8) else {
            throw MLXTTSEngineError.modelUnavailable("Invalid UTF-8 merges.txt in model directory.")
        }
        let mergeLines = mergesText
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        var addedTokens: [DerivedTokenizer.AddedToken] = []
        if let cfgDict = try JSONSerialization.jsonObject(with: configData) as? [String: Any],
           let decoder = cfgDict["added_tokens_decoder"] as? [String: [String: Any]] {
            for (idStr, info) in decoder {
                guard let tokenID = Int(idStr),
                      let content = info["content"] as? String else { continue }
                addedTokens.append(.init(
                    id: tokenID,
                    content: content,
                    single_word: info["single_word"] as? Bool ?? false,
                    lstrip: info["lstrip"] as? Bool ?? false,
                    rstrip: info["rstrip"] as? Bool ?? false,
                    normalized: info["normalized"] as? Bool ?? false,
                    special: info["special"] as? Bool ?? true
                ))
            }
            addedTokens.sort { $0.id < $1.id }
        }
        try Task.checkCancellation()
        // Vocabulary IDs are values, never positions. Avoid a locale-aware
        // sort of the entire vocabulary. The checksum covers exactly the
        // bytes published below. Merge and added-token arrays remain ordered.
        let encoded = try JSONEncoder().encode(DerivedTokenizer(
            added_tokens: addedTokens,
            model: .init(vocab: vocabDict, merges: mergeLines)
        ))
        try Task.checkCancellation()
        try encoded.write(to: cachedURL, options: .atomic)
        let checksum = Data(SHA256.hash(data: encoded))
        try checksum.write(to: checksumURL, options: .atomic)
        return (cachedURL, false, Identity(source: stem, encoded: checksum))
    }

    /// The v1 on-disk schema. Keep explicit nulls and the same Unicode scalars,
    /// merge order and added-token options. Older sorted files remain valid.
    private struct DerivedTokenizer: Encodable {
        struct Null: Encodable {
            func encode(to encoder: any Encoder) throws {
                var value = encoder.singleValueContainer()
                try value.encodeNil()
            }
        }

        struct AddedToken: Encodable {
            let id: Int
            let content: String
            let single_word: Bool
            let lstrip: Bool
            let rstrip: Bool
            let normalized: Bool
            let special: Bool
        }

        struct Model: Encodable {
            let type = "BPE"
            let dropout = Null()
            let unk_token = Null()
            let continuing_subword_prefix = ""
            let end_of_word_suffix = ""
            let fuse_unk = false
            let byte_fallback = false
            let ignore_merges = false
            let vocab: [String: Int]
            let merges: [String]
        }

        struct ByteLevel: Encodable {
            let type = "ByteLevel"
            let add_prefix_space: Bool
            let trim_offsets = true
            let use_regex: Bool
        }

        struct Split: Encodable {
            let type = "Split"
            let pattern = ["Regex": Metal4TokenizerLoader.qwenSplitRegex]
            let behavior = "Isolated"
            let invert = false
        }

        struct Sequence: Encodable {
            let type = "Sequence"
            struct Steps: Encodable {
                func encode(to encoder: any Encoder) throws {
                    var list = encoder.unkeyedContainer()
                    try list.encode(Split())
                    try list.encode(ByteLevel(add_prefix_space: false, use_regex: false))
                }
            }
            let pretokenizers = Steps()
        }

        let version = "1.0"
        let truncation = Null()
        let padding = Null()
        let added_tokens: [AddedToken]
        let normalizer = Null()
        let pre_tokenizer = Sequence()
        let post_processor = Null()
        let decoder = ByteLevel(add_prefix_space: true, use_regex: true)
        let model: Model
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
