#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
cd "$repo_dir"

required_commands=(swift git rg nm otool xcrun stat)
for required_command in "${required_commands[@]}"; do
  if ! command -v "$required_command" >/dev/null 2>&1; then
    print -u2 "required release tool is missing: $required_command"
    exit 1
  fi
done

swift test
swift build -c release
git diff --check

opener_source='Sources/KakaoCore/Automation/BackgroundRoomOpener.swift'

# Nothing may ever activate KakaoTalk, raise a window, show a menu, move the
# pointer, or post a mouse event.
if rg -n --fixed-strings --glob '*.swift' \
  -e 'activateIgnoringOtherApps' \
  -e 'activateAllWindows' \
  -e '.activate(' \
  -e 'kAXShowMenuAction' \
  -e 'kAXCancelAction' \
  -e 'kAXRaiseAction' \
  -e 'makeKeyAndOrderFront' \
  -e 'orderFront' \
  -e 'orderFrontRegardless' \
  -e 'orderWindow' \
  -e 'orderBack' \
  -e 'orderOut' \
  -e 'openApplication' \
  -e 'launchApplication' \
  -e 'NSWorkspace.shared.open' \
  -e '/usr/bin/open' \
  -e 'NSAppleScript' \
  -e 'osascript' \
  -e 'SetFrontProcess' \
  -e 'TransformProcessType' \
  -e 'AXRaise' \
  -e 'CGWarpMouseCursorPosition' \
  -e 'CGDisplayMoveCursorToPoint' \
  -e 'CGAssociateMouseAndMouseCursorPosition' \
  -e 'CGEventTapPostEvent' \
  -e 'CGEventPost(' \
  -e 'CGEventPostToPid(' \
  -e 'CGEventPostToPSN(' \
  -e 'CGPostKeyboardEvent(' \
  -e 'CGPostMouseEvent(' \
  -e 'AXUIElementPostKeyboardEvent(' \
  -e '.post(tap:' \
  -e 'mouseEventSource:' \
  -e '--foreground' Sources; then
  print -u2 'unsafe UI primitive found in active Swift source'
  exit 1
fi

# Keyboard delivery, focus, selection, and generic attribute mutation belong
# to the background opener alone.
opener_only_sources=(${(f)"$(rg -l --fixed-strings --glob '*.swift' \
  -e 'kAXMainAttribute' \
  -e 'kAXFocusedWindowAttribute' \
  -e 'kAXFocusedAttribute' \
  -e 'kAXSelectedRowsAttribute' \
  -e 'CGEvent(' \
  -e 'postToPid(' \
  -e 'keyboardEventSource:' \
  -e 'AXHelpers.setAttribute(' Sources)"})
for opener_only_source in "${opener_only_sources[@]}"; do
  if [[ "$opener_only_source" != "$opener_source" ]]; then
    print -u2 "room-opening primitive escaped into $opener_only_source"
    exit 1
  fi
done
for opener_guard in \
  'guard !kakao.isActive, foreground != kakao.processIdentifier' \
  'AXHelpers.perform(chatsItem, kAXPressAction as String)' \
  'AXHelpers.perform(button, kAXPressAction as String)' \
  'AXHelpers.subrole(button) == kAXCloseButtonSubrole as String' \
  'private static let returnKey: CGKeyCode = 36' \
  'keyDown.postToPid(session.processID)' \
  'keyUp.postToPid(session.processID)' \
  'BackgroundRoomOpenValidator.canEnterRow(' \
  'BackgroundRoomOpenValidator.isExactOpenedRoom(evidence)' \
  'AXHelpers.chatListResolution(in: mainWindow)' \
  'AXHelpers.matchingRows(in: table, chat: chat)' \
  'AXHelpers.value(composers[0])?.isEmpty == true'; do
  if ! rg -q --fixed-strings "$opener_guard" "$opener_source"; then
    print -u2 "background opener guard is missing: $opener_guard"
    exit 1
  fi
