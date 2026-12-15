import SafariServices

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let reply: ([String:Any]?) -> Void = { payload in
            let item = NSExtensionItem()
            item.userInfo = [SFExtensionMessageKey: payload ?? ["active":false]]
            context.completeRequest(returningItems: [item])
        }
        guard let item = context.inputItems.first as? NSExtensionItem,
              let message = item.userInfo?[SFExtensionMessageKey] as? [String:Any],
              message["action"] as? String == "current",
              let ticket = LocalCaptionAccess.read(), let query = CaptionQuery(ticket) else {
            reply(nil)
            return
        }
        query.request { payload in
            if let payload { reply(payload); return }
            // A short transport failure is recoverable only while this exact
            // capability is still active. Never retry into a new capture.
            if let current = LocalCaptionAccess.read(),
               current.port == ticket.port && current.secret == ticket.secret {
                reply(["retry":true])
            } else {
                reply(nil)
            }
        }
    }
}
