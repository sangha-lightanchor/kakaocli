import CryptoKit
import Foundation

public final class SafeSendCoordinator: @unchecked Sendable {
    private let database: KakaoDatabaseAccess
    private let state: SendStateStoring
    private let ui: KakaoSendUI
    private let roomPreparer: KakaoRoomPreparing?
    private let roomOpener: KakaoRoomOpening?
    private let transactionLock: SendTransactionLocking
    private let confirmationAttempts: Int
    private let confirmationDelay: TimeInterval

    public init(
        database: KakaoDatabaseAccess,
        state: SendStateStoring,
        ui: KakaoSendUI,
        roomPreparer: KakaoRoomPreparing? = nil,
        roomOpener: KakaoRoomOpening? = nil,
        transactionLock: SendTransactionLocking,
        confirmationAttempts: Int = 120,
        confirmationDelay: TimeInterval = 0.1
    ) {
        self.database = database
        self.state = state
        self.ui = ui
        // Existing callers that pass a dual-purpose transport keep automatic
        // already-open-room binding without adopting a new initializer argument.
        self.roomPreparer = roomPreparer ?? (ui as? KakaoRoomPreparing)
        // Opening is never implied: only an explicit opener can activate or
        // navigate KakaoTalk, and only through `open(_:)`.
        self.roomOpener = roomOpener
        self.transactionLock = transactionLock
        self.confirmationAttempts = max(1, confirmationAttempts)
        self.confirmationDelay = max(0, confirmationDelay)
    }

    public func send(_ request: SendRequest) throws -> SendReceipt {
        try KakaoLimits.validateSendBody(request.body)
        let bodyData = Data(request.body.utf8)
        let bodyHash = SHA256.hash(data: bodyData).map { String(format: "%02x", $0) }.joined()

        try transactionLock.lock()
        defer { transactionLock.unlock() }

        if let stored = try state.sendAttempt(requestID: request.requestID) {
            guard stored.destinationKey == request.destination.storageKey,
                  stored.bodySHA256 == bodyHash else {
                throw KakaoClientError.requestIDConflict(request.requestID)
            }
            if stored.receipt.status == .unknown,
               let storedBody = stored.body,
               let storedHighWatermark = stored.highWatermark,
               let logID = try database.confirmedOutgoing(
                   chatID: stored.receipt.chatID,
                   body: storedBody,
                   after: storedHighWatermark
               ) {
                let confirmed = SendReceipt(
                    requestID: request.requestID,
                    chatID: stored.receipt.chatID,
                    logID: logID,
                    status: .confirmed
                )
                let claimed = try state.claimConfirmedSendAttempt(
                    destinationKey: stored.destinationKey,
                    bodySHA256: stored.bodySHA256,
                    body: storedBody,
                    highWatermark: storedHighWatermark,
                    receipt: confirmed
                )
                return claimed ? confirmed : stored.receipt
            }
            return stored.receipt
        }

        let initialChat = try resolveVerifiedChat(request.destination)
        if let roomPreparer {
            do {
                _ = try roomPreparer.prepare(chat: initialChat)
            } catch let error as SendUIError {
                switch error {
                case .needsUserOpen(let message):
                    throw KakaoClientError.needsUserOpen(message)
                case .preconditionFailed, .outcomeUnknown:
                    throw KakaoClientError.uiPrecondition(error.description)
                }
            } catch {
                throw KakaoClientError.uiPrecondition(
                    "Room binding failed before any message was composed or sent"
                )
            }
        }
        let chat = try resolveVerifiedChat(request.destination)
        guard hasSameUIIdentity(chat, initialChat) else {
            throw KakaoClientError.uiPrecondition(
                "The destination database identity changed during room binding"
            )
        }

        let highWatermark = try database.maxLogID(chatID: chat.id)
        let provisional = SendReceipt(
            requestID: request.requestID,
            chatID: chat.id,
            logID: nil,
            status: .unknown
        )
        // Reserve the request before the irreversible UI action. If the
        // process dies after this point, replay returns unknown instead of
        // risking a duplicate message.
        try state.saveSendAttempt(
            destinationKey: request.destination.storageKey,
            bodySHA256: bodyHash,
            body: bodyData,
            highWatermark: highWatermark,
            receipt: provisional
        )
        do {
            if let recheckingUI = ui as? KakaoIdentityRecheckingSendUI {
                try recheckingUI.submit(chat: chat, body: request.body) { [self] in
                    let current = try resolveVerifiedChat(request.destination)
                    guard hasSameUIIdentity(current, chat) else {
                        throw KakaoClientError.uiPrecondition(
                            "The destination database identity changed before Send"
                        )
                    }
                }
            } else {
                try ui.submit(chat: chat, body: request.body)
            }
        } catch let error as SendUIError {
            switch error {
            case .needsUserOpen(let message):
                try state.removeSendAttempt(requestID: request.requestID)
                throw KakaoClientError.needsUserOpen(message)
            case .preconditionFailed(let message):
                // SafeKakaoSender guarantees that this case occurs before a
                // submit action and clears any text it composed.
                try state.removeSendAttempt(requestID: request.requestID)
                throw KakaoClientError.uiPrecondition(message)
            case .outcomeUnknown:
                // Invoking the UI control may have succeeded even when the AX
                // call could not acknowledge it. Confirmation is read-only and
                // must still run; it never retries the UI action.
                break
            }
        } catch {
            // Once the reservation exists, an unclassified transport error
            // cannot prove that no action occurred. Continue confirmation and
            // conservatively keep `unknown`; never expose a retry-safe error.
        }

        for attempt in 0..<confirmationAttempts {
            do {
                if let logID = try database.confirmedOutgoing(
                    chatID: chat.id,
                    body: bodyData,
                    after: highWatermark
                ) {
                    let receipt = SendReceipt(
                        requestID: request.requestID,
                        chatID: chat.id,
                        logID: logID,
                        status: .confirmed
                    )
                    let claimed = try state.claimConfirmedSendAttempt(
                        destinationKey: request.destination.storageKey,
                        bodySHA256: bodyHash,
                        body: bodyData,
                        highWatermark: highWatermark,
                        receipt: receipt
                    )
                    // Another request ID already owning this exact log row
                    // makes attribution ambiguous. Never claim it or retry UI.
                    return claimed ? receipt : provisional
                }
            } catch {
                // A read or receipt-upgrade failure after the UI action has an
                // unknown outcome. The durable reservation blocks UI replay.
                return provisional
            }
            if attempt + 1 < confirmationAttempts, confirmationDelay > 0 {
                Thread.sleep(forTimeInterval: confirmationDelay)
            }
        }
        return provisional
    }