done
if [[ "$(rg -o --fixed-strings 'AXHelpers.perform(' "$opener_source" | wc -l | tr -d ' ')" != 2 ]] || \
   [[ "$(rg -o --fixed-strings 'kAXPressAction' "$opener_source" | wc -l | tr -d ' ')" != 2 ]] || \
   [[ "$(rg -o --fixed-strings 'CGEvent(' "$opener_source" | wc -l | tr -d ' ')" != 2 ]] || \
   [[ "$(rg -o --fixed-strings 'postToPid(' "$opener_source" | wc -l | tr -d ' ')" != 2 ]] || \
   [[ "$(rg -o --fixed-strings 'virtualKey: Self.returnKey' "$opener_source" | wc -l | tr -d ' ')" != 2 ]]; then
  print -u2 'background opener capability counts changed'
  exit 1
fi
if rg -n --fixed-strings \
  -e 'AXHelpers.setValue' \
  -e 'AXUIElementSetAttributeValue' \
  -e 'AXUIElementPerformAction' \
  -e 'kAXValueAttribute' \
  -e 'sendControlCandidates' \
  -e 'SendRequest' \
  -e 'keyboardSetUnicodeString' \
  -e 'setIntegerValueField' \
  -e '.flags' "$opener_source"; then
  print -u2 'background opener contains a delivery capability'
  exit 1
fi

sender_source='Sources/KakaoCore/Automation/SafeKakaoSender.swift'
helpers_source='Sources/KakaoCore/Automation/AXHelpers.swift'
if ! rg -q --fixed-strings 'identifier(element) == "_NS:87"' "$helpers_source" || \
   ! rg -q --fixed-strings 'let elements = chatRowChromeElements(row)' "$helpers_source" || \
   ! rg -q --fixed-strings 'if identifier(child) == "_NS:87"' "$helpers_source" || \
   rg -q --fixed-strings '_NS:91' "$helpers_source"; then
  print -u2 'chat-row verification must certify the preview container without assuming dynamic payload children'
  exit 1
fi
for sender_guard in \
  'AXHelpers.isCleanCompositionRoom(room, composer: composer)' \
  'initialFrontmostProcessID == prepared.foregroundProcessID' \
  'UnrelatedRoomIdentityValidator.isStable(' \
  'let controls = waitForExactSendControls(' \
  'timeout: 2' \
  'return AXHelpers.children(room).filter'; do
  if ! rg -q --fixed-strings "$sender_guard" "$sender_source"; then
    print -u2 "background sender structural guard is missing: $sender_guard"
    exit 1
  fi
done
if rg -n --fixed-strings 'AXHelpers.value(snapshot.composer)' "$sender_source"; then
  print -u2 'unrelated background rooms must be identity-bound without requiring transient AXValue text'
  exit 1
fi
for composition_guard in \
  'groupCallFixedIdentifiers' \
  'fixedLeavesAreEmpty' \
  'sliderIsClean' \
  'nestedButtonIsClean' \
  'composerChild.map({ CFEqual($0, composer) }) == true'; do
  if ! rg -q --fixed-strings "$composition_guard" "$helpers_source"; then
    print -u2 "clean-composition structural guard is missing: $composition_guard"
    exit 1
  fi
done
for validator_guard in \
  'guard evidence.directChildCount == expectedDirectChildCount' \
  'evidence.identifierlessButtonCount == 8' \
  'evidence.emptyIdentifierlessButtonCount == 7' \
  'evidence.anonymousNonLeafCount == 0' \
  'evidence.nestedIdentifierlessButtonCount == 1' \
  'evidence.composerIsOnlyScrollChild' \
  'evidence.composerIsLeaf'; do
  if ! rg -q --fixed-strings "$validator_guard" "$sender_source"; then
    print -u2 "clean-composition validator guard is missing: $validator_guard"
    exit 1
  fi
done
for composer_identifier in \
  '_NS:29' '_NS:164' '_NS:144' '_NS:10' '_NS:54' \
  '_NS:78' '_NS:182' '_NS:47' \
  '_NS:32' '_NS:171' '_NS:151' '_NS:31' '_NS:44' '_NS:57' '_NS:83' '_NS:189'; do
  if ! rg -q --fixed-strings "$composer_identifier" "$sender_source"; then
    print -u2 "clean-composer identifier is missing: $composer_identifier"
    exit 1
  fi
done
for send_control_guard in \
  'AXHelpers.identifier(element) == nil' \
  'kAXHiddenAttribute as String) != true' \
  'AXHelpers.hasContainedFrame(element, in: room)' \
  'if !actionAttempted, composerMutationAttempted' \
  'if currentValue == body'; do
  if ! rg -q --fixed-strings "$send_control_guard" "$sender_source"; then
    print -u2 "exact Send-control guard is missing: $send_control_guard"
    exit 1
  fi
