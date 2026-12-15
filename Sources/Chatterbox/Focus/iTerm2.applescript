on run argv
    set targetTTY to item 1 of argv
    set appPath to item 2 of argv
    using terms from application "{{APP_PATH}}"
        tell application appPath
            if targetTTY is "" then
                with timeout of 1 second
                    return tty of current session of current window
                end timeout
            end if
            repeat with terminalWindow in windows
                repeat with terminalTab in tabs of terminalWindow
                    repeat with terminalSession in sessions of terminalTab
                        if tty of terminalSession is targetTTY then
                            select terminalTab
                            select terminalSession
                            select terminalWindow
                            activate
                            return true
                        end if
                    end repeat
                end repeat
            end repeat
        end tell
    end using terms from
    return false
end run
