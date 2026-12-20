import Foundation

/// Reassemble a single assistant turn. Only text and explicit public summaries are previews.
/// Signed Anthropic blocks must round-trip unchanged when returning tool results.
struct ChatStream {
    private typealias Object = [String: Any]
    private let anthropic: Bool
    private var usage: Object = [:]
    private var finish: String?
    private var started = false
    private var ended = false
    private var blocks: [Int: Object] = [:]
    private var open = Set<Int>()
    private var arguments: [Int: String] = [:]
    private(set) var text = ""
    private(set) var summary = ""
    private var invalid: URLError { URLError(.cannotParseResponse) }

    init(anthropic: Bool) { self.anthropic = anthropic }

    mutating func consume(_ event: [String: Any]) throws {
        guard !ended, event["error"] == nil || event["error"] is NSNull else { throw invalid }
        if let counts = event["usage"] as? Object { usage.merge(counts) { _, latest in latest } }
        if anthropic { try consumeMessages(event) }
        else { try consumeChat(event) }
    }

    private mutating func consumeChat(_ event: Object) throws {
        if event["type"] as? String == "done" { ended = true; return }
        guard let choices = event["choices"] as? [Object] else { throw invalid }
        for choice in choices where (choice["index"] as? Int ?? 0) == 0 {
            guard finish == nil else { throw invalid }
            let delta = choice["delta"] as? Object ?? [:]
            text += delta["content"] as? String ?? ""
            if let fragment = AppsGateway.summary(event, message: delta) { summary += fragment }
            for part in delta["tool_calls"] as? [Object] ?? [] {
                guard let index = part["index"] as? Int, index >= 0 else { throw invalid }
                var item = blocks[index] ?? ["type": "function"]
                if let id = part["id"] as? String, !id.isEmpty {
                    if let previous = item["id"] as? String, previous != id { throw invalid }
                    item["id"] = id
                }
                for key in ["type", "extra_content", "thought_signature", "signature"] where !(part[key] is NSNull) {
                    if let value = part[key] { item[key] = value }
                }
                if let fn = part["function"] as? Object {
                    var function = item["function"] as? Object ?? [:]
                    for key in ["name", "arguments"] {
                        if let piece = fn[key] as? String {
                            function[key] = (function[key] as? String ?? "") + piece
                        }
                    }
                    item["function"] = function
                }
                blocks[index] = item
            }
            finish = choice["finish_reason"] as? String
        }
    }

    private mutating func consumeMessages(_ event: Object) throws {
        guard let type = event["type"] as? String else { throw invalid }
        if type == "ping" { return }
        if type == "message_start" {
            guard !started, let message = event["message"] as? Object else { throw invalid }
            started = true
            usage = message["usage"] as? Object ?? [:]
            return
        }
        guard started else { throw invalid }
        if type == "message_stop" {
            guard finish != nil, open.isEmpty else { throw invalid }
            ended = true
            return
        }
        guard finish == nil else { throw invalid }
        let delta = event["delta"] as? Object ?? [:]
        if let fragment = AppsGateway.summary(event, message: delta) { summary += fragment }
        if type == "message_delta" {
            finish = delta["stop_reason"] as? String
            return
        }
        guard let i = event["index"] as? Int, i >= 0 else { throw invalid }
        if type == "content_block_start" {
            guard blocks[i] == nil, let block = event["content_block"] as? Object,
                  let kind = block["type"] as? String else { throw invalid }
            blocks[i] = block
            open.insert(i)
            if kind == "text" { text += block["text"] as? String ?? "" }
            return
        }
        guard open.contains(i), var block = blocks[i] else { throw invalid }
        if type == "content_block_stop" { open.remove(i); return }
        guard type == "content_block_delta" else { throw invalid }
        switch delta["type"] as? String {
        case "text_delta":
            guard block["type"] as? String == "text", let piece = delta["text"] as? String else { throw invalid }
            text += piece
            block["text"] = (block["text"] as? String ?? "") + piece
        case "input_json_delta":
            guard let piece = delta["partial_json"] as? String else { throw invalid }
            arguments[i, default: ""] += piece
        case "thinking_delta", "signature_delta":
            guard block["type"] as? String == "thinking" else { throw invalid }
            let key = delta["type"] as? String == "thinking_delta" ? "thinking" : "signature"
            block[key] = (block[key] as? String ?? "") + (delta[key] as? String ?? "")
        default: break
        }
        blocks[i] = block
    }

    func result() throws -> [String: Any] {
        guard let finish, !finish.isEmpty, !anthropic || ended else { throw invalid }
        var items: [Object] = []
        var ids = Set<String>()
        for i in 0..<blocks.count {
            guard var item = blocks[i] else { throw invalid }
            let tool = !anthropic || item["type"] as? String == "tool_use"
            if tool {
                if finish == "max_tokens" || finish == "length" { continue }
                guard finish == (anthropic ? "tool_use" : "tool_calls"),
                      let id = item["id"] as? String, !id.isEmpty, ids.insert(id).inserted else { throw invalid }
                if anthropic {
                    if let raw = arguments[i] { item["input"] = try JSONSerialization.jsonObject(with: Data(raw.utf8)) }
                    guard let name = item["name"] as? String, !name.isEmpty, item["input"] is Object else { throw invalid }
                } else {
                    guard item["type"] as? String == "function", let fn = item["function"] as? Object,
                          let name = fn["name"] as? String, !name.isEmpty, let raw = fn["arguments"] as? String,
                          try JSONSerialization.jsonObject(with: Data(raw.utf8)) is Object else { throw invalid }
                }
            }
            items.append(item)
        }
        if finish == (anthropic ? "tool_use" : "tool_calls"), ids.isEmpty { throw invalid }
        var json: Object = [:]
        if !usage.isEmpty { json["usage"] = usage }
        if !summary.isEmpty { json["thought_summary"] = summary }
        if anthropic {
            json["content"] = items
            json["stop_reason"] = finish
        } else {
            var message: Object = ["role": "assistant", "content": text]
            if !items.isEmpty { message["tool_calls"] = items }
            json["choices"] = [["message": message, "finish_reason": finish] as Object]
        }
        return json
    }
}