done

for lock_source in \
  'Sources/KakaoCore/FileLock.swift' \
  'Sources/KakaoCore/Service/LocalService.swift'; do
  if ! rg -q --fixed-strings 'st_nlink == 1' "$lock_source"; then
    print -u2 "hard-link rejection is missing from $lock_source"
    exit 1
  fi
done
if rg -n --fixed-strings \
  -e 'currentValue?.isEmpty == true' \
  -e 'public final class SafeKakaoSender' \
  -e 'public func submit(chat: Chat, body: String)' "$sender_source"; then
  print -u2 'background transport bypass or unsafe empty-composer cleanup found'
  exit 1
fi

if [[ "$(rg -o --fixed-strings 'AXUIElementPerformAction(' Sources --glob '*.swift' | wc -l | tr -d ' ')" != 1 ]] || \
   [[ "$(rg -o --fixed-strings 'AXUIElementSetAttributeValue(' Sources --glob '*.swift' | wc -l | tr -d ' ')" != 1 ]] || \
   ! rg -q --fixed-strings 'AXUIElementPerformAction(' "$helpers_source" || \
   ! rg -q --fixed-strings 'AXUIElementSetAttributeValue(' "$helpers_source"; then
  print -u2 'direct Accessibility mutation escaped the helper boundary'
  exit 1
fi
if [[ "$(rg -o --fixed-strings 'AXHelpers.perform(' Sources --glob '*.swift' | wc -l | tr -d ' ')" != 3 ]] || \
   [[ "$(rg -o --fixed-strings 'AXHelpers.perform(' "$opener_source" | wc -l | tr -d ' ')" != 2 ]] || \
   [[ "$(rg -o --fixed-strings 'AXHelpers.perform(' "$sender_source" | wc -l | tr -d ' ')" != 1 ]] || \
   [[ "$(rg -o --fixed-strings 'AXHelpers.setValue(' Sources --glob '*.swift' | wc -l | tr -d ' ')" != 2 ]] || \
   [[ "$(rg -o --fixed-strings 'AXHelpers.setValue(' "$sender_source" | wc -l | tr -d ' ')" != 2 ]]; then
  print -u2 'Accessibility helper call sites changed'
  exit 1
fi
for sender_action in \
  'AXHelpers.perform(control, kAXPressAction as String)' \
  'AXHelpers.setValue(composer, body)' \
  'AXHelpers.setValue(composer, "")'; do
  if ! rg -q --fixed-strings "$sender_action" "$sender_source"; then
    print -u2 "exact sender action is missing: $sender_action"
    exit 1
  fi
done

if rg -n --fixed-strings --glob '*.swift' \
  -e '/usr/bin/security' \
  -e 'find-generic-password' \
  -e 'com.kakaocli.sqlcipher' \
  -e 'LocalAuthentication' \
  -e 'SecItem' Sources; then
  print -u2 'prompt-capable or persistent Keychain access found'
  exit 1
fi
for state_key_guard in 'lstat(' 'fstat(' 'geteuid()' 'O_NOFOLLOW' 'O_EXCL' 'fsync(' '0o600'; do
  if ! rg -q --fixed-strings "$state_key_guard" Sources/KakaoCore/StateKeyStore.swift; then
    print -u2 "state-key file guard is missing: $state_key_guard"
    exit 1
  fi
done

# The room opener delivers one Return key to the KakaoTalk process itself
# (CGEventPostToPid, confined to BackgroundRoomOpener.swift by the source
# guards above). Session-wide posting, mouse or scroll events, cursor moves
# and front-process changes stay out of the binary.
undefined_symbols="$(nm -u .build/release/kakaocli)"
if print -r -- "$undefined_symbols" | rg \
  '_CGEventPost$|_CGEventPostToPSN|_CGEventTapPostEvent|_CGEventCreateMouseEvent|_CGEventCreateScrollWheelEvent|_CGPostKeyboardEvent|_CGPostMouseEvent|_AXUIElementPostKeyboardEvent|_CGWarpMouseCursorPosition|_CGDisplayMoveCursorToPoint|_CGAssociateMouseAndMouseCursorPosition|_SetFrontProcess|_TransformProcessType'; then
  print -u2 'session-wide event-posting, mouse, cursor, or front-process symbol found in release binary'
  exit 1
