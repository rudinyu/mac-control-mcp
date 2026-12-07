import Foundation
import Darwin
import SafariServices

// Safari routes nativeMessaging through its containing app extension, not a Chrome/Firefox native-messaging
// executable. Each poll/response is relayed through the app-group socket that MacControlHelper also opens.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let input = context.inputItems.first as? NSExtensionItem
        let message: [String: Any]?
        if #available(macOS 11.0, *) {
            message = input?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        } else {
            message = input?.userInfo?["message"] as? [String: Any]
        }
        let response: [String: Any]
        do {
            guard let message, let path = BrowserNativeWire.safariSocketPath else {
                throw NSError(domain: "MacControlSafariBridge", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The Safari app-group socket is unavailable."])
            }
            let descriptor = try BrowserNativeWire.connect(to: path)
            defer { close(descriptor) }
            try BrowserNativeWire.send(message, to: descriptor)
            response = try BrowserNativeWire.receive(from: descriptor)
        } catch {
            response = ["type": "error", "message": error.localizedDescription]
        }

        let item = NSExtensionItem()
        if #available(macOS 11.0, *) {
            item.userInfo = [SFExtensionMessageKey: response]
        } else {
            item.userInfo = ["message": response]
        }
        context.completeRequest(returningItems: [item], completionHandler: nil)
    }
}
