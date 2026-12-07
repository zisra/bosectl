#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Aware Mode
# @raycast.mode silent
# @raycast.packageName Bose Control
# @raycast.icon icon.png
# @raycast.description Switch Bose headphones to Aware

open -g "bosecontrol://mode/aware" && echo "Switching to Aware"
