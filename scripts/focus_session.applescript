-- focus_session.applescript
--
-- Args:
--   1: session uuid   (required; the part after ":" in ITERM_SESSION_ID)
--   2: iTerm app name ("" -> "iTerm")
--
-- Selects the window, then its tab, then the session, so keyboard focus
-- returns to the Neovim session after inverse SyncTeX. Selecting only the
-- session makes it active inside its tab and leaves the window and tab alone.
--
-- `using terms from application "iTerm"` is load-bearing: AppleScript loads
-- an app's scripting dictionary at compile time only when the app name is a
-- string literal. `itermApp` is a runtime variable, so without this wrapper
-- iTerm verbs fail with error -2741. Do not remove it.

on run argv
    set targetID to item 1 of argv
    set itermApp to item 2 of argv
    if itermApp is "" then set itermApp to "iTerm"

    using terms from application "iTerm"
        tell application itermApp
            repeat with w in windows
                repeat with t in tabs of w
                    repeat with s in sessions of t
                        set sid to id of s as text
                        set uid to unique ID of s as text
                        if sid is targetID or uid is targetID then
                            select w
                            select t
                            select s
                            return "focused"
                        end if
                    end repeat
                end repeat
            end repeat
        end tell
    end using terms from
    return "not_found"
end run
