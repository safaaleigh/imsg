import Commander
import Foundation
import IMsgCore

enum ReactCommand {
  static let spec = CommandSpec(
    name: "react",
    abstract: "Send a tapback reaction to a message",
    discussion: """
      Sends a tapback reaction to a message in the specified chat.

      By default, reacts to the most recent incoming message. Use --message-guid
      to target a specific message.

      Requires Messages.app to be running. Uses the IMCore private framework
      for programmatic reactions, with UI automation fallback for standard tapbacks
      when IMCore is unavailable.

      Reaction types:
        love (❤️), like (👍), dislike (👎), laugh (😂), emphasis (‼️), question (❓)
        Or any single emoji for custom reactions (iOS 17+ / macOS 14+)
      """,
    signature: CommandSignatures.withRuntimeFlags(
      CommandSignature(
        options: CommandSignatures.baseOptions() + [
          .make(label: "chatID", names: [.long("chat-id")], help: "chat rowid to react in"),
          .make(
            label: "chatIdentifier", names: [.long("chat-identifier")],
            help: "chat identifier (e.g. iMessage;+;chat...)"),
          .make(label: "chatGUID", names: [.long("chat-guid")], help: "chat guid"),
          .make(label: "to", names: [.long("to")], help: "phone number or email"),
          .make(
            label: "reaction", names: [.long("reaction"), .short("r")],
            help: "reaction type: love, like, dislike, laugh, emphasis, question, or emoji"),
          .make(
            label: "messageGUID", names: [.long("message-guid")],
            help: "GUID of the specific message to react to (default: most recent)"),
          .make(
            label: "service", names: [.long("service")], help: "service: imessage|sms (for --to)"),
        ],
        flags: [
          .make(
            label: "remove", names: [.long("remove")],
            help: "remove the reaction instead of adding it"),
        ]
      )
    ),
    usageExamples: [
      "imsg react --chat-id 1 --reaction like",
      "imsg react --chat-id 1 -r love --message-guid ABC-123",
      "imsg react --to +14155551212 -r 🎉",
      "imsg react --chat-id 1 -r like --remove",
    ]
  ) { values, runtime in
    try await run(values: values, runtime: runtime)
  }

  static func run(
    values: ParsedValues,
    runtime: RuntimeOptions,
    storeFactory: @escaping (String) throws -> MessageStore = { try MessageStore(path: $0) },
    reactionSender: @escaping (ReactionSendOptions) throws -> Void = {
      try ReactionSender.sendReaction($0)
    },
    appleScriptRunner: @escaping (String, [String]) throws -> Void = { source, arguments in
      try runAppleScript(source, arguments: arguments)
    }
  ) async throws {
    guard let reactionString = values.option("reaction") else {
      throw ParsedValuesError.missingOption("reaction")
    }
    guard let reactionType = ReactionType.parse(reactionString) else {
      throw IMsgError.invalidReaction(reactionString)
    }
    if case .custom(let emoji) = reactionType, !isSingleEmoji(emoji) {
      throw IMsgError.invalidReaction(reactionString)
    }

    let dbPath = values.option("db") ?? MessageStore.defaultPath
    let messageGUID = values.option("messageGUID")
    let remove = values.flag("remove")

    let input = ChatTargetInput(
      recipient: values.option("to") ?? "",
      chatID: values.optionInt64("chatID"),
      chatIdentifier: values.option("chatIdentifier") ?? "",
      chatGUID: values.option("chatGUID") ?? ""
    )

    // Require at least one chat targeting option
    if !input.hasChatTarget && input.recipient.isEmpty {
      throw ParsedValuesError.missingOption("chat-id, chat-identifier, chat-guid, or to")
    }
    // Don't allow mixing --to with chat-* options
    if input.hasChatTarget && !input.recipient.isEmpty {
      throw ParsedValuesError.invalidOption("to")
    }

    let store = try storeFactory(dbPath)

    // Resolve the chat identifier for IMCore
    let chatIdentifier: String
    if input.hasChatTarget {
      let resolvedTarget = try await ChatTargetResolver.resolveChatTarget(
        input: input,
        lookupChat: { chatID in try store.chatInfo(chatID: chatID) },
        unknownChatError: { chatID in IMsgError.chatNotFound(chatID: chatID) }
      )
      guard let preferred = resolvedTarget.preferredIdentifier else {
        throw IMsgError.invalidChatTarget("Missing chat identifier or guid")
      }
      chatIdentifier = preferred
    } else {
      // Direct recipient: build chat identifier from --to + --service
      let serviceRaw = values.option("service") ?? "imessage"
      chatIdentifier = try ChatTargetResolver.directTypingIdentifier(
        recipient: input.recipient,
        serviceRaw: serviceRaw,
        invalidServiceError: { _ in IMsgError.invalidService(serviceRaw) }
      )
    }

    // Try IMCore-based reaction sender first
    do {
      try reactionSender(
        ReactionSendOptions(
          chatIdentifier: chatIdentifier,
          reactionType: reactionType,
          messageGUID: messageGUID,
          remove: remove
        )
      )
    } catch {
      // If we have a specific message-guid, we can't fallback to UI automation
      if messageGUID != nil {
        throw error
      }
      // If removing, we can't fallback to UI automation
      if remove {
        throw error
      }

      // Fallback: use UI automation for standard tapbacks on most recent message
      // This requires --chat-id to look up chat info for the UI automation approach
      guard let chatID = values.optionInt64("chatID") else {
        throw error
      }
      guard let chatInfo = try store.chatInfo(chatID: chatID) else {
        throw IMsgError.chatNotFound(chatID: chatID)
      }

      let chatLookup = preferredChatLookup(chatInfo: chatInfo)
      try sendReactionViaUI(
        reactionType: reactionType,
        chatGUID: chatInfo.guid,
        chatLookup: chatLookup,
        appleScriptRunner: appleScriptRunner
      )
    }

    let action = remove ? "Removed" : "Sent"
    if runtime.jsonOutput {
      let result = ReactResult(
        success: true,
        chatIdentifier: chatIdentifier,
        reactionType: reactionType.name,
        reactionEmoji: reactionType.emoji,
        messageGUID: messageGUID,
        removed: remove
      )
      try JSONLines.print(result)
    } else {
      let target = messageGUID.map { " on message \($0)" } ?? ""
      print("\(action) \(reactionType.emoji) reaction\(target)")
    }
  }

