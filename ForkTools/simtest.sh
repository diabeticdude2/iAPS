#!/bin/bash
# Fork test helper (weekly-report branch) — iOS SIMULATOR ONLY. Never points at a phone.
# Usage: ForkTools/simtest.sh show | status | backups | icloud | stop | start | reinstall | reset | delete | break
# reset / delete / break close the app first by themselves; start it again with "start" or by tapping its icon.
set -e
cd "$(dirname "$0")/.."
# Find the installed iAPS app in the running simulator (whatever team ID it was built with).
BID=$(xcrun simctl listapps booted 2>/dev/null | grep -oE '"[A-Za-z0-9.-]+\.FreeAPS"' | tr -d '"' | sort -u | head -1)
[ -n "$BID" ] || { echo "No iAPS app found in a running simulator. Run it from Xcode first."; exit 1; }
APP=$(xcrun simctl get_app_container booted "$BID" data) || { echo "App not found in a running simulator ($BID). Run it from Xcode first."; exit 1; }
S="$APP/Documents/freeaps/freeaps_settings.json"
BK="$APP/Library/Application Support/SettingsBackup"
stopapp() { xcrun simctl terminate booted "$BID" >/dev/null 2>&1 || true; sleep 1; }
val() { python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get('autoisf_max','(missing)'))" "$S" 2>/dev/null || echo "(file missing or unreadable)"; }
case "$1" in
  show)    echo "Auto ISF Max in live settings file: $(val)";;
  backups) echo "Backups of the app settings file (newest first):"
           ls -1r "$BK/freeaps__freeaps_settings.json" 2>/dev/null | head -5 || echo "  none yet"
           echo "Count: $(ls "$BK/freeaps__freeaps_settings.json" 2>/dev/null | wc -l | tr -d ' ')";;
  status)  PID=$(xcrun simctl spawn booted launchctl list 2>/dev/null | grep -F "$BID" | grep -v watchkit | awk '{print $1}' | head -1)
           if [ -n "$PID" ] && [ "$PID" != "-" ]; then echo "App running: YES (pid $PID)"; else echo "App running: no"; fi
           if [ -f "$S" ]; then echo "Settings file last changed: $(stat -f '%Sm' -t '%H:%M:%S' "$S")"; else echo "Settings file: MISSING"; fi
           echo "Auto ISF Max: $(val)"
           echo "Last 3 repair events (newest last):"
           python3 - "$BK/restore-events.json" <<'PY2'
import json,sys
try: ev=json.load(open(sys.argv[1]))
except Exception as e: print("  none / unreadable:",e); sys.exit()
for e in ev[-3:]: print("  %s  %-16s fields=%s  resolution=%s" % (e.get('date'), e.get('reason'), [f.get('key') or 'Entire file' for f in e.get('fields',[])], e.get('resolution')))
PY2
           ;;
  icloud)  DEV="${APP%%/Containers/*}"
           D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | head -1)
           if [ -z "$D" ]; then echo "No iCloud folder for iAPS in this simulator yet (iCloud off, not signed in, or no save since)."; exit 0; fi
           echo "iCloud folder: ${D##*/}"
           ls -l "$D/Documents/Settings Backups" 2>/dev/null | awk 'NR>1{print "  "$6" "$7" "$8"  "$9}' || echo "  (no Settings Backups folder yet)";;
  reinstall) stopapp; T="/tmp/iaps-reinstall-$(date +%s)"; mkdir -p "$T"
           mv "$S" "$T/" 2>/dev/null || true; mv "$BK" "$T/SettingsBackup" 2>/dev/null || true
           echo "Removed the app settings file AND all on-phone backups (simulates delete + reinstall). Saved to $T";;
  stop)    stopapp; echo "App closed.";;
  start)   xcrun simctl launch booted "$BID" >/dev/null && echo "App started.";;
  reset)   stopapp; python3 - "$S" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d['autoisf_max']=1.2; json.dump(d,open(p,'w'),indent=2)
PY
           echo "Set Auto ISF Max back to factory default 1.2 (simulates the Oct 2 reset). Now: $(val)";;
  delete)  stopapp; mv "$S" "/tmp/freeaps_settings.removed-$(date +%s).json"; echo "Moved the settings file away (simulates a lost file).";;
  break)   stopapp; echo 'this is not json' > "$S"; echo "Overwrote the settings file with junk (simulates a corrupt file).";;
  *)       echo "Usage: $0 show | status | backups | icloud | stop | start | reinstall | reset | delete | break"; exit 1;;
esac
