import AppKit
import ApplicationServices
import Foundation

/// Evidence that a Return key delivered to KakaoTalk can only enter the one
/// exact database-resolved chat row.
struct RoomEntryEvidence: Sendable {
    let kakaoIsActive: Bool
    let foregroundElsewhere: Bool
    let focusedWindowIsMain: Bool
    let focusedElementIsChatList: Bool
    let matchingRowCount: Int
    let selectedRowCount: Int
    let selectedRowIsTarget: Bool
    let selectedRowNameIsExact: Bool
}

struct OpenedRoomEvidence: Sendable {
    let newWindowCount: Int
    let isVerifiedRoom: Bool
    let exactTitle: Bool
    let composerCount: Int
    let kakaoIsActive: Bool
    let foregroundElsewhere: Bool
}

enum BackgroundRoomOpenValidator {
    static func canEnterRow(_ evidence: RoomEntryEvidence) -> Bool {
        !evidence.kakaoIsActive
            && evidence.foregroundElsewhere
            && evidence.focusedWindowIsMain
            && evidence.focusedElementIsChatList
            && evidence.matchingRowCount == 1
            && evidence.selectedRowCount == 1
            && evidence.selectedRowIsTarget
            && evidence.selectedRowNameIsExact
    }

    /// Which proof was missing, without any chat content.
    static func describe(_ evidence: RoomEntryEvidence) -> String {
        [
            "kakaoActive=\(evidence.kakaoIsActive)",
            "foregroundElsewhere=\(evidence.foregroundElsewhere)",
            "mainWindowFocused=\(evidence.focusedWindowIsMain)",
            "chatListFocused=\(evidence.focusedElementIsChatList)",
            "matchingRows=\(evidence.matchingRowCount)",
            "selectedRows=\(evidence.selectedRowCount)",
            "selectedIsTarget=\(evidence.selectedRowIsTarget)",
            "selectedNameExact=\(evidence.selectedRowNameIsExact)",
        ].joined(separator: ", ")
    }

    /// Which proof was missing, without any chat content.
    static func describe(_ evidence: OpenedRoomEvidence) -> String {
        [
            "newWindows=\(evidence.newWindowCount)",
            "verifiedRoom=\(evidence.isVerifiedRoom)",
            "exactTitle=\(evidence.exactTitle)",
            "composers=\(evidence.composerCount)",
            "kakaoActive=\(evidence.kakaoIsActive)",
            "foregroundElsewhere=\(evidence.foregroundElsewhere)",
        ].joined(separator: ", ")
    }

    static func isExactOpenedRoom(_ evidence: OpenedRoomEvidence) -> Bool {
        evidence.newWindowCount == 1
            && evidence.isVerifiedRoom
            && evidence.exactTitle
            && evidence.composerCount == 1
            && !evidence.kakaoIsActive
            && evidence.foregroundElsewhere
    }

    /// Whether `rect` is completely hidden behind `covers`.
    static func isCovered(_ rect: CGRect, by covers: [CGRect]) -> Bool {
        var remaining = [rect]
        for cover in covers {
            remaining = remaining.flatMap { subtract(cover, from: $0) }
            if remaining.isEmpty { return true }
        }
        return remaining.isEmpty
    }

