#!/bin/bash

# @raycast.schemaVersion 1
# @raycast.title Toggle Noise Cancellation
# @raycast.mode silent
# @raycast.packageName Bose Control
# @raycast.icon icon.png
# @raycast.description Turn noise cancellation on Bose headphones on or off

open -g "bosecontrol://noise-cancellation/toggle" && echo "Toggling noise cancellation"
