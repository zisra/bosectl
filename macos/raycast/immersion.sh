#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Immersion Mode
# @raycast.mode silent
# @raycast.packageName Bose Control
# @raycast.icon icon.png
# @raycast.description Switch Bose headphones to Immersion

open -g "bosecontrol://mode/immersion" && echo "Switching to Immersion"
