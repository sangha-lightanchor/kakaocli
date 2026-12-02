import CoreGraphics
import Testing
@testable import KakaoCore

@Suite("Background room opener decisions")
struct BackgroundRoomOpenerTests {
    private func entry(
        kakaoIsActive: Bool = false,
        foregroundUnchanged: Bool = true,
        focusedWindowIsMain: Bool = true,
        focusedElementIsChatList: Bool = true,
        matchingRowCount: Int = 1,
        selectedRowCount: Int = 1,
        selectedRowIsTarget: Bool = true,
        selectedRowNameIsExact: Bool = true
    ) -> RoomEntryEvidence {
        RoomEntryEvidence(
            kakaoIsActive: kakaoIsActive,
            foregroundUnchanged: foregroundUnchanged,
            focusedWindowIsMain: focusedWindowIsMain,
            focusedElementIsChatList: focusedElementIsChatList,
            matchingRowCount: matchingRowCount,
            selectedRowCount: selectedRowCount,
            selectedRowIsTarget: selectedRowIsTarget,
            selectedRowNameIsExact: selectedRowNameIsExact
        )
    }

    @Test("Return is delivered only to one exact, selected, focused row in the background")
    func returnRequiresExactKeyboardTarget() {
        #expect(BackgroundRoomOpenValidator.canEnterRow(entry()))
        // KakaoTalk in use, or the foreground moved: never type into it.
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(kakaoIsActive: true)))
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(foregroundUnchanged: false)))
        // Return would reach another window (for example a room composer).
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(focusedWindowIsMain: false)))
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(focusedElementIsChatList: false)))
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(matchingRowCount: 0)))
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(matchingRowCount: 2)))
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(selectedRowCount: 0)))
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(selectedRowCount: 2)))
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(selectedRowIsTarget: false)))
        // The list re-sorted under the selection.
        #expect(!BackgroundRoomOpenValidator.canEnterRow(entry(selectedRowNameIsExact: false)))
        let missing = BackgroundRoomOpenValidator.describe(entry(focusedElementIsChatList: false))
        #expect(missing.contains("chatListFocused=false"))
        #expect(missing.contains("selectedIsTarget=true"))
    }

    private func opened(
        newWindowCount: Int = 1,
        isVerifiedRoom: Bool = true,
        exactTitle: Bool = true,
        composerCount: Int = 1,
        kakaoIsActive: Bool = false,
        foregroundUnchanged: Bool = true
    ) -> OpenedRoomEvidence {
        OpenedRoomEvidence(
            newWindowCount: newWindowCount,
            isVerifiedRoom: isVerifiedRoom,
            exactTitle: exactTitle,
            composerCount: composerCount,
            kakaoIsActive: kakaoIsActive,
            foregroundUnchanged: foregroundUnchanged
        )
    }

    @Test("opened room requires one exact new room window and an unchanged foreground")
    func openedRoomIsExact() {
        #expect(BackgroundRoomOpenValidator.isExactOpenedRoom(opened()))
        #expect(!BackgroundRoomOpenValidator.isExactOpenedRoom(opened(newWindowCount: 0)))
        #expect(!BackgroundRoomOpenValidator.isExactOpenedRoom(opened(newWindowCount: 2)))
        #expect(!BackgroundRoomOpenValidator.isExactOpenedRoom(opened(isVerifiedRoom: false)))
        #expect(!BackgroundRoomOpenValidator.isExactOpenedRoom(opened(exactTitle: false)))
        #expect(!BackgroundRoomOpenValidator.isExactOpenedRoom(opened(composerCount: 0)))
        #expect(!BackgroundRoomOpenValidator.isExactOpenedRoom(opened(kakaoIsActive: true)))
        #expect(!BackgroundRoomOpenValidator.isExactOpenedRoom(opened(foregroundUnchanged: false)))
    }

    @Test("Chats menu item is the single item between Friends and More")
    func chatsMenuItem() {
        let window = [
            "Minimize Window", "Close", "Close all chatrooms", "",
            "Friends", "Chats", "More", "", "KakaoTalk Calendar",
        ]
        #expect(BackgroundRoomOpenValidator.chatsItemIndex(menuTitles: window) == 5)
        #expect(BackgroundRoomOpenValidator.chatsItemIndex(
            menuTitles: ["친구", "채팅", "더보기"]
        ) == 1)
        // Other menus, a renamed item, or a duplicated block never match.
        #expect(BackgroundRoomOpenValidator.chatsItemIndex(menuTitles: ["Undo", "Redo", "Cut"]) == nil)
        #expect(BackgroundRoomOpenValidator.chatsItemIndex(
            menuTitles: ["Friends", "Open Chats", "More"]
        ) == nil)
        #expect(BackgroundRoomOpenValidator.chatsItemIndex(
            menuTitles: ["Friends", "Chats", "More", "Friends", "Chats", "More"]
        ) == nil)
        #expect(BackgroundRoomOpenValidator.chatsItemIndex(menuTitles: []) == nil)
        #expect(BackgroundRoomOpenValidator.chatsItemIndex(menuTitles: ["Chats"]) == nil)
    }

    @Test("self-chat row name is the localized badge label plus the exact display name")
    func selfRowNames() {
        let names = AXHelpers.selfRowNames(displayName: "Sangha")
        #expect(names == ["My Chatroom, Sangha", "나와의 채팅, Sangha", "マイトーク, Sangha"])
        #expect(!names.contains("Sangha"))
        #expect(!names.contains("My Chatroom"))
        #expect(!AXHelpers.selfRowNames(displayName: "Other").contains("My Chatroom, Sangha"))
    }

    @Test("a window counts as drawn unless the windows in front cover all of it")
    func coveredWindows() {
        let window = CGRect(x: 583, y: 262, width: 628, height: 640)
        let front = CGRect(x: 106, y: 132, width: 1400, height: 800)
        #expect(BackgroundRoomOpenValidator.isCovered(window, by: [front]))
        #expect(!BackgroundRoomOpenValidator.isCovered(window, by: []))
        // Sticking out past the right edge of the window in front.
        let atEdge = CGRect(x: 1330, y: 374, width: 380, height: 640)
        #expect(!BackgroundRoomOpenValidator.isCovered(atEdge, by: [front]))
        // Two windows that only together cover it.
        let left = CGRect(x: 500, y: 200, width: 400, height: 800)
        let right = CGRect(x: 900, y: 200, width: 400, height: 800)
        #expect(BackgroundRoomOpenValidator.isCovered(window, by: [left, right]))
        #expect(!BackgroundRoomOpenValidator.isCovered(window, by: [left]))
        // A one-point gap between them leaves it drawn.
        let rightWithGap = CGRect(x: 901, y: 200, width: 400, height: 800)
        #expect(!BackgroundRoomOpenValidator.isCovered(window, by: [left, rightWithGap]))
    }
}
