import Foundation

/// How shipped 3.2.1 turned a request into tokens.
extension ExactPrompt.Request {
    private typealias Template = Metal4Qwen3ChatTemplateText

    /// The request in tokens, and how many of them are the script's.
    static func make(
        _ request: Metal4Qwen3Synthesizer.SynthesisRequest, config: Metal4Qwen3Config, tokenize: (String) -> [Int]
    ) throws -> (request: Self, scriptTokens: Int) {
        let script = Template.preparedForTemplate(request.text)
        func tokens(_ text: String) throws -> [Int32] { try tokenize(text).map(token) }
        func instruction(_ text: String?) throws -> [Int32] {
            let text = text.map(Template.preparedForTemplate)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? [] : try tokens("<|im_start|>user\n\(text)<|im_end|>\n")
        }
        /// The role in 3 tokens, the script, and the 5 that end this turn and start the next one.
        func turn(_ script: String) throws -> [Int32] {
            let turn = try tokens("<|im_start|>assistant\n\(script)<|im_end|>\n<|im_start|>assistant\n")
            guard turn.count >= Metal4Qwen3PromptAssembler.minimumChatTemplateTokenCount else {
                throw Metal4Error.invalidInput("The script has no text to speak.")
            }
            return turn
        }
        func result(
            _ turn: [Int32], instruction: [Int32] = [], text: Text? = nil, language: Int?, speaker: Speaker?
        ) throws -> (Self, Int) {
            let streams = request.textConditioningMode == .streamingTrailingText
            return (
                Self(
                    instruction: instruction, role: Array(turn[..<3]),
                    text: text ?? (streams ? .streamed(turn) : .whole(turn)),
                    language: try language.map(token), speaker: speaker
                ),
                turn.count - 8
            )
        }

        switch request.mode {
        case .customVoice(let speaker, let delivery):
            let speakers = try config.speakerTokens(speaker)
            guard speakers.count == 1 else {
                throw Metal4Error.invalidInput("Vocello 3.2.1 had one token for each Built-in Voice.")
            }
            return try result(
                turn(script), instruction: config.supportsCustomInstructionControl ? instruction(delivery) : [],
                language: config.languageToken(request.language, speaker: speaker), speaker: .token(token(speakers[0]))
            )
        case .voiceDesign(let description):
            return try result(
                turn(script), instruction: instruction(description),
                language: config.languageToken(request.language), speaker: nil
            )
        case .voiceClone(let voice) where !voice.iclMode:
            guard let values = voice.speakerEmbedding else {
                throw Metal4Error.invalidInput("A Clone without a transcript needs the values of its voice.")
            }
            let turn = try turn(script)
            // 3.2.1 always streamed the text of these.
            return try result(
                turn, text: .streamed(turn), language: config.languageToken(request.language), speaker: .values(values)
            )
        case .voiceClone(let voice):
            let codes = try voice.codeFrames(), transcript = Template.preparedForTemplate(voice.refText ?? "")
            func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !isBlank(transcript) else {
                throw Metal4Error.invalidInput("The clone reference transcript has no speakable text.")
            }
            guard !isBlank(script) else { throw Metal4Error.invalidInput("The script has no text to speak.") }
            let turn = try turn(Template.iclBoundaryMarked(script))
            let reference = try tokens("<|im_start|>assistant\n\(transcript)<|im_end|>\n")
            guard reference.count > 5 else {
                throw Metal4Error.invalidInput("The clone reference transcript has no speakable text.")
            }
            // The words of both, without the tokens of their turns.
            return try result(
                turn, text: .clone(Array(reference[3 ..< reference.count - 2] + turn[3 ..< turn.count - 5]), codes: codes),
                language: config.languageToken(request.language), speaker: voice.speakerEmbedding.map { .values($0) }
            )
        }
    }

    private static func token(_ id: Int) throws -> Int32 {
        guard let token = Int32(exactly: id) else { throw Metal4Error.invalidInput("A token is outside the vocabulary.") }
        return token
    }
}

extension Metal4Qwen3VoiceClonePrompt {
    /// The codes of a voice with a transcript, one list for each frame.
    func codeFrames() throws -> [[Int32]] {
        let width = ExactMimiDecoder.codebooks
        guard let refCodes, refFrameCount > 0, refCodes.count == refFrameCount * width else {
            throw Metal4Error.invalidInput("A Clone with a transcript needs \(width) codes for each frame of its voice.")
        }
        return stride(from: 0, to: refCodes.count, by: width).map { Array(refCodes[$0 ..< $0 + width]) }
    }
}
