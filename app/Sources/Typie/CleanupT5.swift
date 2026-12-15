import CoreML
import Foundation

/// T5 tokenizer + greedy generation for the downloaded dictation cleanup model.
/// Mirrors `model_v8/tokenizer.json` (Unigram, Metaspace) and the model-only
/// branch of the training repo's app.py. Runs entirely in-process.
final class CleanupT5 {
    private let encoder: MLModel
    private let decoder: MLModel
    let tokenizer: CleanupTokenizer
    private let lock = NSLock()

    private static let maxInputTokens = 384
    private static let maxOutputTokens = 384
    private static let chunkWords = 200

    init(modelDir: URL) throws {
        let config = MLModelConfiguration()
        // CPU is predictable and avoids a multi-second ANE/GPU compile on first use.
        config.computeUnits = .cpuOnly
        encoder = try MLModel(
            contentsOf: modelDir.appendingPathComponent("encoder.mlmodelc"),
            configuration: config)
        decoder = try MLModel(
            contentsOf: modelDir.appendingPathComponent("decoder.mlmodelc"),
            configuration: config)
        tokenizer = try CleanupTokenizer(
            url: modelDir.appendingPathComponent("tokenizer.json"))
    }

    /// Returns nil only when inference itself fails; empty input returns nil too.
    func clean(_ text: String) -> String? {
        lock.lock()
        defer { lock.unlock() }

        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return nil }

        var pieces: [String] = []
        var start = 0
        while start < words.count {
            let end = min(start + Self.chunkWords, words.count)
            let chunk = words[start..<end].joined(separator: " ")
            guard let cleaned = generate(chunk) else { return nil }
            pieces.append(cleaned)
            start = end
        }

        var result = pieces.joined(separator: "\n")
        result = Self.stripTrailingRepeat(result)
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func generate(_ source: String) -> String? {
        do {
            let inputIDs = tokenizer.encode(source, maxLength: Self.maxInputTokens)
            let encoderMask = try Self.int32Array(
                Array(repeating: Int32(1), count: inputIDs.count))
            // Core ML objects are autoreleased; draining here keeps a long
            // dictation from accumulating every prediction's buffers.
            let hidden: MLMultiArray? = try autoreleasepool {
                let input = try Self.int32Array(inputIDs)
                let encoderOut = try encoder.prediction(from: try MLDictionaryFeatureProvider(
                    dictionary: [
                        "input_ids": MLFeatureValue(multiArray: input),
                        "attention_mask": MLFeatureValue(multiArray: encoderMask),
                    ]))
                return encoderOut.featureValue(for: "encoder_hidden")?.multiArrayValue
            }
            guard let hidden else { return nil }

            let wordCount = source.split(whereSeparator: { $0.isWhitespace }).count
            let maxNew = min(Self.maxOutputTokens, max(32, Int(Double(wordCount) * 1.3) + 16))
            var decoderIDs: [Int32] = [0] // T5 decoder start token == pad id
            var output: [Int32] = []

            for _ in 0..<maxNew {
                let next: Int32? = try autoreleasepool {
                    let ids = try Self.int32Array(decoderIDs)
                    let decoderMask = try Self.int32Array(
                        Array(repeating: Int32(1), count: decoderIDs.count))
                    let decoderOut = try decoder.prediction(from: try MLDictionaryFeatureProvider(
                        dictionary: [
                            "input_ids": MLFeatureValue(multiArray: ids),
                            "attention_mask": MLFeatureValue(multiArray: decoderMask),
                            "encoder_hidden_states": MLFeatureValue(multiArray: hidden),
                            "encoder_attention_mask": MLFeatureValue(multiArray: encoderMask),
                        ]))
                    guard let logits = decoderOut.featureValue(for: "logits")?.multiArrayValue else {
                        return nil
                    }
                    return Self.argmaxLastRow(logits, vocabSize: tokenizer.vocabSize)
                }
                guard let next else { return nil }
                if next == tokenizer.eosID { break }
                output.append(next)
                decoderIDs.append(next)
            }

            return tokenizer.decode(output)
        } catch {
            AppLog.event("cleanup: inference failed - \(error.localizedDescription)")
            return nil
        }
    }

    private static func int32Array(_ values: [Int32]) throws -> MLMultiArray {
        let array = try MLMultiArray(
            shape: [NSNumber(value: 1), NSNumber(value: values.count)],
            dataType: .int32)
        let pointer = array.dataPointer.bindMemory(to: Int32.self, capacity: values.count)
        for (i, value) in values.enumerated() { pointer[i] = value }
        return array
    }

    private static func argmaxLastRow(_ array: MLMultiArray, vocabSize: Int) -> Int32 {
        let offset = array.count - vocabSize
        var bestIndex = 0
        var bestValue = -Float.greatestFiniteMagnitude
        switch array.dataType {
        case .float32:
            let pointer = array.dataPointer.bindMemory(to: Float32.self, capacity: array.count)
            for i in 0..<vocabSize where pointer[offset + i] > bestValue {
                bestValue = pointer[offset + i]
                bestIndex = i
            }
        case .float16:
            let pointer = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
            for i in 0..<vocabSize where Float(pointer[offset + i]) > bestValue {
                bestValue = Float(pointer[offset + i])
                bestIndex = i
            }
        case .double:
            let pointer = array.dataPointer.bindMemory(to: Double.self, capacity: array.count)
            for i in 0..<vocabSize where Float(pointer[offset + i]) > bestValue {
                bestValue = Float(pointer[offset + i])
                bestIndex = i
            }
        default:
            for i in 0..<vocabSize where array[offset + i].floatValue > bestValue {
                bestValue = array[offset + i].floatValue
                bestIndex = i
            }
        }
        return Int32(bestIndex)
    }

