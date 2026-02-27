import Commander
import Foundation
import Testing

@testable import IMsgCore
@testable import imsg

@Test
func reactCommandRejectsMultiCharacterEmojiInput() async {
  do {
    let path = try CommandTestDatabase.makePath()
    let values = ParsedValues(
      positional: [],
      options: ["db": [path], "chatID": ["1"], "reaction": ["🎉 party"]],
      flags: []
    )
    let runtime = RuntimeOptions(parsedValues: values)
    try await ReactCommand.run(
      values: values, runtime: runtime,
      reactionSender: { _ in }
    )
    #expect(Bool(false))
  } catch let error as IMsgError {
    switch error {
    case .invalidReaction(let value):
      #expect(value == "🎉 party")
    default:
      #expect(Bool(false))
    }
  } catch {
    #expect(Bool(false))
  }
}

@Test
func reactCommandUsesReactionSenderWithChatID() async throws {
  let path = try CommandTestDatabase.makePath()
  let values = ParsedValues(
    positional: [],
    options: ["db": [path], "chatID": ["1"], "reaction": ["like"]],
    flags: []
  )
  let runtime = RuntimeOptions(parsedValues: values)
  var capturedOptions: ReactionSendOptions?
  try await ReactCommand.run(
    values: values,
    runtime: runtime,
    reactionSender: { options in
      capturedOptions = options
    }
  )
  #expect(capturedOptions != nil)
  #expect(capturedOptions?.chatIdentifier == "iMessage;+;chat123")
  #expect(capturedOptions?.reactionType == .like)
  #expect(capturedOptions?.messageGUID == nil)
  #expect(capturedOptions?.remove == false)
}

@Test
func reactCommandPassesMessageGUID() async throws {
  let path = try CommandTestDatabase.makePath()
  let values = ParsedValues(
    positional: [],
    options: [
      "db": [path], "chatID": ["1"], "reaction": ["love"],
      "messageGUID": ["msg-guid-123"],
    ],
    flags: []
  )
  let runtime = RuntimeOptions(parsedValues: values)
  var capturedOptions: ReactionSendOptions?
  try await ReactCommand.run(
    values: values,
    runtime: runtime,
    reactionSender: { options in
      capturedOptions = options
    }
  )
  #expect(capturedOptions?.messageGUID == "msg-guid-123")
  #expect(capturedOptions?.reactionType == .love)
}

@Test
func reactCommandPassesRemoveFlag() async throws {
  let path = try CommandTestDatabase.makePath()
  let values = ParsedValues(
    positional: [],
    options: ["db": [path], "chatID": ["1"], "reaction": ["like"]],
    flags: ["remove"]
  )
  let runtime = RuntimeOptions(parsedValues: values)
  var capturedOptions: ReactionSendOptions?
  try await ReactCommand.run(
    values: values,
    runtime: runtime,
    reactionSender: { options in
      capturedOptions = options
    }
  )
  #expect(capturedOptions?.remove == true)
}

@Test
func reactCommandResolvesToRecipientWithService() async throws {
  let path = try CommandTestDatabase.makePath()
  let values = ParsedValues(
    positional: [],
    options: [
      "db": [path], "to": ["+14155551212"], "reaction": ["laugh"],
      "service": ["sms"],
    ],
    flags: []
  )
  let runtime = RuntimeOptions(parsedValues: values)
  var capturedOptions: ReactionSendOptions?
  try await ReactCommand.run(
    values: values,
    runtime: runtime,
    reactionSender: { options in
      capturedOptions = options
    }
  )
  #expect(capturedOptions?.chatIdentifier == "SMS;-;+14155551212")
  #expect(capturedOptions?.reactionType == .laugh)
}

@Test
func reactCommandDefaultsToIMessageService() async throws {
  let path = try CommandTestDatabase.makePath()
  let values = ParsedValues(
    positional: [],
    options: ["db": [path], "to": ["+14155551212"], "reaction": ["like"]],
    flags: []
  )
  let runtime = RuntimeOptions(parsedValues: values)
  var capturedOptions: ReactionSendOptions?
  try await ReactCommand.run(
    values: values,
    runtime: runtime,
    reactionSender: { options in
      capturedOptions = options
    }
  )
  #expect(capturedOptions?.chatIdentifier == "iMessage;-;+14155551212")
}

@Test
func reactCommandRejectsMissingTarget() async {
  do {
    let path = try CommandTestDatabase.makePath()
    let values = ParsedValues(
      positional: [],
      options: ["db": [path], "reaction": ["like"]],
      flags: []
    )
    let runtime = RuntimeOptions(parsedValues: values)
    try await ReactCommand.run(
      values: values, runtime: runtime,
      reactionSender: { _ in }
    )
    #expect(Bool(false))
  } catch is ParsedValuesError {
    #expect(Bool(true))
  } catch {
    #expect(Bool(false))
  }
}

