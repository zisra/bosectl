#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Turn Off Headphones
# @raycast.mode silent
# @raycast.packageName Bose Control
# @raycast.icon icon.png
# @raycast.description Turn off the connected Bose headphones

if ! pgrep -xq BoseControl; then
    echo "Open Bose Control first"
    exit 1
fi

# A notification instead of a bosecontrol:// link, because websites can open links.
osascript -l JavaScript -e '
    ObjC.import("Foundation");
    $.NSDistributedNotificationCenter.defaultCenter
        .postNotificationNameObjectUserInfoDeliverImmediately("org.bosectl.BoseControl.turnOff", $(), $(), true);
' >/dev/null && echo "Turning off headphones"
