#!/bin/bash
# Restarts a Mac that lost its login session, so that its automatic login brings Cantrip back.
#
# When the session ends without a restart (macOS kills WindowServer after 40 s without an answer), the
# login window stays up and nothing of the user's runs: automatic login only happens at boot, and
# outside a session the Keychain is locked, so no host started there could read its pairing key or
# the agents' sign-ins. Only a restart logs in again by itself.
#
#   sudo Scripts/lost-login-restart.sh install     # needs an administrator; docs/headless.md
#   sudo Scripts/lost-login-restart.sh uninstall
#   Scripts/lost-login-restart.sh status
#
# It changes no setting. It restarts only when all of this holds: automatic login is on and FileVault
# off (otherwise a restart would stop at a password), that user was logged in since this boot, the
# session has been gone for WAIT seconds, nobody else is logged in at the screen, and it didn't
# restart the Mac in the last SPACING seconds.
set -uo pipefail

LABEL=com.cantrip.lost-login-restart
WAIT=600
SPACING=21600
PROGRAM=/usr/local/libexec/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist
STATE=/var/db/$LABEL
LOG=/var/log/$LABEL.log
PATH=/usr/bin:/bin:/usr/sbin:/sbin
# Tests put their own commands first. Never for root: the job can't be pointed anywhere else.
if [ "$(/usr/bin/id -u)" != 0 ] && [ -n "${LOST_LOGIN_TEST_DIR:-}" ]; then
    PATH="$LOST_LOGIN_TEST_DIR/bin:$PATH"
    STATE="$LOST_LOGIN_TEST_DIR/state"
    LOG="$LOST_LOGIN_TEST_DIR/log"
fi

now() { date +%s; }
say() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
login_user() { defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null; }
booted() { sysctl -n kern.boottime | sed -n 's/^{ sec = \([0-9]*\),.*/\1/p'; }
number() { local n; n=$(cat "$STATE/$1" 2>/dev/null); [[ "$n" =~ ^[0-9]+$ ]] && echo "$n" || echo 0; }
keep() { echo "$2" > "$STATE/$1.new" && mv -f "$STATE/$1.new" "$STATE/$1"; }

# Why a restart wouldn't log in by itself; nothing when it would.
blocked() {
    [ -n "$(login_user)" ] || { echo "automatic login is off"; return; }
    id -u "$(login_user)" > /dev/null 2>&1 || { echo "the automatic login's user doesn't exist"; return; }
    case "$(fdesetup status 2>/dev/null)" in "FileVault is Off."*) ;; *) echo "FileVault isn't off" ;; esac
}

tick() {
    local why user boot at gone
    mkdir -p "$STATE" || exit 1
    at=$(now) boot=$(booted)
    [[ "$boot" =~ ^[0-9]+$ ]] || exit 0
    # A new boot starts over: nobody has been logged in yet.
    [ "$(number boot)" = "$boot" ] || { rm -f "$STATE/seen" "$STATE/gone"; keep boot "$boot"; }
    user=$(login_user)
    if [ -n "$user" ] && launchctl print "gui/$(id -u "$user" 2>/dev/null)" > /dev/null 2>&1; then
        [ -e "$STATE/seen" ] || keep seen "$at"
        if [ -e "$STATE/gone" ]; then say "the login session is back"; rm -f "$STATE/gone"; fi
        return
    fi
    # Someone else at the screen, or no session yet since this boot: not a lost one.
    [ "$(stat -f %Su /dev/console 2>/dev/null)" = root ] && [ -e "$STATE/seen" ] || { rm -f "$STATE/gone"; return; }
    gone=$(number gone)
    # The clock was set back: count again.
    if [ "$gone" = 0 ] || [ "$gone" -gt "$at" ]; then
        keep gone "$at"
        say "the login session ended without a restart"
        return
    fi
    [ $((at - gone)) -ge "$WAIT" ] || return
    why=$(blocked)
    if [ -z "$why" ] && [ "$(number restarted)" != 0 ] && [ $((at - $(number restarted))) -lt "$SPACING" ]; then
        why="it already restarted this Mac in the last $((SPACING / 3600)) hours"
    fi
    if [ -n "$why" ]; then
        [ "$(cat "$STATE/told" 2>/dev/null)" = "$gone $why" ] || say "not restarting: $why. Log in at the Mac to bring Cantrip back"
        keep told "$gone $why"
        return
    fi
    # Saved first: a restart that can't be remembered could repeat forever.
    keep restarted "$at" || { say "not restarting: its state can't be saved"; return; }
    say "no login session for $((at - gone)) s; restarting so that $user is logged in again"
    shutdown -r now
}

plist() {
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>$PROGRAM</string>
		<string>tick</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>StartInterval</key>
	<integer>60</integer>
	<key>ProcessType</key>
	<string>Background</string>
</dict>
</plist>
PLIST
}

need_root() { [ "$(/usr/bin/id -u)" = 0 ] || { echo "This needs an administrator: sudo $0 $1" >&2; exit 1; }; }

case "${1:-}" in
tick) tick ;;
plist) plist ;;
install)
    need_root install
    why=$(blocked)
    [ -z "$why" ] || { echo "Not installed: $why, so a restart would wait for a password." >&2; exit 1; }
    set -e
    # A copy only root can change: the job runs as root and must not run a file in the user's folder.
    install -d -o root -g wheel -m 755 /usr/local/libexec
    install -o root -g wheel -m 755 "$0" "$PROGRAM"
    install -d -o root -g wheel -m 700 "$STATE"
    plist > "$PLIST"
    chown root:wheel "$PLIST"
    chmod 644 "$PLIST"
    launchctl bootout "system/$LABEL" 2>/dev/null || true
    launchctl bootstrap system "$PLIST"
    echo "Installed. After $((WAIT / 60)) minutes without its login session this Mac restarts. Remove: sudo $0 uninstall"
    ;;
uninstall)
    need_root uninstall
    launchctl bootout "system/$LABEL" 2>/dev/null
    rm -f "$PLIST" "$PROGRAM" "$LOG"
    rm -rf "$STATE"
    echo "Removed."
    ;;
status)
    if [ -e "$PLIST" ]; then echo "Installed ($PLIST)."; else echo "Not installed."; fi
    [ ! -r "$LOG" ] || tail -n 5 "$LOG"
    ;;
*)
    echo "usage: $0 install|uninstall|status" >&2
    exit 64
    ;;
esac