    public func warmup(_ destination: SendDestination) throws -> RoomWarmupReceipt {
        try transactionLock.lock()
        defer { transactionLock.unlock() }

        let chat = try resolveVerifiedChat(destination)
        guard let roomPreparer else {
            throw KakaoClientError.uiPrecondition("This client has no open-room binding transport")
        }
        do {
            let status = try roomPreparer.prepare(chat: chat)
            let current = try resolveVerifiedChat(destination)
            guard hasSameUIIdentity(current, chat) else {
                throw KakaoClientError.uiPrecondition(
                    "The destination database identity changed during room binding"
                )
            }
            return RoomWarmupReceipt(chatID: current.id, status: status)
        } catch let error as SendUIError {
            switch error {
            case .needsUserOpen(let message):
                throw KakaoClientError.needsUserOpen(message)
            case .preconditionFailed, .outcomeUnknown:
                throw KakaoClientError.uiPrecondition(error.description)
            }
        } catch {
            throw KakaoClientError.uiPrecondition(
                "Room binding failed before any message was composed or sent"
            )
        }
    }

    /// Explicitly open one exact room so a later `send` can bind it. This is
    /// the only path that may navigate KakaoTalk, and it never activates it;
    /// it receives no message bytes, reserves no request, and never invokes a
    /// Send control.
    public func open(_ destination: SendDestination) throws -> RoomWarmupReceipt {
        try transactionLock.lock()
        defer { transactionLock.unlock() }

        let chat = try resolveVerifiedChat(destination)
        guard let roomOpener else {
            throw KakaoClientError.uiPrecondition("This client has no room-opening transport")
        }
        return try mappingOpenErrors {
            // An already-open room needs no opener: the inspection-only
            // binding proves it without touching KakaoTalk.
            var outcome = RoomOpenOutcome(status: .alreadyOpen)
            do {
                if let roomPreparer {
                    _ = try roomPreparer.prepare(chat: chat)
                } else {
                    outcome = try roomOpener.open(chat: chat)
                }
            } catch SendUIError.needsUserOpen {
                outcome = try roomOpener.open(chat: chat)
            }
            let current = try resolveVerifiedChat(destination)
            guard hasSameUIIdentity(current, chat) else {
                throw KakaoClientError.uiPrecondition(
                    "The destination database identity changed during room opening"
                )
            }
            return RoomWarmupReceipt(
                chatID: current.id,
                status: outcome.status,
                hidApplication: outcome.hidApplication
            )
        }
    }

    /// Undo what `open` left behind. Closing is limited to the one exact,
    /// empty room window; no message bytes are involved.
    public func finishOpen(
        _ destination: SendDestination,
        closeRoom: Bool,
        unhide: Bool
    ) throws {
        try transactionLock.lock()
        defer { transactionLock.unlock() }

        let chat = try resolveVerifiedChat(destination)
        guard let roomOpener else {
            throw KakaoClientError.uiPrecondition("This client has no room-opening transport")
        }
        try mappingOpenErrors {
            try roomOpener.finish(chat: chat, closeRoom: closeRoom, unhide: unhide)
        }
    }

    private func mappingOpenErrors<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as SendUIError {
            switch error {
            case .needsUserOpen(let message):
                throw KakaoClientError.needsUserOpen(message)
            case .preconditionFailed, .outcomeUnknown:
                throw KakaoClientError.uiPrecondition(error.description)
            }
        } catch let error as KakaoClientError {
            throw error
        } catch {
            throw KakaoClientError.uiPrecondition(
                "Room opening failed before any message was composed or sent"
            )
        }
    }

    private func resolveVerifiedChat(_ destination: SendDestination) throws -> Chat {
        let chat: Chat
        switch destination {
        case .chatID(let id):
            guard let resolved = try database.chat(id: id) else {
                throw KakaoClientError.chatNotFound(id)
            }
            chat = resolved
        case .selfChat:
            guard let resolved = try database.selfChat() else {
                throw KakaoClientError.selfChatNotFound
            }
            chat = resolved
        }
        guard chat.displayName != "(unknown)" else {
            throw KakaoClientError.uiPrecondition("Chat ID \(chat.id) has no provable UI identity")
        }
        guard try database.chatUIIdentityCount(displayName: chat.displayName) == 1 else {
            throw KakaoClientError.uiPrecondition(
                "Chat ID \(chat.id) does not have a database-unique UI identity"
            )
        }
        return chat
    }

    private func hasSameUIIdentity(_ lhs: Chat, _ rhs: Chat) -> Bool {
        lhs.id == rhs.id
            && lhs.displayName == rhs.displayName
            && lhs.type == rhs.type
            && lhs.isSelfChat == rhs.isSelfChat
    }
}