fi
if ! print -r -- "$undefined_symbols" | rg -q '_CGEventPostToPid$'; then
  print -u2 'the room opener lost its process-targeted key delivery'
  exit 1
fi

if .build/release/kakaocli send --help | rg -n -- '--key([ ,>]|$)'; then
  print -u2 'database key must not be accepted through argv'
  exit 1
fi
if ! .build/release/kakaocli auth --help | rg -q -- '--key-stdin'; then
  print -u2 'safe stdin database-key setup command is missing'
  exit 1
fi
if ! .build/release/kakaocli migrate confirmed-receipt --help | rg -q -- '--request-id'; then
  print -u2 'verified confirmed-receipt recovery command is missing'
  exit 1
fi
if ! .build/release/kakaocli --help | rg -q 'warmup'; then
  print -u2 'exact-ID warm-up command is missing'
  exit 1
fi
if .build/release/kakaocli warmup --help | rg -n -- '--request-id|--stdin|--foreground|--key([ ,>]|$)'; then
  print -u2 'warm-up command exposes a message or foreground option'
  exit 1
fi

if rg -n --hidden --glob '!.git/**' --glob '!.build/**' \
  -e 'gho_[A-Za-z0-9]{20,}' \
  -e 'whsec_[A-Za-z0-9_]+' \
  -e 'AKIA[0-9A-Z]{16}' \
  -e 'Bearer [A-Za-z0-9._-]{24,}' .; then
  print -u2 'possible committed secret found'
  exit 1
fi

if [[ -n "${PROHIBITED_PRODUCT_NAME:-}" ]]; then
  active=(Sources Tests README.md AGENTS.md CLAUDE.md scripts skills assets)
  if rg -n -i --hidden --glob '!.build/**' -- "$PROHIBITED_PRODUCT_NAME" "${active[@]}"; then
    print -u2 'prohibited product reference found in an active surface'
    exit 1
  fi
elif [[ "${REQUIRE_PROHIBITED_PRODUCT_SCAN:-0}" == 1 ]]; then
  print -u2 'PROHIBITED_PRODUCT_NAME is required for this release gate'
  exit 1
fi

binary_bytes="$(stat -f '%z' .build/release/kakaocli)"
if (( binary_bytes >= 5 * 1024 * 1024 )); then
  print -u2 "release binary is too large: $binary_bytes bytes"
  exit 1
fi

sqlcipher_path="$(otool -L .build/release/kakaocli | awk '/sqlcipher/{print $1; exit}')"
if [[ -z "$sqlcipher_path" ]]; then
  print -u2 'release binary is not linked to SQLCipher'
  exit 1
fi

sqlcipher_minos='unknown'
if [[ -e "$sqlcipher_path" ]]; then
  sqlcipher_minos="$(xcrun vtool -show-build "$sqlcipher_path" 2>/dev/null | awk '/minos/{print $2; exit}')"
  [[ -n "$sqlcipher_minos" ]] || sqlcipher_minos='unknown'
fi
target_minos="$(sed -nE 's/.*\.macOS\(\.v([0-9]+)\).*/\1.0/p' Package.swift | head -1)"
[[ -n "$target_minos" ]] || target_minos='unknown'

portable=true
if [[ "$sqlcipher_path" == /* ]]; then
  portable=false
  print -u2 "source-build diagnostic: SQLCipher uses an absolute install path: $sqlcipher_path"
fi
if [[ "$sqlcipher_minos" != unknown && "$target_minos" != unknown ]]; then
  autoload -Uz is-at-least
  if ! is-at-least "$sqlcipher_minos" "$target_minos"; then
    portable=false
    print -u2 "source-build diagnostic: SQLCipher minOS $sqlcipher_minos exceeds package minOS $target_minos"
  fi
fi

if [[ "${KAKAOCLI_BINARY_RELEASE:-0}" == 1 && "$portable" != true ]]; then
  print -u2 'refusing a non-portable binary release; publish source-only or bundle a compatible @rpath SQLCipher'
  exit 1
fi

print "release checks passed; binary_bytes=$binary_bytes sqlcipher_path=$sqlcipher_path sqlcipher_minos=$sqlcipher_minos portable=$portable"
