on run argv
    set targetTTY to item 1 of argv
    set appPath to item 2 of argv
    using terms from application "{{APP_PATH}}"
        tell application appPath
            if targetTTY is "" then
                with timeout of 1 second
                    return tty of focused terminal of selected tab of front window
                end timeout
            end if
            repeat with terminalWindow in windows
                repeat with terminalTab in tabs of terminalWindow
                    repeat with terminalPane in terminals of terminalTab
                        if tty of terminalPane is targetTTY then
                            focus terminalPane
                            return true
                        end if
                    end repeat
                end repeat
            end repeat
        end tell
    end using terms from
    return false
end run
