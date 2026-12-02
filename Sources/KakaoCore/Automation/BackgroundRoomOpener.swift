import AppKit
import ApplicationServices
import Foundation

/// Evidence that a Return key delivered to KakaoTalk can only enter the one
/// exact database-resolved chat row.
struct RoomEntryEvidence: Sendable {
    let kakaoIsActive: Bool
    let foregroundUnchanged: Bool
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
    let foregroundUnchanged: Bool
}

enum BackgroundRoomOpenValidator {
    static func canEnterRow(_ evidence: RoomEntryEvidence) -> Bool {
        !evidence.kakaoIsActive
            && evidence.foregroundUnchanged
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
            "foregroundUnchanged=\(evidence.foregroundUnchanged)",
            "mainWindowFocused=\(evidence.focusedWindowIsMain)",
            "chatListFocused=\(evidence.focusedElementIsChatList)",
            "matchingRows=\(evidence.matchingRowCount)",
            "selectedRows=\(evidence.selectedRowCount)",
            "selectedIsTarget=\(evidence.selectedRowIsTarget)",
            "selectedNameExact=\(evidence.selectedRowNameIsExact)",
        ].joined(separator: ", ")
    }

    static func isExactOpenedRoom(_ evidence: OpenedRoomEvidence) -> Bool {
        evidence.newWindowCount == 1
            && evidence.isVerifiedRoom
            && evidence.exactTitle
            && evidence.composerCount == 1
            && !evidence.kakaoIsActive
            && evidence.foregroundUnchanged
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
/// When KakaoTalk has nothing on screen, the application is hidden as soon as
/// a window is created, so the room is never drawn; reads, composition, and
/// closing all work on a hidden application. It receives no message bytes and
/// never invokes a Send control.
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
        let foregroundProcessID: pid_t
        /// No KakaoTalk window was actually drawn (none on screen, or every
        /// one completely covered), so every step can stay undrawn.
        let stealth: Bool
        let startedHidden: Bool
        var parked: [ParkedWindow] = []
        var openedMainWindow: AXUIElement?
        var openedRoom: AXUIElement?
    }

    private static let returnKey: CGKeyCode = 36

    func open(chat: Chat) throws -> RoomOpenOutcome {
        var session = try begin()
        do {
            return try open(chat: chat, session: &session)
        } catch {
            abandon(&session)
            throw error
        }
    }

    func finish(chat: Chat, closeRoom: Bool, unhide: Bool) throws {
        let session = try begin()
        var closeFailure: Error?
        if closeRoom {
            do {
                try closeExactRoom(chat: chat, session: session)
            } catch {
                closeFailure = error
            }
        }
        // A room that could not be closed must stay reachable, so KakaoTalk
        // is shown again either way.
        if unhide, isHidden(session) {
            try setHidden(false, session: session)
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
        try closeWindow(room, session: session)
    }

    // MARK: - Flow

    private func open(chat: Chat, session: inout Session) throws -> RoomOpenOutcome {
        if session.stealth, !session.startedHidden {
            try setHidden(true, session: session)
        }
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
            // Open on another desktop or in a hidden application: leave it
            // reachable for the binding that follows.
            try requireBackground(session)
            return RoomOpenOutcome(
                status: .alreadyOpen,
                hidApplication: session.stealth && !session.startedHidden
            )
        }

        if session.stealth {
            for window in known { park(window, session: &session) }
        }
        let mainWindow: AXUIElement
        if let existing = mainWindows.first {
            mainWindow = existing
        } else {
            mainWindow = try showChatsWindow(known: known, session: &session)
        }
        if session.stealth {
            // Return is delivered to the key window, and a hidden application
            // has none. Windows come back parked at the screen corner.
            try setHidden(false, session: session)
            for parked in session.parked { moveOffScreen(parked.window) }
        }

        let (table, row) = try resolveExactRow(chat: chat, mainWindow: mainWindow, session: session)
        try selectExactRow(row, in: table, mainWindow: mainWindow, chat: chat, session: session)

        let room = try enter(
            chat: chat,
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
        return RoomOpenOutcome(
            status: .opened,
            hidApplication: session.stealth && !session.startedHidden
        )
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
        return Session(
            processID: kakao.processIdentifier,
            bundleIdentifier: bundleIdentifier,
            launchDate: launchDate,
            appElement: AXUIElementCreateApplication(kakao.processIdentifier),
            foregroundProcessID: foreground,
            stealth: !hasExposedWindow(kakao.processIdentifier),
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
        let before = windowCount(session.processID)
        try requireBackground(session)
        guard AXHelpers.perform(chatsItem, kAXPressAction as String) else {
            throw SendUIError.preconditionFailed("KakaoTalk did not accept the Chats menu item")
        }
        _ = poll(seconds: 3) { self.windowCount(session.processID) > before }
        if session.stealth { try setHidden(true, session: session) }

        var mainWindow: AXUIElement?
        _ = poll(seconds: 3) {
            let fresh = AXHelpers.windows(session.appElement).filter { candidate in
                AXHelpers.identifier(candidate) == "Main Window"
                    && !known.contains(where: { CFEqual($0, candidate) })
            }
            mainWindow = fresh.count == 1 ? fresh[0] : nil
            return mainWindow != nil
        }
        guard let mainWindow else {
            throw SendUIError.preconditionFailed("KakaoTalk's Chats window did not appear")
        }
        session.openedMainWindow = mainWindow
        if session.stealth { park(mainWindow, session: &session) }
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
        guard AXHelpers.setAttribute(mainWindow, kAXMainAttribute as String, kCFBooleanTrue),
              AXHelpers.setAttribute(table, kAXFocusedAttribute as String, kCFBooleanTrue),
              AXHelpers.setAttribute(
                  table, kAXSelectedRowsAttribute as String, [row] as CFArray
              ) else {
            throw SendUIError.preconditionFailed(
                "KakaoTalk did not accept the exact row selection"
            )
        }
        // The list may have re-sorted since the row was resolved.
        let matchingRowCount = AXHelpers.matchingRows(in: table, chat: chat).count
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
            foregroundUnchanged: foregroundIsUnchanged(session),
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
        known: [AXUIElement],
        session: inout Session
    ) throws -> AXUIElement {
        let before = windowCount(session.processID)
        guard let keyDown = CGEvent(
            keyboardEventSource: nil, virtualKey: Self.returnKey, keyDown: true
        ), let keyUp = CGEvent(
            keyboardEventSource: nil, virtualKey: Self.returnKey, keyDown: false
        ) else {
            throw SendUIError.preconditionFailed("The Return key event could not be created")
        }
        keyDown.postToPid(session.processID)
        keyUp.postToPid(session.processID)

        _ = poll(seconds: 3) { self.windowCount(session.processID) > before }
        if session.stealth { try setHidden(true, session: session) }

        var fresh: [AXUIElement] = []
        let sessionSnapshot = session
        _ = poll(seconds: 3, interval: 0.005) {
            // Showing the room un-hides KakaoTalk; hide it again at once.
            if sessionSnapshot.stealth, !self.isHidden(sessionSnapshot) {
                _ = AXHelpers.setAttribute(
                    sessionSnapshot.appElement, kAXHiddenAttribute as String, kCFBooleanTrue
                )
            }
            fresh = AXHelpers.windows(sessionSnapshot.appElement).filter { candidate in
                AXHelpers.identifier(candidate) != "Main Window"
                    && !known.contains(where: { CFEqual($0, candidate) })
            }
            return !fresh.isEmpty
        }
        // Any window this step created is closed again unless it is the one
        // exact room.
        session.openedRoom = fresh.first
        let evidence = OpenedRoomEvidence(
            newWindowCount: fresh.count,
            isVerifiedRoom: fresh.first.map(AXHelpers.isVerifiedRoomWindow) == true,
            exactTitle: fresh.first.map { AXHelpers.title($0) == chat.displayName } == true,
            composerCount: fresh.first.map { AXHelpers.composerCandidates(in: $0).count } ?? 0,
            kakaoIsActive: isActive(session),
            foregroundUnchanged: foregroundIsUnchanged(session)
        )
        guard BackgroundRoomOpenValidator.isExactOpenedRoom(evidence), let room = fresh.first else {
            throw SendUIError.preconditionFailed(
                fresh.isEmpty
                    ? "KakaoTalk did not open the exact room"
                    : "KakaoTalk opened a window that is not the exact destination room"
            )
        }
        return room
    }

    /// Put back everything except the opened room: window positions, the
    /// Chats window this run created, and (on failure) the hidden state.
    private func settle(_ session: inout Session) throws {
        if session.stealth {
            if !isHidden(session) { try setHidden(true, session: session) }
            for parked in session.parked { restore(parked) }
            session.parked = []
        }
        if let mainWindow = session.openedMainWindow {
            try closeWindow(mainWindow, session: session)
            session.openedMainWindow = nil
        }
    }

    private func abandon(_ session: inout Session) {
        if session.stealth, !isHidden(session) {
            _ = AXHelpers.setAttribute(
                session.appElement, kAXHiddenAttribute as String, kCFBooleanTrue
            )
            _ = poll(seconds: 1) { self.isHidden(session) }
        }
        for parked in session.parked { restore(parked) }
        session.parked = []
        for window in [session.openedRoom, session.openedMainWindow].compactMap({ $0 }) {
            try? closeWindow(window, session: session)
        }
        session.openedRoom = nil
        session.openedMainWindow = nil
        if session.stealth, !session.startedHidden {
            _ = AXHelpers.setAttribute(
                session.appElement, kAXHiddenAttribute as String, kCFBooleanFalse
            )
        }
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
        guard !session.parked.contains(where: { CFEqual($0.window, window) }),
              let origin = AXHelpers.position(window) else { return }
        session.parked.append(ParkedWindow(window: window, origin: origin))
        moveOffScreen(window)
    }

    /// macOS keeps a sliver of a moved window on screen; the corner below the
    /// right edge is the least visible place a drawn window can sit.
    private func moveOffScreen(_ window: AXUIElement) {
        var corner = CGPoint(x: 5_000, y: 5_000)
        if let screen = NSScreen.screens.first {
            corner = CGPoint(
                x: screen.frame.maxX - 40,
                y: screen.frame.height - screen.visibleFrame.minY - 32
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
        guard !isActive(session), foregroundIsUnchanged(session) else {
            throw SendUIError.preconditionFailed(
                "The foreground application changed during room opening"
            )
        }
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

    private func foregroundIsUnchanged(_ session: Session) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == session.foregroundProcessID
    }

    private func windowDescriptions(_ processID: pid_t, onScreenOnly: Bool) -> [[String: Any]] {
        let options: CGWindowListOption = onScreenOnly ? [.optionOnScreenOnly] : [.optionAll]
        let all = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        return all.filter { window in
            (window[kCGWindowOwnerPID as String] as? pid_t) == processID
                && (window[kCGWindowLayer as String] as? Int) == 0
        }
    }

    /// True when some part of a KakaoTalk window is drawn on a display: on
    /// screen and not completely covered by the windows in front of it.
    private func hasExposedWindow(_ processID: pid_t) -> Bool {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount)
        let displays = displayIDs.prefix(Int(displayCount)).map { CGDisplayBounds($0) }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let frontToBack = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[String: Any]] ?? []
        var inFront: [CGRect] = []
        for window in frontToBack {
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let rawBounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: rawBounds as CFDictionary) else {
                continue
            }
            if (window[kCGWindowOwnerPID as String] as? pid_t) == processID {
                let drawn = displays.map { bounds.intersection($0) }.filter {
                    !$0.isNull && $0.width >= 1 && $0.height >= 1
                }
                if drawn.contains(where: {
                    !BackgroundRoomOpenValidator.isCovered($0, by: inFront)
                }) {
                    return true
                }
            }
            inFront.append(bounds)
        }
        return false
    }

    private func windowCount(_ processID: pid_t) -> Int {
        windowDescriptions(processID, onScreenOnly: false).count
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
