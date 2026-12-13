#!/bin/sh
# Renders the social preview card (public/og.png, 1200x630) from tools/og-card.html.
set -e
cd "$(dirname "$0")"
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --disable-gpu --hide-scrollbars \
  --force-device-scale-factor=1 --window-size=1200,630 --screenshot="$PWD/../public/og.png" "file://$PWD/og-card.html" 2>/dev/null
echo "wrote public/og.png"
