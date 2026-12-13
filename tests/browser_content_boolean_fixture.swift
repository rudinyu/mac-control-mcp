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
        print("Browser content booleans and cursors are validated")
    }
}
