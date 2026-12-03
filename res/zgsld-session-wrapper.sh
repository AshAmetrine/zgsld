#!/bin/sh

# ZGSLD session wrapper.
# Sources login profiles for all sessions and X profiles for X11 sessions.

load_profiles() {
    [ -f /etc/profile ] && . /etc/profile
    [ -f "$HOME/.profile" ] && . "$HOME/.profile"
    if [ "${XDG_SESSION_TYPE-}" = x11 ]; then
        [ -f /etc/xprofile ] && . /etc/xprofile
        [ -f "$HOME/.xprofile" ] && . "$HOME/.xprofile"
    fi
    :
}

load_profiles
exec "$@"
