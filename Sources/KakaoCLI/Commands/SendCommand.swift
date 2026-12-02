import ArgumentParser
import Foundation
import KakaoCore

struct SendCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send",
        abstract: "Safely send stdin through one exact room (already open, or opened with --open-if-needed)"
    )

    @Option(name: .long, help: "Exact chat ID")
    var chatId: Int64?

    @Flag(name: [.customLong("self")], help: "Send to self-chat")
    var selfChat = false

    @Flag(name: .long, help: "Read message bytes from stdin (the default and only input mode)")
    var stdin = false

    @Option(name: .long, help: "Caller-supplied UUID used for durable idempotency")
    var requestId: String

    @Flag(name: .long, help: "Output JSON")
    var json = false

    @Flag(name: .long, help: "Validate and describe the request without sending")
    var dryRun = false

    @Flag(
        name: .long,
        help: "Open the exact room in the background first if it is closed, and close it again after a confirmed send"
    )
    var openIfNeeded = false

    @OptionGroup var database: DatabaseOptions

    mutating func run() async throws {
        guard (chatId != nil) != selfChat else {
            throw ValidationError("Specify exactly one of --chat-id or --self")
        }
        guard let requestUUID = UUID(uuidString: requestId) else {
            throw ValidationError("--request-id must be a UUID")
        }
        if let chatId, chatId <= 0 { throw ValidationError("--chat-id must be positive") }
        let data = try readBoundedStdin(
            maximumBytes: KakaoLimits.maximumSendBodyBytes,
            label: "message stdin"
        )
        guard let body = String(data: data, encoding: .utf8) else {
            throw ValidationError("stdin must be valid UTF-8")
        }
        try KakaoLimits.validateSendBody(body)
        let destination: SendDestination = selfChat
            ? .selfChat
            : .chatID(ChatID(rawValue: chatId!))
        let request = SendRequest(requestID: requestUUID, destination: destination, body: body)

        if dryRun {
            struct DryRun: Encodable { let requestID: UUID; let destination: String; let bytes: Int }
            let summary = DryRun(
                requestID: requestUUID,
                destination: selfChat ? "self" : "chat:\(chatId!)",
                bytes: data.count
            )
            if json { try JSONOutput.print(summary) }
            else { print("DRY RUN request_id=\(requestUUID.uuidString) destination=\(summary.destination) bytes=\(data.count)") }
            return
        }

        var opened: RoomWarmupReceipt?
        if openIfNeeded {
            // Opening is a separate, message-free phase. The send below still
            // binds and re-verifies the exact room before composing anything.
            opened = try await openRoom(destination: destination, database: database)
        }

        let receipt: SendReceipt
        do {
            let connection = serviceConnection()
            if !database.usesOverride, connection.isAvailable {
                try requireCurrentService(connection)
                receipt = try connection.call(
                    LocalServiceRequest(method: "send_v2", sendRequest: request),
                    as: SendReceipt.self
                )
            } else {
                receipt = try await liveClient(database).send(request)
            }
        } catch {
            await putBack(opened, destination: destination)
            throw error
        }
        await putBack(opened, destination: destination)
        if json { try JSONOutput.print(receipt) }
        else {
            let log = receipt.logID.map(String.init) ?? "null"
            print("\(receipt.status.rawValue) request_id=\(receipt.requestID.uuidString) chat_id=\(receipt.chatID) log_id=\(log)")
        }
    }

    /// Close the room this run opened (only while its composer is empty) and
    /// show a KakaoTalk that opening hid. Cleanup never changes the send
    /// result; a failure is only reported.
    private func putBack(_ opened: RoomWarmupReceipt?, destination: SendDestination) async {
        guard let opened else { return }
        let closeRoom = opened.status == .opened
        guard closeRoom || opened.hidApplication else { return }
        do {
            try await finishOpenRoom(
                destination: destination,
                closeRoom: closeRoom,
                unhide: opened.hidApplication,
                database: database
            )
        } catch {
            FileHandle.standardError.write(
                Data("warning: the opened room was not put back: \(error)\n".utf8)
            )
        }
    }
}