    /// Training repo's guard against the model looping the same phrase at the
    /// end of a long dictation. Mirrors app.py's character math exactly.
    private static func stripTrailingRepeat(_ text: String) -> String {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard words.count >= 6 else { return text }
        for n in 3...5 {
            let phrase = words.suffix(n).joined(separator: " ")
            var count = 0
            var searchStart = text.startIndex
            while let range = text.range(of: phrase, range: searchStart..<text.endIndex) {
                count += 1
                searchStart = range.upperBound
            }
            if count >= 3 {
                let cut = phrase.count * (count - 1)
                return String(text.dropLast(cut))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return text
    }
}

final class CleanupTokenizer {
    let eosID: Int32
    let vocabSize: Int

    private let pieces: [String: (id: Int32, score: Double)]
    private let idToPiece: [Int32: String]
    private let unkID: Int32
    private let newlineID: Int32
    private let padID: Int32
    private let maxPieceLength: Int
    private let unkPenalty: Double

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [[Any]] else {
            throw CleanupTokenizerError.invalidFile
        }

        let unk = (model["unk_id"] as? NSNumber)?.int32Value ?? 2
        var pieces: [String: (id: Int32, score: Double)] = [:]
        var idToPiece: [Int32: String] = [:]
        var minScore = Double.greatestFiniteMagnitude
        var maxLength = 1

        for (index, entry) in vocab.enumerated() {
            guard entry.count >= 2,
                  let piece = entry[0] as? String,
                  let score = (entry[1] as? NSNumber)?.doubleValue else { continue }
            let id = Int32(index)
            pieces[piece] = (id, score)
            idToPiece[id] = piece
            if !piece.isEmpty { minScore = min(minScore, score) }
            maxLength = max(maxLength, piece.unicodeScalars.count)
        }

        var addedIDs: [String: Int32] = [:]
        if let added = root["added_tokens"] as? [[String: Any]] {
            for token in added {
                guard let content = token["content"] as? String,
                      let id = (token["id"] as? NSNumber)?.int32Value else { continue }
                addedIDs[content] = id
                idToPiece[id] = content
            }
        }

        eosID = addedIDs["</s>"] ?? 1
        padID = addedIDs["<pad>"] ?? 0
        newlineID = addedIDs["<nl>"] ?? -1
        unkID = unk
        vocabSize = Int((idToPiece.keys.max() ?? 32099) + 1)

        var merged = pieces
        for (content, id) in addedIDs where pieces[content] == nil {
            merged[content] = (id, 0)
        }
        self.pieces = merged
        self.idToPiece = idToPiece
        self.maxPieceLength = maxLength
        self.unkPenalty = (minScore.isFinite ? minScore : 0) - 10
    }

    func encode(_ text: String, maxLength: Int) -> [Int32] {
        var ids: [Int32] = []
        let normalized = Self.normalize(text)
        for word in normalized.split(separator: " ") {
            ids.append(contentsOf: encodeWord("\u{2581}" + word))
        }
        if ids.count >= maxLength {
            ids = Array(ids.prefix(maxLength - 1))
        }
        ids.append(eosID)
        return ids
    }

    func decode(_ ids: [Int32]) -> String {
        var text = ""
        for id in ids {
            if id == eosID || id == padID { continue }
            if id == newlineID {
                text += "<nl>"
                continue
            }
            text += idToPiece[id] ?? ""
        }
        text = text.replacingOccurrences(of: "\u{2581}", with: " ")
        text = text.replacingOccurrences(of: "<nl>", with: "\n")
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func encodeWord(_ word: String) -> [Int32] {
        let scalars = Array(word.unicodeScalars)
        let n = scalars.count
        guard n > 0 else { return [] }
        var best = [Double](repeating: -.greatestFiniteMagnitude, count: n + 1)
        var backStart = [Int](repeating: 0, count: n + 1)
        var backID = [Int32](repeating: unkID, count: n + 1)
        best[0] = 0

        for i in 0..<n where best[i] > -.greatestFiniteMagnitude {
            let unkScore = best[i] + unkPenalty
            if unkScore > best[i + 1] {
                best[i + 1] = unkScore
                backStart[i + 1] = i
                backID[i + 1] = unkID
            }
            let limit = min(n, i + maxPieceLength)
            if limit <= i { continue }
            for k in (i + 1)...limit {
                let piece = String(String.UnicodeScalarView(scalars[i..<k]))
                guard let match = pieces[piece] else { continue }
                let score = best[i] + match.score
                if score > best[k] {
                    best[k] = score
                    backStart[k] = i
                    backID[k] = match.id
                }
            }
        }

        var output: [Int32] = []
        var position = n
        while position > 0 {
            output.append(backID[position])
            position = backStart[position]
        }
        return output.reversed()
    }

    private static func normalize(_ text: String) -> String {
        let compat = text.precomposedStringWithCompatibilityMapping
        var cleaned = String.UnicodeScalarView()
        for scalar in compat.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                cleaned.append(" ")
            } else {
                cleaned.append(scalar)
            }
        }
        return String(cleaned).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    enum CleanupTokenizerError: LocalizedError {
        case invalidFile
        var errorDescription: String? { "tokenizer.json is not a T5 Unigram tokenizer" }
    }
}
