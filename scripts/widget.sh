#!/bin/bash
# Installs or updates the Plasma widget for the current user.
set -e
cd "$(dirname "$0")/.."
if kpackagetool6 -t Plasma/Applet -s com.panayotis.keeper >/dev/null 2>&1; then
  kpackagetool6 -t Plasma/Applet -u plasmoid/package
else
  kpackagetool6 -t Plasma/Applet -i plasmoid/package
fi
echo "restart plasmashell to load it: systemctl --user restart plasma-plasmashell"
