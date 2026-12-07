#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Quiet Mode
# @raycast.mode silent
# @raycast.packageName Bose Control
# @raycast.icon icon.png
# @raycast.description Switch Bose headphones to Quiet

open -g "bosecontrol://mode/quiet" && echo "Switching to Quiet"
