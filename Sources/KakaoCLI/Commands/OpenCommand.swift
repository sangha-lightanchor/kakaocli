import ArgumentParser
import Foundation
import KakaoCore

/// Shared by `open` and `send --open-if-needed`.
func openRoom(
    destination: SendDestination,
    database: DatabaseOptions
) async throws -> RoomWarmupReceipt {
    let connection = serviceConnection()
    if !database.usesOverride, connection.isAvailable {
        try requireCurrentService(connection)
        return try connection.call(
            LocalServiceRequest(method: "open_v1", destination: destination),
            as: RoomWarmupReceipt.self
        )
    }
    return try await liveClient(database).open(destination: destination)
}

/// Shared by `close` and `send --open-if-needed`.
func closeOpenedRoom(
    destination: SendDestination,
    database: DatabaseOptions
) async throws {
    let connection = serviceConnection()
    if !database.usesOverride, connection.isAvailable {
        try requireCurrentService(connection)
        _ = try connection.call(
            LocalServiceRequest(method: "close_v1", destination: destination),
            as: [String: Bool].self
        )
        return
    }
    try await liveClient(database).closeOpened(destination: destination)
}

struct OpenCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "open",
        abstract: "Open one exact chat-ID room in the background without composing or sending",
        discussion: """
            An already-open room is reused without touching KakaoTalk. A closed \
            room is opened without ever bringing KakaoTalk to the front: the \
            exact database-resolved chat row is selected and entered in the \
            background. The room window is moved to the screen corner the \
            moment it exists, so it is not drawn where you are working; \
            `kakaocli close` closes it again. Fails if KakaoTalk is the \
            application in use or the screen is locked.
            """
    )

    @Option(name: .long, help: "Exact chat ID")
    var chatId: Int64?

    @Flag(name: [.customLong("self")], help: "Open self-chat")
    var selfChat = false

    @Flag(name: .long, help: "Output JSON")
    var json = false

    @OptionGroup var database: DatabaseOptions

    mutating func run() async throws {
        guard (chatId != nil) != selfChat else {
            throw ValidationError("Specify exactly one of --chat-id or --self")
        }
        if let chatId, chatId <= 0 { throw ValidationError("--chat-id must be positive") }
        let destination: SendDestination = selfChat
            ? .selfChat
            : .chatID(ChatID(rawValue: chatId!))
        let receipt = try await openRoom(destination: destination, database: database)
        if json { try JSONOutput.print(receipt) }
        else {
            print("\(receipt.status.rawValue) chat_id=\(receipt.chatID)")
        }
    }
}

struct CloseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "close",
        abstract: "Close one exact, empty chat-ID room window in the background",
        discussion: """
            Closes the room `open` left open. A room holding unsent text is \
            left open.
            """
    )

    @Option(name: .long, help: "Exact chat ID")
    var chatId: Int64?

    @Flag(name: [.customLong("self")], help: "Close self-chat")
    var selfChat = false

    @OptionGroup var database: DatabaseOptions

    mutating func run() async throws {
        guard (chatId != nil) != selfChat else {
            throw ValidationError("Specify exactly one of --chat-id or --self")
        }
        if let chatId, chatId <= 0 { throw ValidationError("--chat-id must be positive") }
        let destination: SendDestination = selfChat
            ? .selfChat
            : .chatID(ChatID(rawValue: chatId!))
        try await closeOpenedRoom(destination: destination, database: database)
        print("closed destination=\(selfChat ? "self" : "chat:\(chatId!)")")
    }
}
