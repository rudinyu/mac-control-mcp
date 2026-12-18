import Foundation
import Darwin

@main
struct VirtualDisplayMethodSignatureTableDump {
    static func main() {
        let records: [[String: Any]] = VirtualDisplayMethodSignatureCompatibility.requiredMethodSignatures.map { requirement in
            let allArgumentEncodings = requirement.signature.argumentTypeEncodings
            guard allArgumentEncodings.count >= 2,
                  Array(allArgumentEncodings.prefix(2)) == ["@", ":"] else {
                fputs("Swift virtual-display signature table has invalid implicit arguments\n", stderr)
                exit(1)
            }
            let explicitArgumentEncodings = Array(allArgumentEncodings.dropFirst(2))
            return [
                "class_name": requirement.className,
                "selector_name": requirement.selectorName,
                "argument_count": explicitArgumentEncodings.count,
                "return_encoding": requirement.signature.returnTypeEncoding,
                "argument_encodings": explicitArgumentEncodings,
                "implicit_argument_encodings": Array(allArgumentEncodings.prefix(2))
            ]
        }

        do {
            let data = try JSONSerialization.data(withJSONObject: records, options: [.sortedKeys])
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        } catch {
            fputs("could not serialize Swift virtual-display signature table\n", stderr)
            exit(1)
        }
    }
}
