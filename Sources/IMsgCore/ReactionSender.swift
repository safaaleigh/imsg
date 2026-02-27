import Foundation

/// Options for sending a tapback reaction.
public struct ReactionSendOptions: Sendable {
  public let chatIdentifier: String
  public let reactionType: ReactionType
  public let messageGUID: String?
  public let remove: Bool

  public init(
    chatIdentifier: String,
    reactionType: ReactionType,
    messageGUID: String? = nil,
    remove: Bool = false
  ) {
    self.chatIdentifier = chatIdentifier
    self.reactionType = reactionType
    self.messageGUID = messageGUID
    self.remove = remove
  }
}

/// Sends tapback reactions via the IMCore private framework.
///
/// Uses runtime `dlopen` to load IMCore — the same pattern as `TypingIndicator`.
/// When a `messageGUID` is provided, targets that specific message; otherwise
/// reacts to the most recent message in the chat.
///
/// Requires macOS 14+, Messages.app signed in, and an existing conversation.
public struct ReactionSender: Sendable {
  private static let daemonConnectionTracker = DaemonConnectionTracker()

  /// Send (or remove) a tapback reaction.
  /// - Parameter options: The reaction details including chat, type, and optional message target.
  /// - Throws: `IMsgError.reactionFailed` if IMCore is unavailable or the chat/message not found.
  public static func sendReaction(_ options: ReactionSendOptions) throws {
    let frameworkPath = "/System/Library/PrivateFrameworks/IMCore.framework/IMCore"
    guard dlopen(frameworkPath, RTLD_LAZY) != nil else {
      let error = String(cString: dlerror())
      throw IMsgError.reactionFailed(
        "Failed to load IMCore framework: \(error)")
    }

    try ensureDaemonConnection()
    let chat = try lookupChat(identifier: options.chatIdentifier)

    let chatItem = try lookupChatItem(
      in: chat,
      messageGUID: options.messageGUID
    )

    let associatedType =
      options.remove
      ? options.reactionType.removalAssociatedMessageType
      : options.reactionType.associatedMessageType

    try sendAcknowledgment(
      chat: chat,
      chatItem: chatItem,
      associatedType: associatedType,
      reactionType: options.reactionType
    )
  }

  // MARK: - Private

  private static func sendAcknowledgment(
    chat: NSObject,
    chatItem: NSObject,
    associatedType: Int,
    reactionType: ReactionType
  ) throws {
    // For custom emoji reactions (type 2006/3006), use sendMessageAcknowledgment:forChatItem:withMessageSummaryInfo:
    if reactionType.isCustom {
      let selector = sel_registerName(
        "sendMessageAcknowledgment:forChatItem:withMessageSummaryInfo:")
      if chat.responds(to: selector) {
        let summaryInfo: NSDictionary = ["amc": 1, "ams": reactionType.emoji]
        let impl = method_getImplementation(
          class_getInstanceMethod(object_getClass(chat), selector)!)
        typealias AckFunc = @convention(c) (
          AnyObject, Selector, Int, AnyObject, AnyObject
        ) -> Void
        let ackFunc = unsafeBitCast(impl, to: AckFunc.self)
        ackFunc(chat, selector, associatedType, chatItem, summaryInfo)
        return
      }
    }

    // Standard tapback: sendMessageAcknowledgment:forChatItem:
    let selector = sel_registerName("sendMessageAcknowledgment:forChatItem:")
    guard let method = class_getInstanceMethod(object_getClass(chat), selector) else {
      throw IMsgError.reactionFailed(
        "sendMessageAcknowledgment:forChatItem: method not found on IMChat")
    }
    let impl = method_getImplementation(method)

    typealias AckFunc = @convention(c) (AnyObject, Selector, Int, AnyObject) -> Void
    let ackFunc = unsafeBitCast(impl, to: AckFunc.self)
    ackFunc(chat, selector, associatedType, chatItem)
  }

  private static func lookupChatItem(
    in chat: NSObject,
    messageGUID: String?
  ) throws -> NSObject {
    if let guid = messageGUID, !guid.isEmpty {
      return try findChatItemByGUID(in: chat, guid: guid)
    }
    return try findLastIncomingChatItem(in: chat)
  }

  private static func findChatItemByGUID(in chat: NSObject, guid: String) throws -> NSObject {
    // Try existingChatItemWithGUID: first
    let guidSel = sel_registerName("existingChatItemWithGUID:")
    if chat.responds(to: guidSel) {
      if let item = chat.perform(guidSel, with: guid)?.takeUnretainedValue() as? NSObject {
        return item
      }
    }

    // Fallback: search through chat items
    let itemsSel = sel_registerName("chatItems")
    if chat.responds(to: itemsSel),
      let items = chat.perform(itemsSel)?.takeUnretainedValue() as? [NSObject]
    {
      let itemGuidSel = sel_registerName("guid")
      for item in items.reversed() {
        if item.responds(to: itemGuidSel),
          let itemGUID = item.perform(itemGuidSel)?.takeUnretainedValue() as? String,
          itemGUID == guid
        {
          return item
        }
      }
    }

    throw IMsgError.reactionFailed(
      "Message not found with GUID: \(guid). "
        + "The message may be too old to be in the active chat items.")
  }

