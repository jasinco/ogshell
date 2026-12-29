#!/bin/sh
niri msg pick-color | sed -n 's/^Hex: //p' | wl-copy