    static func subtract(_ cover: CGRect, from rect: CGRect) -> [CGRect] {
        let overlap = rect.intersection(cover)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return [rect] }
        var pieces: [CGRect] = []
        if overlap.minY > rect.minY {
            pieces.append(CGRect(
                x: rect.minX, y: rect.minY,
                width: rect.width, height: overlap.minY - rect.minY
            ))
        }
        if overlap.maxY < rect.maxY {
            pieces.append(CGRect(
                x: rect.minX, y: overlap.maxY,
                width: rect.width, height: rect.maxY - overlap.maxY
            ))
        }
        if overlap.minX > rect.minX {
            pieces.append(CGRect(
                x: rect.minX, y: overlap.minY,
                width: overlap.minX - rect.minX, height: overlap.height
            ))
        }
        if overlap.maxX < rect.maxX {
            pieces.append(CGRect(
                x: overlap.maxX, y: overlap.minY,
                width: rect.maxX - overlap.maxX, height: overlap.height
            ))
        }
        return pieces
    }

    /// The Chats item is the single item between Friends and More in
    /// KakaoTalk's Window menu. Its own identifier changes between releases.
    static func chatsItemIndex(menuTitles: [String]) -> Int? {
        let friends = Set(["Friends", "친구"])
        let chats = Set(["Chats", "채팅"])
        let more = Set(["More", "더보기"])
        let candidates = menuTitles.indices.filter { index in
            index > 0 && index + 1 < menuTitles.count
                && friends.contains(menuTitles[index - 1])
                && chats.contains(menuTitles[index])
                && more.contains(menuTitles[index + 1])
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
}

/// The only source allowed to navigate KakaoTalk. It opens one exact room
/// without ever activating KakaoTalk or showing a menu:
///
/// 1. the Chats window is (re)created through the Window menu item,
/// 2. the exact row is selected through Accessibility and verified,
/// 3. one Return key is delivered to the KakaoTalk process, and
/// 4. the new room window is verified by exact title and structure.
///
/// Every window this run creates is moved to the screen corner the moment it
/// exists, so the room is not drawn where the person is working, and it
/// closes behind other applications' windows. KakaoTalk is never hidden by
/// this source: a hidden KakaoTalk has to be shown again, which redraws every
/// window. It receives no message bytes and never invokes a Send control.
final class BackgroundRoomOpener: KakaoRoomOpening, @unchecked Sendable {
    private struct ParkedWindow {
        let window: AXUIElement
        let origin: CGPoint
    }

    private struct Session {
        let processID: pid_t
        let bundleIdentifier: String
        let launchDate: Date
        let appElement: AXUIElement
        /// The person had hidden KakaoTalk; it is shown only with every
        /// window parked and is hidden again afterwards.
        let startedHidden: Bool
        var parked: [ParkedWindow] = []
        var openedMainWindow: AXUIElement?
        var openedRoom: AXUIElement?
        var openedRoomOrigin: CGPoint?
    }

    private static let returnKey: CGKeyCode = 36

    /// Where each room this process opened first appeared, so it can close
    /// in its own place and KakaoTalk keeps remembering that place.
    private final class RoomOrigins: @unchecked Sendable {
        private let lock = NSLock()
        private var origins: [ChatID: CGPoint] = [:]

        func remember(_ origin: CGPoint?, for chat: ChatID) {
            lock.withLock { origins[chat] = origin }
        }

        func take(_ chat: ChatID) -> CGPoint? {
            lock.withLock { origins.removeValue(forKey: chat) }
        }
    }

    private static let roomOrigins = RoomOrigins()

    func open(chat: Chat) throws -> RoomWarmupStatus {
        var session = try begin()
        do {
            return try open(chat: chat, session: &session)
        } catch {
            abandon(&session)
            throw error
        }
    }

    func close(chat: Chat) throws {
        var session = try begin()
        let roomIsOpen = AXHelpers.windows(session.appElement).contains {
            AXHelpers.isVerifiedRoomWindow($0) && AXHelpers.title($0) == chat.displayName
        }
        guard roomIsOpen else { return }
        var closeFailure: Error?
        do {
            if session.startedHidden {
                // A hidden KakaoTalk comes forward when one of its controls
                // is pressed, so the room is closed while shown with every
                // window parked.
                try showParked(AXHelpers.windows(session.appElement), session: &session)
            }
            try closeExactRoom(chat: chat, session: session)
        } catch {
            closeFailure = error
        }
        if session.startedHidden {
            if !isHidden(session) { try setHidden(true, session: session) }
            for parked in session.parked { restore(parked) }
            session.parked = []
        }
        if let closeFailure { throw closeFailure }
        try requireBackground(session)
    }

    private func closeExactRoom(chat: Chat, session: Session) throws {
        let targets = AXHelpers.windows(session.appElement).filter {
            AXHelpers.isVerifiedRoomWindow($0) && AXHelpers.title($0) == chat.displayName
        }
        guard targets.count <= 1 else {
            throw SendUIError.preconditionFailed(
                "Multiple open rooms match the destination; none was closed"
            )
        }
        guard let room = targets.first else { return }
        let composers = AXHelpers.composerCandidates(in: room)
        guard composers.count == 1, AXHelpers.value(composers[0])?.isEmpty == true else {
            throw SendUIError.preconditionFailed(
                "The room holds unsent text and was left open for inspection"
            )
        }
        moveToUnseenPlace(
            room, preferred: Self.roomOrigins.take(chat.id), processID: session.processID
        )
        try closeWindow(room, session: session)
    }

    // MARK: - Flow

    private func open(chat: Chat, session: inout Session) throws -> RoomWarmupStatus {
        let known = AXHelpers.windows(session.appElement)
        let mainWindows = known.filter { AXHelpers.identifier($0) == "Main Window" }
        guard mainWindows.count <= 1 else {
            throw SendUIError.preconditionFailed("Multiple KakaoTalk main windows are rendered")
        }
        let rooms = known.filter { window in
            mainWindows.first.map { !CFEqual(window, $0) } ?? true
        }
        guard rooms.allSatisfy({ room in
            AXHelpers.isVerifiedRoomWindow(room)
                && AXHelpers.title(room)?.isEmpty == false
                && AXHelpers.composerCandidates(in: room).count == 1
        }) else {
            throw SendUIError.preconditionFailed(
                "A non-room or structurally ambiguous KakaoTalk window is open"
            )
        }
        let alreadyOpen = rooms.filter { AXHelpers.title($0) == chat.displayName }
        guard alreadyOpen.count <= 1 else {
            throw SendUIError.preconditionFailed(
                "Multiple open rooms match the database-resolved destination"
            )
        }
        if alreadyOpen.count == 1 {
            // Already reachable for the binding that follows, hidden or not.
            try requireBackground(session)
            return .alreadyOpen
        }

        if session.startedHidden {
            // Return is delivered to the key window, and a hidden application
            // has none. Its windows are parked the moment they come back.
            try showParked(known, session: &session)
        }
        let mainWindow: AXUIElement
        if let existing = mainWindows.first {
            mainWindow = existing
        } else {
            mainWindow = try showChatsWindow(known: known, session: &session)
        }

        let (table, row) = try resolveExactRow(chat: chat, mainWindow: mainWindow, session: session)
        try selectExactRow(row, in: table, mainWindow: mainWindow, chat: chat, session: session)

        let room = try enter(
            chat: chat,
            mainWindow: mainWindow,
            known: known + [mainWindow],
            session: &session
        )
        session.openedRoom = room

        try settle(&session)
        guard AXHelpers.title(room) == chat.displayName,
              AXHelpers.isVerifiedRoomWindow(room) else {
            throw SendUIError.preconditionFailed(
                "The opened room changed while KakaoTalk was being restored"
            )
        }
        try requireBackground(session)
        return .opened
    }

    private func begin() throws -> Session {
        let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: SafeKakaoSender.bundleIdentifier
        ).filter { !$0.isTerminated }
        guard running.count == 1, let kakao = running.first else {
            throw SendUIError.preconditionFailed(
                running.isEmpty
                    ? "KakaoTalk is not running; open it manually"
                    : "Multiple KakaoTalk processes are running; the exact process is ambiguous"
            )
        }
        guard let bundleIdentifier = kakao.bundleIdentifier,
              bundleIdentifier == SafeKakaoSender.bundleIdentifier,
              let launchDate = kakao.launchDate else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk's running-process identity could not be proven"
            )
        }
        // Behind the lock screen KakaoTalk's windows cannot be read at all.
        let consoleSession = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard consoleSession?["CGSSessionScreenIsLocked"] as? Bool != true else {
            throw SendUIError.preconditionFailed(
                "The screen is locked; unlock the Mac and retry"
            )
        }
        guard let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            throw SendUIError.preconditionFailed(
                "The current foreground application could not be verified"
            )
        }
        guard !kakao.isActive, foreground != kakao.processIdentifier else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk is in use in the foreground; retry once another application is in front"
            )
        }
        guard !fullScreenIsInUse() else {
            throw SendUIError.preconditionFailed(Self.fullScreenRefusal)
        }
        return Session(
            processID: kakao.processIdentifier,
            bundleIdentifier: bundleIdentifier,
            launchDate: launchDate,
            appElement: AXUIElementCreateApplication(kakao.processIdentifier),
            startedHidden: kakao.isHidden
        )
    }

    private func showChatsWindow(
        known: [AXUIElement],
        session: inout Session
    ) throws -> AXUIElement {
        guard let menuBar = AXHelpers.element(session.appElement, kAXMenuBarAttribute as String) else {
            throw SendUIError.preconditionFailed("KakaoTalk's menu bar is not exposed")
        }
        let chatsItems = AXHelpers.children(menuBar).compactMap { barItem -> AXUIElement? in
            guard let menu = AXHelpers.children(barItem).first(where: {
                AXHelpers.role($0) == kAXMenuRole as String
            }) else { return nil }
            let items = AXHelpers.children(menu)
            guard let index = BackgroundRoomOpenValidator.chatsItemIndex(
                menuTitles: items.map { AXHelpers.title($0) ?? "" }
            ) else { return nil }
            return items[index]
        }
        guard chatsItems.count == 1, let chatsItem = chatsItems.first,
              AXHelpers.role(chatsItem) == kAXMenuItemRole as String,
              AXHelpers.bool(chatsItem, kAXEnabledAttribute as String) == true else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk's Window > Chats menu item is not uniquely available"
            )
        }
        try requireBackground(session)
        guard AXHelpers.perform(chatsItem, kAXPressAction as String) else {
            throw SendUIError.preconditionFailed("KakaoTalk did not accept the Chats menu item")
        }
        let appElement = session.appElement
        var mainWindow: AXUIElement?
        _ = poll(seconds: 4, interval: 0.001) {
            let fresh = AXHelpers.windows(appElement).filter { candidate in
                AXHelpers.identifier(candidate) == "Main Window"
                    && !known.contains(where: { CFEqual($0, candidate) })
            }
            mainWindow = fresh.count == 1 ? fresh[0] : nil
            return mainWindow != nil
        }
        guard let mainWindow else {
            throw SendUIError.preconditionFailed("KakaoTalk's Chats window did not appear")
        }
        // Off the visible screen at once; this run closes it again.
        session.openedMainWindow = mainWindow
        park(mainWindow, session: &session)
        return mainWindow
    }

    private func resolveExactRow(
        chat: Chat,
        mainWindow: AXUIElement,
        session: Session
    ) throws -> (table: AXUIElement, row: AXUIElement) {
        var resolution = AXHelpers.ChatListResolution.tableUnverified
        var matches: [AXUIElement] = []
        _ = poll(seconds: 6, interval: 0.05) {
            resolution = AXHelpers.chatListResolution(in: mainWindow)
            guard let table = resolution.table else { return false }
            matches = AXHelpers.matchingRows(in: table, chat: chat)
            return !matches.isEmpty
        }
        guard let table = resolution.table else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk's Chats list could not be verified in its main window"
            )
        }
        guard matches.count == 1 else {
            throw SendUIError.preconditionFailed(
                matches.isEmpty
                    ? "The exact destination row is not in the Chats list"
                    : "The destination label matches multiple Chats rows"
            )
        }
        try requireBackground(session)
        return (table, matches[0])
    }

    private func selectExactRow(
        _ row: AXUIElement,
        in table: AXUIElement,
        mainWindow: AXUIElement,
        chat: Chat,
        session: Session
    ) throws {
        // Making a window main lifts it to just behind the application in
        // use, so it is only asked for when another KakaoTalk window has the
        // keyboard.
        let focusedWindow = AXHelpers.element(
            session.appElement, kAXFocusedWindowAttribute as String
        )
        let mainHasKeyboard = focusedWindow.map { CFEqual($0, mainWindow) } == true
        guard mainHasKeyboard
                || AXHelpers.setAttribute(mainWindow, kAXMainAttribute as String, kCFBooleanTrue),
              AXHelpers.setAttribute(table, kAXFocusedAttribute as String, kCFBooleanTrue),
              AXHelpers.setAttribute(
                  table, kAXSelectedRowsAttribute as String, [row] as CFArray
              ) else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk did not accept the exact row selection"
            )
        }
        // The name was unique in the full list a moment ago. A list that
        // re-sorted since then is caught by the selected row's own name,
        // which is read again right up to the Return key.
        let matchingRowCount = 1
        var evidence = entryEvidence(
            row: row, table: table, mainWindow: mainWindow, chat: chat,
            matchingRowCount: matchingRowCount, session: session
        )
        let ready = poll(seconds: 2, interval: 0.01) {
            evidence = self.entryEvidence(
                row: row, table: table, mainWindow: mainWindow, chat: chat,
                matchingRowCount: matchingRowCount, session: session
            )
            return BackgroundRoomOpenValidator.canEnterRow(evidence)
        }
        guard ready else {
            throw SendUIError.preconditionFailed(
                "The exact row could not be proven as KakaoTalk's only keyboard target "
                    + "(\(BackgroundRoomOpenValidator.describe(evidence)))"
            )
        }
    }

    /// Cheap reads only, so the proof is fresh when Return is delivered.
    private func entryEvidence(
        row: AXUIElement,
        table: AXUIElement,
        mainWindow: AXUIElement,
        chat: Chat,
        matchingRowCount: Int,
        session: Session
    ) -> RoomEntryEvidence {
        let selected = AXHelpers.elements(table, kAXSelectedRowsAttribute as String)
        let focusedWindow = AXHelpers.element(
            session.appElement, kAXFocusedWindowAttribute as String
        )
        let focusedElement = AXHelpers.element(
            session.appElement, kAXFocusedUIElementAttribute as String
        )
        return RoomEntryEvidence(
            kakaoIsActive: isActive(session),
            foregroundElsewhere: foregroundIsElsewhere(session),
            focusedWindowIsMain: focusedWindow.map { CFEqual($0, mainWindow) } == true,
            focusedElementIsChatList: focusedElement.map { CFEqual($0, table) } == true,
            matchingRowCount: matchingRowCount,
            selectedRowCount: selected.count,
            selectedRowIsTarget: selected.first.map { CFEqual($0, row) } == true,
            selectedRowNameIsExact: AXHelpers.isExactRow(row, chat: chat)
        )
    }

    private func enter(
        chat: Chat,
        mainWindow: AXUIElement,
        known: [AXUIElement],
        session: inout Session
    ) throws -> AXUIElement {
        // A room that opens on a desktop that is not showing cannot be seen,
        // moved or closed from here.
        try requireBackground(session)
        guard AXHelpers.windows(session.appElement).contains(where: { CFEqual($0, mainWindow) }) else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk's Chats window is not on the desktop that is showing"
            )
        }
        guard let keyDown = CGEvent(
            keyboardEventSource: nil, virtualKey: Self.returnKey, keyDown: true
        ), let keyUp = CGEvent(
            keyboardEventSource: nil, virtualKey: Self.returnKey, keyDown: false
        ) else {
            throw SendUIError.preconditionFailed("The Return key event could not be created")
        }
        keyDown.postToPid(session.processID)
        keyUp.postToPid(session.processID)

        // The room moves to the screen corner the moment it exists.
        var fresh: [AXUIElement] = []
        var origin: CGPoint?
        let appElement = session.appElement
        _ = poll(seconds: 10, interval: 0.001) {
            fresh = AXHelpers.windows(appElement).filter { candidate in
                AXHelpers.identifier(candidate) != "Main Window"
                    && !known.contains(where: { CFEqual($0, candidate) })
            }
            if fresh.count == 1 { origin = AXHelpers.position(fresh[0]) }
            for window in fresh { self.moveOffScreen(window) }
            return !fresh.isEmpty
        }
        // Any window this step created is closed again unless it is the one
        // exact room.
        // KakaoTalk fills in a room's title and composer shortly after the
        // window exists, so the proof is read until it holds.
        session.openedRoom = fresh.first
        session.openedRoomOrigin = origin
        let sessionSnapshot = session
        let first = fresh.first
        var evidence = openedEvidence(fresh, chat: chat, session: sessionSnapshot)
        if let first {
            _ = poll(seconds: 3, interval: 0.02) {
                let current = AXHelpers.windows(appElement).filter { candidate in
                    AXHelpers.identifier(candidate) != "Main Window"
                        && !known.contains(where: { CFEqual($0, candidate) })
                }
                for window in current where !CFEqual(window, first) {
                    self.moveOffScreen(window)
                }
                // The first new window must stay the only new one.
                evidence = self.openedEvidence(
                    current.contains(where: { CFEqual($0, first) }) ? current : [],
                    chat: chat, session: sessionSnapshot
                )
                return BackgroundRoomOpenValidator.isExactOpenedRoom(evidence)
            }
        }
        guard BackgroundRoomOpenValidator.isExactOpenedRoom(evidence), let room = first else {
            throw SendUIError.preconditionFailed(
                fresh.isEmpty
                    ? "KakaoTalk did not open the exact room"
                    : "KakaoTalk opened a window that is not the exact destination room "
                        + "(\(BackgroundRoomOpenValidator.describe(evidence)))"
            )
        }
        Self.roomOrigins.remember(origin, for: chat.id)
        return room
    }

    private func openedEvidence(
        _ fresh: [AXUIElement],
        chat: Chat,
        session: Session
    ) -> OpenedRoomEvidence {
        OpenedRoomEvidence(
            newWindowCount: fresh.count,
            isVerifiedRoom: fresh.first.map(AXHelpers.isVerifiedRoomWindow) == true,
            exactTitle: fresh.first.map { AXHelpers.title($0) == chat.displayName } == true,
            composerCount: fresh.first.map { AXHelpers.composerCandidates(in: $0).count } ?? 0,
            kakaoIsActive: isActive(session),
            foregroundElsewhere: foregroundIsElsewhere(session)
        )
    }

    /// Put back everything except the opened room: the Chats window this
    /// run created is closed, and a KakaoTalk the person had hidden is hidden
    /// again with its windows where they were.
    private func settle(_ session: inout Session) throws {
        if let mainWindow = session.openedMainWindow {
            moveToUnseenPlace(
                mainWindow,
                preferred: session.parked.first(where: { CFEqual($0.window, mainWindow) })?.origin,
                processID: session.processID
            )
            try closeWindow(mainWindow, session: session)
            session.openedMainWindow = nil
        }
        if session.startedHidden {
            if !isHidden(session) { try setHidden(true, session: session) }
            for parked in session.parked { restore(parked) }
        }
        session.parked = []
    }

    private func abandon(_ session: inout Session) {
        if let room = session.openedRoom {
            moveToUnseenPlace(
                room, preferred: session.openedRoomOrigin, processID: session.processID
            )
            try? closeWindow(room, session: session)
        }
        if let mainWindow = session.openedMainWindow {
            moveToUnseenPlace(
                mainWindow,
                preferred: session.parked.first(where: { CFEqual($0.window, mainWindow) })?.origin,
                processID: session.processID
            )
            try? closeWindow(mainWindow, session: session)
        }
        session.openedRoom = nil
        session.openedMainWindow = nil
        if session.startedHidden {
            if !isHidden(session) {
                _ = AXHelpers.setAttribute(
                    session.appElement, kAXHiddenAttribute as String, kCFBooleanTrue
                )
                _ = poll(seconds: 1) { self.isHidden(session) }
            }
            for parked in session.parked { restore(parked) }
        }
        session.parked = []
    }

    // MARK: - Primitives

    private func closeWindow(_ window: AXUIElement, session: Session) throws {
        guard let button = AXHelpers.element(window, kAXCloseButtonAttribute as String),
              AXHelpers.subrole(button) == kAXCloseButtonSubrole as String,
              AXHelpers.perform(button, kAXPressAction as String) else {
            throw SendUIError.preconditionFailed("A KakaoTalk window could not be closed")
        }
        let closed = poll(seconds: 2) {
            !AXHelpers.windows(session.appElement).contains(where: { CFEqual($0, window) })
        }
        guard closed else {
            throw SendUIError.preconditionFailed("A KakaoTalk window did not close")
        }
    }

    private func park(_ window: AXUIElement, session: inout Session) {
        guard remember(window, session: &session) else { return }
        moveOffScreen(window)
    }

    private func remember(_ window: AXUIElement, session: inout Session) -> Bool {
        guard !session.parked.contains(where: { CFEqual($0.window, window) }),
              let origin = AXHelpers.position(window) else { return false }
        session.parked.append(ParkedWindow(window: window, origin: origin))
        return true
    }

    /// Shows a hidden KakaoTalk with its windows at the screen corner. A
    /// position set while hidden is re-constrained to the screen when the
    /// window comes back, so each window is moved right after it is shown.
    private func showParked(_ windows: [AXUIElement], session: inout Session) throws {
        for window in windows { _ = remember(window, session: &session) }
        let parked = session.parked
        let snapshot = session
        guard AXHelpers.setAttribute(
            session.appElement, kAXHiddenAttribute as String, kCFBooleanFalse
        ), poll(seconds: 1.5, interval: 0.001, condition: {
            for item in parked { self.moveOffScreen(item.window) }
            return !self.isHidden(snapshot)
        }) else {
            throw SendUIError.preconditionFailed("KakaoTalk could not be shown again")
        }
        for item in parked { moveOffScreen(item.window) }
    }

    /// macOS pulls a window back when it would leave the screen entirely.
    /// The farthest it accepts is one pixel column at the right edge of the
    /// rightmost display, 32 points above the bottom of its visible area.
    private func moveOffScreen(_ window: AXUIElement) {
        var corner = CGPoint(x: 5_000, y: 5_000)
        if let primary = NSScreen.screens.first,
           let rightmost = NSScreen.screens.max(by: { $0.frame.maxX < $1.frame.maxX }) {
            corner = CGPoint(
                x: rightmost.frame.maxX - 1,
                y: primary.frame.height - rightmost.visibleFrame.minY - 32
            )
        }
        if let value = AXValueCreate(.cgPoint, &corner) {
            _ = AXHelpers.setAttribute(window, kAXPositionAttribute as String, value)
        }
    }

    private func restore(_ parked: ParkedWindow) {
        var origin = parked.origin
        if let value = AXValueCreate(.cgPoint, &origin) {
            _ = AXHelpers.setAttribute(parked.window, kAXPositionAttribute as String, value)
        }
    }

    private func setHidden(_ hidden: Bool, session: Session) throws {
        guard AXHelpers.setAttribute(
            session.appElement,
            kAXHiddenAttribute as String,
            hidden ? kCFBooleanTrue : kCFBooleanFalse
        ), poll(seconds: 1.5, condition: { self.isHidden(session) == hidden }) else {
            throw SendUIError.preconditionFailed(
                hidden
                    ? "KakaoTalk could not be kept off screen"
                    : "KakaoTalk could not be shown again"
            )
        }
    }

    private func requireBackground(_ session: Session) throws {
        guard isCurrent(session) else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk's process identity changed during room opening"
            )
        }
        guard !isActive(session), foregroundIsElsewhere(session) else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk came to the foreground during room opening"
            )
        }
        guard !fullScreenIsInUse() else {
            throw SendUIError.preconditionFailed(Self.fullScreenRefusal)
        }
    }

    private static let fullScreenRefusal =
        "A full-screen application is in use; a new KakaoTalk window would pull "
        + "its desktop forward. Retry while a regular desktop is showing"

    /// A window created or shown while a full-screen application is in use
    /// makes macOS switch to the desktop that holds it.
    private func fullScreenIsInUse() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return false
        }
        guard let window = AXHelpers.element(
            AXUIElementCreateApplication(front), kAXFocusedWindowAttribute as String
        ) else { return false }
        return AXHelpers.bool(window, "AXFullScreen") == true
    }

    private func current(_ session: Session) -> NSRunningApplication? {
        NSRunningApplication(processIdentifier: session.processID)
    }

    private func isCurrent(_ session: Session) -> Bool {
        guard let current = current(session), !current.isTerminated else { return false }
        return current.bundleIdentifier == session.bundleIdentifier
            && current.launchDate == session.launchDate
    }

    private func isActive(_ session: Session) -> Bool {
        current(session)?.isActive != false
    }

    private func isHidden(_ session: Session) -> Bool {
        current(session)?.isHidden == true
    }

    /// The person may switch between other applications while a room opens;
    /// only KakaoTalk itself must stay out of the foreground.
    private func foregroundIsElsewhere(_ session: Session) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            return false
        }
        return front != session.processID
    }

    /// KakaoTalk remembers where a window closed and opens it there next
    /// time. Before closing, a parked window moves to a place where nothing
    /// drawn can be seen: its own place when other applications' windows
    /// cover that completely, otherwise the middle of the largest window in
    /// front that can hold it. With no such place it closes at the corner.
    private func moveToUnseenPlace(
        _ window: AXUIElement,
        preferred: CGPoint?,
        processID: pid_t
    ) {
        guard let size = AXHelpers.rect(window)?.size else { return }
        let covers = opaqueWindowsInFront(of: processID)
        var target: CGPoint?
        if let preferred,
           BackgroundRoomOpenValidator.isCovered(
               CGRect(origin: preferred, size: size), by: covers
           ) {
            target = preferred
        } else if let host = covers
            .filter({ $0.width >= size.width && $0.height >= size.height })
            .max(by: { $0.width * $0.height < $1.width * $1.height }) {
            target = CGPoint(
                x: (host.midX - size.width / 2).rounded(),
                y: (host.midY - size.height / 2).rounded()
            )
        }
        guard let target else { return }
        // KakaoTalk applies a move a moment after accepting it. A window that
        // does not arrive goes back to the corner instead of closing wherever
        // it stopped.
        let destination = ParkedWindow(window: window, origin: target)
        let arrived = poll(seconds: 0.5, interval: 0.005) {
            self.restore(destination)
            guard let now = AXHelpers.position(window) else { return false }
            return abs(now.x - target.x) < 1 && abs(now.y - target.y) < 1
        }
        if !arrived { moveOffScreen(window) }
    }

    /// The on-screen parts of other applications' opaque windows that are in
    /// front of every KakaoTalk window.
    private func opaqueWindowsInFront(of processID: pid_t) -> [CGRect] {
        guard let primary = NSScreen.screens.first else { return [] }
        let visible = CGRect(
            x: primary.visibleFrame.minX,
            y: primary.frame.height - primary.visibleFrame.maxY,
            width: primary.visibleFrame.width,
            height: primary.visibleFrame.height
        )
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let frontToBack = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[String: Any]] ?? []
        var covers: [CGRect] = []
        for window in frontToBack {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  let rawBounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary) else {
                continue
            }
            if (window[kCGWindowOwnerPID as String] as? pid_t) == processID { break }
            let shown = bounds.intersection(visible)
            if (window[kCGWindowAlpha as String] as? Double ?? 0) >= 1,
               !shown.isNull, shown.width > 0, shown.height > 0 {
                covers.append(shown)
            }
        }
        return covers
    }

    private func poll(
        seconds: TimeInterval,
        interval: TimeInterval = 0.003,
        condition: () -> Bool
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while true {
            if condition() { return true }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            Thread.sleep(forTimeInterval: interval)
        }
    }
}
