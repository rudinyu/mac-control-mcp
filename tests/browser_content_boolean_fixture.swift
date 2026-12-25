import Foundation

@main
struct BrowserContentBooleanFixture {
    static func main() throws {
        let cases: [(String, Bool?)] = [("true", true), ("false", false), ("0", nil), ("1", nil)]
        for (literal, expected) in cases {
            let data = Data("{\"value\":\(literal)}".utf8)
            let object = try JSONSerialization.jsonObject(with: data)
            guard let dictionary = object as? [String: Any], let value = dictionary["value"] else {
                fatalError("Could not decode JSON boolean fixture: \(literal)")
            }
            guard browserContentBooleanValue(value) == expected else {
                fatalError("Unexpected boolean classification for JSON value: \(literal)")
            }
        }
        let validCursor = "bcp-" + String(repeating: "a", count: 48)
        guard browserContentCursorValue(validCursor) == validCursor,
              browserContentCursorValue("forged") == nil,
              browserContentCursorValue("bcp-" + String(repeating: "A", count: 48)) == nil,
              browserContentCursorValue("bcp-" + String(repeating: "a", count: 47)) == nil,
              browserContentCursorValue(NSNumber(value: 1)) == nil else {
            fatalError("Browser content cursor validation accepted a malformed value")
        }
        guard browserReplyMessage(["connected": true, "ok": true]) == "The browser answered the request.",
              browserReplyMessage(["connected": true, "ok": false]) == "The browser answered without details.",
              browserReplyMessage(["connected": false, "ok": true]) == "Browser connection is unavailable.",
              browserReplyMessage([:]) == "Browser connection is unavailable.",
              browserReplyMessage(["connected": true, "message": "Page snapshot read."]) == "Page snapshot read." else {
            fatalError("A browser reply without a message was described wrongly")
        }
        let validFallback = browserActionFallbackValue("computer_use_visual", action: "click",
            delivered: false, outcomeUnknown: false, verified: false)
        guard validFallback == "computer_use_visual",
              browserActionFallbackValue("/Users/test/private-file.txt", action: "click",
                  delivered: false, outcomeUnknown: false, verified: false) == nil,
              browserActionFallbackValue("computer_use_visual", action: "fill_text",
                  delivered: false, outcomeUnknown: false, verified: false) == nil,
              browserActionFallbackValue("computer_use_visual", action: "click",
                  delivered: true, outcomeUnknown: false, verified: false) == nil,
              browserActionFallbackValue("computer_use_visual", action: "click",
                  delivered: false, outcomeUnknown: true, verified: false) == nil,
              browserActionFallbackValue("computer_use_visual", action: "click",
                  delivered: false, outcomeUnknown: false, verified: true) == nil,
              browserActionFallbackValue("computer_use_visual", action: "click",
                  delivered: NSNumber(value: 0), outcomeUnknown: false, verified: false) == nil else {
            fatalError("Browser action fallback validation accepted an inconsistent or unlisted value")
        }
        print("Browser content booleans and cursors are validated")
        print("Browser action fallback enum is validated")
    }
}
