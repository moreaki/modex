import Foundation

/// Reads only the documented usage counters and optional model identifier.
struct GeminiUsageResponse: Decodable {
    let counters: Counters
    let model: String?

    private enum Key: String, CodingKey {
        case usageMetadata, modelVersion, usage, model, agent, interaction, status
        case eventType = "event_type"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if container.contains(.eventType) || container.contains(.interaction) {
            guard try container.decode(String.self, forKey: .eventType) == "interaction.completed" else {
                throw GeminiUsageImportError.invalidResponse
            }
            self = try Self(interaction: container.nestedContainer(keyedBy: Key.self, forKey: .interaction))
        } else if container.contains(.usageMetadata) {
            counters = try Counters(container.superDecoder(forKey: .usageMetadata), style: .generateContent)
            model = try container.decodeIfPresent(String.self, forKey: .modelVersion)
        } else if container.contains(.usage) {
            self = try Self(interaction: container)
        } else {
            counters = try Counters(decoder, style: nil)
            model = nil
        }
    }

    private init(interaction container: KeyedDecodingContainer<Key>) throws {
        let status = try container.decodeIfPresent(String.self, forKey: .status)
        guard status != "in_progress", status != "queued", status != "pending" else {
            throw GeminiUsageImportError.invalidResponse
        }
        counters = try Counters(container.superDecoder(forKey: .usage), style: .interactions)
        model = try container.decodeIfPresent(String.self, forKey: .model)
            ?? container.decodeIfPresent(String.self, forKey: .agent)
    }

    struct Counters {
        private enum Field: String, CodingKey {
            case promptTokenCount, candidatesTokenCount, cachedContentTokenCount
            case thoughtsTokenCount, toolUsePromptTokenCount, totalTokenCount
            case totalInput = "total_input_tokens"
            case totalOutput = "total_output_tokens"
            case totalCached = "total_cached_tokens"
            case totalThought = "total_thought_tokens"
            case totalToolUse = "total_tool_use_tokens"
            case total = "total_tokens"
        }

        enum Style { case generateContent, interactions }

        // Storage field order matches both the insertion and snapshot queries.
        let values: [Int?]

        init(_ decoder: Decoder, style: Style?) throws {
            let container = try decoder.container(keyedBy: Field.self)
            let generate: [Field] = [
                .promptTokenCount, .candidatesTokenCount, .cachedContentTokenCount,
                .thoughtsTokenCount, .toolUsePromptTokenCount, .totalTokenCount,
            ]
            let interactions: [Field] = [
                .totalInput, .totalOutput, .totalCached, .totalThought, .totalToolUse, .total,
            ]
            let fields: [Field]
            switch style {
            case .generateContent: fields = generate
            case .interactions: fields = interactions
            case nil:
                let hasGenerate = generate.contains(where: container.contains)
                let hasInteractions = interactions.contains(where: container.contains)
                guard hasGenerate != hasInteractions else { throw GeminiUsageImportError.invalidResponse }
                fields = hasGenerate ? generate : interactions
            }
            values = try fields.map { try container.decodeIfPresent(Int.self, forKey: $0) }
            // A bounded retention window and counter range keep SQLite SUM exact.
            let maximumCounter = Int.max / GeminiUsageStore.maximumRetainedRequests
            let reported = values.compactMap { $0 }
            guard !reported.isEmpty, reported.allSatisfy({ (0...maximumCounter).contains($0) }) else {
                throw GeminiUsageImportError.invalidResponse
            }
        }
    }
}