@Test
func reactCommandRejectsMixedTargeting() async {
  do {
    let path = try CommandTestDatabase.makePath()
    let values = ParsedValues(
      positional: [],
      options: [
        "db": [path], "chatID": ["1"], "to": ["+14155551212"],
        "reaction": ["like"],
      ],
      flags: []
    )
    let runtime = RuntimeOptions(parsedValues: values)
    try await ReactCommand.run(
      values: values, runtime: runtime,
      reactionSender: { _ in }
    )
    #expect(Bool(false))
  } catch is ParsedValuesError {
    #expect(Bool(true))
  } catch {
    #expect(Bool(false))
  }
}

@Test
func reactCommandFallsBackToUIAutomationOnIMCoreFailure() async throws {
  let path = try CommandTestDatabase.makePath()
  let values = ParsedValues(
    positional: [],
    options: ["db": [path], "chatID": ["1"], "reaction": ["like"]],
    flags: []
  )
  let runtime = RuntimeOptions(parsedValues: values)
  var capturedScript = ""
  var capturedArguments: [String] = []
  try await ReactCommand.run(
    values: values,
    runtime: runtime,
    reactionSender: { _ in
      throw IMsgError.reactionFailed("IMCore not available")
    },
    appleScriptRunner: { source, arguments in
      capturedScript = source
      capturedArguments = arguments
    }
  )
  #expect(capturedArguments == ["iMessage;+;chat123", "Test Chat", "2"])
  #expect(capturedScript.contains("on run argv"))
  #expect(capturedScript.contains("keystroke \"f\" using command down"))
}

@Test
func reactCommandDoesNotFallbackForMessageGUID() async {
  do {
    let path = try CommandTestDatabase.makePath()
    let values = ParsedValues(
      positional: [],
      options: [
        "db": [path], "chatID": ["1"], "reaction": ["like"],
        "messageGUID": ["some-guid"],
      ],
      flags: []
    )
    let runtime = RuntimeOptions(parsedValues: values)
    try await ReactCommand.run(
      values: values,
      runtime: runtime,
      reactionSender: { _ in
        throw IMsgError.reactionFailed("IMCore not available")
      },
      appleScriptRunner: { _, _ in
        #expect(Bool(false), "Should not fallback for targeted reactions")
      }
    )
    #expect(Bool(false))
  } catch let error as IMsgError {
    switch error {
    case .reactionFailed:
      #expect(Bool(true))
    default:
      #expect(Bool(false))
    }
  } catch {
    #expect(Bool(false))
  }
}

@Test
func reactCommandDoesNotFallbackForRemove() async {
  do {
    let path = try CommandTestDatabase.makePath()
    let values = ParsedValues(
      positional: [],
      options: ["db": [path], "chatID": ["1"], "reaction": ["like"]],
      flags: ["remove"]
    )
    let runtime = RuntimeOptions(parsedValues: values)
    try await ReactCommand.run(
      values: values,
      runtime: runtime,
      reactionSender: { _ in
        throw IMsgError.reactionFailed("IMCore not available")
      },
      appleScriptRunner: { _, _ in
        #expect(Bool(false), "Should not fallback for remove")
      }
    )
    #expect(Bool(false))
  } catch let error as IMsgError {
    switch error {
    case .reactionFailed:
      #expect(Bool(true))
    default:
      #expect(Bool(false))
    }
  } catch {
    #expect(Bool(false))
  }
}

@Test
func reactCommandCustomEmojiViaUIFallback() async throws {
  let path = try CommandTestDatabase.makePath()
  let values = ParsedValues(
    positional: [],
    options: ["db": [path], "chatID": ["1"], "reaction": ["🎉"]],
    flags: []
  )
  let runtime = RuntimeOptions(parsedValues: values)
  var capturedScript = ""
  var capturedArguments: [String] = []
  try await ReactCommand.run(
    values: values,
    runtime: runtime,
    reactionSender: { _ in
      throw IMsgError.reactionFailed("IMCore not available")
    },
    appleScriptRunner: { source, arguments in
      capturedScript = source
      capturedArguments = arguments
    }
  )
  #expect(capturedArguments == ["iMessage;+;chat123", "Test Chat", "🎉"])
  #expect(capturedScript.contains("keystroke customEmoji"))
  #expect(capturedScript.contains("key code 36"))
}
