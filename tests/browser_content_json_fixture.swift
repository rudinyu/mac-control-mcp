import Darwin
import Foundation

let data = FileHandle.standardInput.readDataToEndOfFile()
do {
    guard try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) is [String: Any] else {
        fputs("Browser content fixture JSON was not an object.\n", stderr)
        exit(EXIT_FAILURE)
    }
    print("Foundation JSONSerialization parsed browser content")
} catch {
    fputs("Foundation JSONSerialization rejected browser content: \(error)\n", stderr)
    exit(EXIT_FAILURE)
}