  private static func findLastIncomingChatItem(in chat: NSObject) throws -> NSObject {
    let itemsSel = sel_registerName("chatItems")
    guard chat.responds(to: itemsSel),
      let items = chat.perform(itemsSel)?.takeUnretainedValue() as? [NSObject]
    else {
      throw IMsgError.reactionFailed("Unable to get chat items from IMChat")
    }

    let isFromMeSel = sel_registerName("isFromMe")
    // Walk backwards to find the last incoming message item (not a status/typing item)
    for item in items.reversed() {
      let className = String(describing: type(of: item))
      // Only consider actual message items, not status/typing/date items
      guard className.contains("Message") || className.contains("message") else {
        continue
      }
      if item.responds(to: isFromMeSel) {
        let result = item.perform(isFromMeSel)
        let isFromMe = Int(bitPattern: result?.toOpaque()) != 0
        if !isFromMe {
          return item
        }
      }
    }

    // If no incoming message found, use the last message item
    for item in items.reversed() {
      let className = String(describing: type(of: item))
      if className.contains("Message") || className.contains("message") {
        return item
      }
    }

    throw IMsgError.reactionFailed(
      "No messages found in chat to react to.")
  }

  private static func ensureDaemonConnection() throws {
    guard let controllerClass = objc_getClass("IMDaemonController") as? NSObject.Type else {
      throw IMsgError.reactionFailed("IMDaemonController class not found")
    }

    let sharedSel = sel_registerName("sharedInstance")
    guard controllerClass.responds(to: sharedSel) else {
      throw IMsgError.reactionFailed("IMDaemonController.sharedInstance not available")
    }

    guard let controller = controllerClass.perform(sharedSel)?.takeUnretainedValue() else {
      throw IMsgError.reactionFailed("Failed to get IMDaemonController shared instance")
    }

    if hasLiveDaemonConnection(controller) {
      daemonConnectionTracker.lock.lock()
      daemonConnectionTracker.hasAttemptedConnection = true
      daemonConnectionTracker.lock.unlock()
      return
    }

    daemonConnectionTracker.lock.lock()
    let shouldAttemptConnection = !daemonConnectionTracker.hasAttemptedConnection
    if shouldAttemptConnection {
      daemonConnectionTracker.hasAttemptedConnection = true
    }
    daemonConnectionTracker.lock.unlock()
    if !shouldAttemptConnection { return }

    let connectSel = sel_registerName("connectToDaemon")
    if controller.responds(to: connectSel) {
      _ = controller.perform(connectSel)
    }
  }

  private static func hasLiveDaemonConnection(_ controller: AnyObject) -> Bool {
    let isConnectedSel = sel_registerName("isConnected")
    guard controller.responds(to: isConnectedSel) else { return false }
    guard let value = controller.perform(isConnectedSel)?.takeUnretainedValue() else {
      return false
    }
    if let number = value as? NSNumber {
      return number.boolValue
    }
    return false
  }

  private static func lookupChat(identifier: String) throws -> NSObject {
    guard let registryClass = objc_getClass("IMChatRegistry") as? NSObject.Type else {
      throw IMsgError.reactionFailed("IMChatRegistry class not found")
    }

    let sharedSel = sel_registerName("sharedInstance")
    guard registryClass.responds(to: sharedSel) else {
      throw IMsgError.reactionFailed("IMChatRegistry.sharedInstance not available")
    }

    guard let registry = registryClass.perform(sharedSel)?.takeUnretainedValue() as? NSObject
    else {
      throw IMsgError.reactionFailed("Failed to get IMChatRegistry shared instance")
    }

    let guidSel = sel_registerName("existingChatWithGUID:")
    if registry.responds(to: guidSel) {
      if let chat = registry.perform(guidSel, with: identifier)?.takeUnretainedValue() as? NSObject
      {
        return chat
      }
    }

    let identSel = sel_registerName("existingChatWithChatIdentifier:")
    if registry.responds(to: identSel) {
      if let chat = registry.perform(identSel, with: identifier)?.takeUnretainedValue() as? NSObject
      {
        return chat
      }
    }

    throw IMsgError.reactionFailed(
      "Chat not found for identifier: \(identifier). "
        + "Make sure Messages.app has an active conversation with this contact.")
  }
}

private final class DaemonConnectionTracker: @unchecked Sendable {
  let lock = NSLock()
  var hasAttemptedConnection = false
}
