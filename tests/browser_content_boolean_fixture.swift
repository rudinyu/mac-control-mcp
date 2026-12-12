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
        print("Browser include_content accepts only JSON booleans")
    }
}
