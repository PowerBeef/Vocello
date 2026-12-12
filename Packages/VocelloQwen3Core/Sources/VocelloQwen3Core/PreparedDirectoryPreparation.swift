import Foundation

enum VocelloQwen3PreparedDirectoryError: Error, Equatable, LocalizedError, Sendable {
    case invalidVocabJSON
    case invalidMerges
    case invalidTokenizerConfigJSON

    var errorDescription: String? {
        switch self {
        case .invalidMerges:
            return "Prepared model merges.txt is not a UTF-8 BPE merge table."
        case .invalidVocabJSON:
            return "Prepared model vocab.json is not a valid token-to-id JSON object."
        case .invalidTokenizerConfigJSON:
            return "Prepared model tokenizer_config.json is not a valid JSON object."
        }
    }
}

/// Pure-Swift fast-tokenizer materializer (`vocab.json` + `merges.txt` +
/// `tokenizer_config.json` -> `tokenizer.json`) for prepared model directories.
enum VocelloQwen3PreparedDirectoryPreparation {
    static func prepareDirectory(_ modelDir: URL) throws {
        let fm = FileManager.default
        let tokenizerJSONURL = modelDir.appendingPathComponent("tokenizer.json")
        guard !fm.fileExists(atPath: tokenizerJSONURL.path) else {
            return
        }

        let vocabURL = modelDir.appendingPathComponent("vocab.json")
        let mergesURL = modelDir.appendingPathComponent("merges.txt")
        guard fm.fileExists(atPath: vocabURL.path),
              fm.fileExists(atPath: mergesURL.path) else {
            return
        }

        let configURL = modelDir.appendingPathComponent("tokenizer_config.json")
        let json = try VocelloQwen3Runtime.tokenizerJSONIfNeeded(
            vocabulary: Data(contentsOf: vocabURL),
            merges: Data(contentsOf: mergesURL),
            configuration: fm.fileExists(atPath: configURL.path) ? Data(contentsOf: configURL) : nil
        )
        try json?.write(to: tokenizerJSONURL, options: .atomic)
    }
}

extension VocelloQwen3Runtime {
    /// Canonical serialized split pattern, before any host regex adaptations.
    public static let qwenSplitRegex =
        "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"

    /// Materialize the verified Qwen sidecars without writing to a model directory.
    /// A nil result means the supplied prebuilt tokenizer remains authoritative.
    public static func tokenizerJSONIfNeeded(
        vocabulary: Data,
        merges: Data,
        configuration: Data?,
        prebuilt: Data? = nil
    ) throws -> Data? {
        guard let vocabDict = try JSONSerialization.jsonObject(with: vocabulary) as? [String: Int] else {
            throw VocelloQwen3PreparedDirectoryError.invalidVocabJSON
        }
        let mergeLines = try tokenizerMergeLines(merges, vocabulary: vocabDict)
        var addedTokens: [[String: Any]] = []
        if let configData = configuration {
            guard let configDict = try JSONSerialization.jsonObject(with: configData) as? [String: Any] else {
                throw VocelloQwen3PreparedDirectoryError.invalidTokenizerConfigJSON
            }
            if let addedTokensDecoder = configDict["added_tokens_decoder"] as? [String: [String: Any]] {
                for (idStr, tokenInfo) in addedTokensDecoder {
                    guard let tokenID = Int(idStr),
                          let content = tokenInfo["content"] as? String else { continue }
                    addedTokens.append([
                        "id": tokenID,
                        "content": content,
                        "single_word": tokenInfo["single_word"] as? Bool ?? false,
                        "lstrip": tokenInfo["lstrip"] as? Bool ?? false,
                        "rstrip": tokenInfo["rstrip"] as? Bool ?? false,
                        "normalized": tokenInfo["normalized"] as? Bool ?? false,
                        "special": tokenInfo["special"] as? Bool ?? true,
                    ])
                }
                addedTokens.sort { ($0["id"] as? Int ?? 0) < ($1["id"] as? Int ?? 0) }
            }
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

        if let prebuilt, !matchesLegacyTokenizer(prebuilt, expected: tokenizerJSON, merges: mergeLines) {
            return nil
        }
        return try JSONSerialization.data(withJSONObject: tokenizerJSON, options: [.sortedKeys])
    }

    // Qwen2 skips only a leading format header. A line such as "# #" is
    // a ranked pair, including when it is the first line of a headerless file.
    private static func tokenizerMergeLines(_ data: Data, vocabulary: [String: Int]) throws -> [String] {
        guard let text = String(data: data, encoding: .utf8) else {
            throw VocelloQwen3PreparedDirectoryError.invalidMerges
        }
        let rows = text.components(separatedBy: .newlines)
        let lines = rows.dropFirst(rows.first?.hasPrefix("#version:") == true ? 1 : 0).filter { !$0.isEmpty }
        for line in lines {
            let fields = line.unicodeScalars.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 2, !fields[0].isEmpty, !fields[1].isEmpty else {
                throw VocelloQwen3PreparedDirectoryError.invalidMerges
            }
            if line.hasPrefix("#") {
                let left = String(fields[0])
                let right = String(fields[1])
                guard vocabulary[left] != nil, vocabulary[right] != nil, vocabulary[left + right] != nil else {
                    throw VocelloQwen3PreparedDirectoryError.invalidMerges
                }
            }
        }
        return lines
    }

    // Some prepared directories retain output from the old materializer.
    // Reconstruct only that recipe. A different vocabulary, rank order,
    // added token, normalization or model option means this is a custom file.
    private static func matchesLegacyTokenizer(
        _ prebuilt: Data,
        expected: [String: Any],
        merges: [String]
    ) -> Bool {
        guard var original = try? JSONSerialization.jsonObject(with: prebuilt) as? [String: Any],
              var model = original["model"] as? [String: Any],
              let rows = model["merges"] as? [Any],
              rows.count < merges.count else { return false }
        let legacy = merges.filter { !$0.hasPrefix("#") }
        guard legacy.count == rows.count else { return false }
        for (row, line) in zip(rows, legacy) {
            if let string = row as? String {
                guard string == line else { return false }
            } else {
                guard let pair = row as? [String], pair.count == 2, pair.joined(separator: " ") == line
                else { return false }
            }
        }
        model["merges"] = merges
        original["model"] = model
        return NSDictionary(dictionary: original).isEqual(to: expected)
    }
}
