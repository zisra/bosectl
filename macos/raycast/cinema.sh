#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Cinema Mode
# @raycast.mode silent
# @raycast.packageName Bose Control
# @raycast.icon icon.png
# @raycast.description Switch Bose headphones to Cinema

open -g "bosecontrol://mode/cinema" && echo "Switching to Cinema"