  // MARK: - UI Automation Fallback

  private static func sendReactionViaUI(
    reactionType: ReactionType,
    chatGUID: String,
    chatLookup: String,
    appleScriptRunner: @escaping (String, [String]) throws -> Void
  ) throws {
    let keyNumber: Int
    switch reactionType {
    case .love: keyNumber = 1
    case .like: keyNumber = 2
    case .dislike: keyNumber = 3
    case .laugh: keyNumber = 4
    case .emphasis: keyNumber = 5
    case .question: keyNumber = 6
    case .custom:
      let script = """
        on run argv
          set chatGUID to item 1 of argv
          set chatLookup to item 2 of argv
          set customEmoji to item 3 of argv

          tell application "Messages"
            activate
            set targetChat to chat id chatGUID
          end tell

          delay 0.3

          tell application "System Events"
            tell process "Messages"
              keystroke "f" using command down
              delay 0.15
              keystroke "a" using command down
              keystroke chatLookup
              delay 0.25
              key code 36
              delay 0.35
              keystroke "t" using command down
              delay 0.2
              keystroke customEmoji
              delay 0.1
              key code 36
            end tell
          end tell
        end run
        """
      try appleScriptRunner(script, [chatGUID, chatLookup, reactionType.emoji])
      return
    }

    let script = """
      on run argv
        set chatGUID to item 1 of argv
        set chatLookup to item 2 of argv
        set reactionKey to item 3 of argv

        tell application "Messages"
          activate
          set targetChat to chat id chatGUID
        end tell

        delay 0.3

        tell application "System Events"
          tell process "Messages"
            keystroke "f" using command down
            delay 0.15
            keystroke "a" using command down
            keystroke chatLookup
            delay 0.25
            key code 36
            delay 0.35
            keystroke "t" using command down
            delay 0.2
            keystroke reactionKey
          end tell
        end tell
      end run
      """
    try appleScriptRunner(script, [chatGUID, chatLookup, "\(keyNumber)"])
  }

  private static func preferredChatLookup(chatInfo: ChatInfo) -> String {
    let preferred = chatInfo.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !preferred.isEmpty {
      return preferred
    }
    let identifier = chatInfo.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
    if !identifier.isEmpty {
      return identifier
    }
    return chatInfo.guid
  }

  private static func isSingleEmoji(_ value: String) -> Bool {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count == 1 else { return false }
    guard let scalar = trimmed.unicodeScalars.first else { return false }
    return scalar.properties.isEmoji || scalar.properties.isEmojiPresentation
  }

  static func runAppleScript(_ source: String, arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-l", "AppleScript", "-"] + arguments

    let stdinPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardInput = stdinPipe
    process.standardError = stderrPipe

    try process.run()
    if let data = source.data(using: .utf8) {
      stdinPipe.fileHandleForWriting.write(data)
    }
    stdinPipe.fileHandleForWriting.closeFile()
    process.waitUntilExit()

    if process.terminationStatus != 0 {
      let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
      let message = String(data: data, encoding: .utf8) ?? "Unknown AppleScript error"
      throw IMsgError.appleScriptFailure(message.trimmingCharacters(in: .whitespacesAndNewlines))
    }
  }
}

struct ReactResult: Codable {
  let success: Bool
  let chatIdentifier: String
  let reactionType: String
  let reactionEmoji: String
  let messageGUID: String?
  let removed: Bool

  enum CodingKeys: String, CodingKey {
    case success
    case chatIdentifier = "chat_identifier"
    case reactionType = "reaction_type"
    case reactionEmoji = "reaction_emoji"
    case messageGUID = "message_guid"
    case removed
  }
}
