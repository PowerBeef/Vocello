import Foundation

enum VocelloQwen3PreparedDirectoryError: Error, Equatable, LocalizedError, Sendable {
    case invalidVocabJSON
    case invalidTokenizerConfigJSON

    var errorDescription: String? {
        switch self {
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
    private static let qwenSplitRegex =
        "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"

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

        let vocabData = try Data(contentsOf: vocabURL)
        guard let vocabDict = try JSONSerialization.jsonObject(with: vocabData) as? [String: Int] else {
            throw VocelloQwen3PreparedDirectoryError.invalidVocabJSON
        }

        let mergesText = try String(contentsOf: mergesURL, encoding: .utf8)
        let mergeLines = mergesText.components(separatedBy: .newlines)
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        let tokenizerConfigURL = modelDir.appendingPathComponent("tokenizer_config.json")
        var addedTokens: [[String: Any]] = []
        if fm.fileExists(atPath: tokenizerConfigURL.path) {
            let configData = try Data(contentsOf: tokenizerConfigURL)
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

        let jsonData = try JSONSerialization.data(withJSONObject: tokenizerJSON, options: [.sortedKeys])
        try jsonData.write(to: tokenizerJSONURL, options: .atomic)
    }
}
