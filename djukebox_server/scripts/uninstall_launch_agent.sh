#!/bin/bash
# Remove the djukebox launch agent. Keeps the database and logs.
set -u
LABEL=com.brianm998.djukebox
SVC="gui/$(id -u)/$LABEL"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
INSTALL_DIR="$HOME/Library/Application Support/DJukebox"
BIN_DIR="$INSTALL_DIR/bin"

[ "$(id -u)" -ne 0 ] || { echo "error: do not run as root" >&2; exit 1; }

# read before the plist goes; a relative path is relative to the agent's
# working directory
DB="$(plutil -extract EnvironmentVariables.DJUKEBOX_DB_PATH raw -o - "$PLIST" 2>/dev/null)" || DB=""
case "$DB" in ''|/*) ;; *) DB="$INSTALL_DIR/$DB";; esac

if launchctl print "$SVC" >/dev/null 2>&1; then
  launchctl bootout "$SVC" || true
  n=0
  while launchctl print "$SVC" >/dev/null 2>&1 && [ $n -lt 30 ]; do sleep 1; n=$((n+1)); done
  if launchctl print "$SVC" >/dev/null 2>&1; then echo "error: agent did not unload" >&2; exit 1; fi
fi
rm -f "$PLIST"
rm -rf "$BIN_DIR"
# the installer's note about an unfinished first install goes with the plist
rm -f "$INSTALL_DIR/first-install-without-database"
echo "djukebox launch agent removed."
if [ -n "$DB" ]; then
  echo "kept: the database $DB"
else
  echo "kept: the database (no installed settings to say where it is)"
fi
echo "kept: logs in $HOME/Library/Logs/djukebox"
exit 0
