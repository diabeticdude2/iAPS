#!/bin/bash
# Fork test helper (weekly-report branch) — iOS SIMULATOR ONLY. Never points at a phone.
# Usage: ForkTools/simtest.sh show | status | files | backups | icloud | stop | start | reinstall | snapshot | badsnapshot | reset | delete | break
#        daily | dailytest | dailytoday | dailytestoff | dailyreset   (feature 2: daily export)
# reset / delete / break close the app first by themselves; start it again with "start" or by tapping its icon.
set -e
cd "$(dirname "$0")/.."
# Find the installed iAPS app in the running simulator (whatever team ID it was built with).
BID=$(xcrun simctl listapps booted 2>/dev/null | grep -oE '"[A-Za-z0-9.-]+\.FreeAPS"' | tr -d '"' | sort -u | head -1)
[ -n "$BID" ] || { echo "No iAPS app found in a running simulator. Run it from Xcode first."; exit 1; }
APP=$(xcrun simctl get_app_container booted "$BID" data) || { echo "App not found in a running simulator ($BID). Run it from Xcode first."; exit 1; }
S="$APP/Documents/freeaps/freeaps_settings.json"
BK="$APP/Library/Application Support/SettingsBackup"
DX="$APP/Library/Application Support/DailyExport"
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
  snapshot|badsnapshot)
           DEV="${APP%%/Containers/*}"
           L=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS*/Documents/"Settings Backups"/iAPS-settings-latest.json 2>/dev/null | head -1)
           [ -n "$L" ] || { echo "No iCloud backup found yet. Save a setting in the app first."; exit 1; }
           OUT="$APP/Documents/import-test-$1.json"
           python3 - "$L" "$OUT" "$1" <<'PY2'
import json,sys,base64
src,out,mode=sys.argv[1:]
b=json.load(open(src))
done=[]
if mode=="badsnapshot":
    for e in b["files"]:
        p=json.loads(base64.b64decode(e["payload"]))
        if e["file"]=="settings/settings.json":
            p["maxBolus"]=50; done.append("Max Bolus 50 (out of range)")
        if e["file"]=="freeaps/freeaps_settings.json":
            p["smbDeliveryRatioMax"]=1.5; p["autoisf_max"]=1.9
            done += ["SMB ratio max 1.5 (out of range)","Auto ISF Max 1.9 (in range)"]
        e["payload"]=base64.b64encode(json.dumps(p).encode()).decode()
json.dump(b,open(out,"w"),indent=2)
print("Wrote",out.split("/")[-1],"-> Files app: On My iPhone > iAPS")
print("Files in this backup:",", ".join(e["file"] for e in b["files"]))
if mode=="badsnapshot":
    print("Edited:",", ".join(done) if done else "nothing","- signature now invalid.")
    if "settings/settings.json" not in [e["file"] for e in b["files"]]:
        print("NOTE: no pump settings in this backup, so Max Bolus could not be edited.")
PY2
           ;;
  files)   for f in freeaps/freeaps_settings.json settings/settings.json preferences.json settings/basal_profile.json settings/insulin_sensitivities.json settings/carb_ratios.json settings/bg_targets.json; do
             if [ -f "$APP/Documents/$f" ]; then echo "  present  $f"; else echo "  MISSING  $f"; fi
           done
           [ -f "$APP/Documents/settings/settings.json" ] && echo "Pump settings: $(cat "$APP/Documents/settings/settings.json" | tr -d '\n ')";;
  daily|dailytest) echo "Daily export files on the phone (newest first):"
           ls -1r "$DX/exports" 2>/dev/null | head -10 || echo "  none yet"
           echo "Pump archive days: $(ls "$DX/pump-archive" 2>/dev/null | wc -l | tr -d ' ')"
           DEV="${APP%%/Containers/*}"
           D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | head -1)
           if [ -n "$D" ]; then echo "In iCloud (Daily Exports): $(ls "$D/Documents/Daily Exports" 2>/dev/null | wc -l | tr -d ' ') file(s)"; else echo "No iCloud folder for iAPS in this simulator."; fi
           if [ "$1" = dailytest ]; then N=$(ls -1 "$DX/exports"/iAPS-daily-TEST-today.json 2>/dev/null)
           else N=$(ls -1r "$DX/exports"/iAPS-daily-20*.json 2>/dev/null | head -1)
                [ -n "$N" ] || N=$(ls -1 "$DX/exports"/iAPS-daily-TEST-today.json 2>/dev/null); fi
           [ -n "$N" ] || exit 0
           python3 - "$N" <<'PY2'
import json,sys,os
p=sys.argv[1]; d=json.load(open(p))
c=d["completeness"]; s=d["settings"]; ps=d["pumpSummary"]
print("\nChecked:",os.path.basename(p),"(%d KB, valid JSON)"%(os.path.getsize(p)//1024))
print("  day %s  reason=%s  generated %s"%(d["day"],d["exportReason"],d["generatedAt"]))
print("  glucose readings %s of %s slots, loop decisions %s, loop runs %s ok / %s failed"%(c["glucoseReadings"],c["expectedFiveMinuteSlots"],c["loopCyclesWithDecision"],c["loopRunsSucceeded"],c["loopRunsFailed"]))
print("  glucose gaps >15 min: %d, loop gaps >15 min: %d"%(len(c["glucoseGapsOver15Min"]),len(c["loopGapsOver15Min"])))
for k,lab in (("glucoseGapsOver15Min","glucose"),("loopGapsOver15Min","loop")):
    for g in c[k]: print("    %s gap %s -> %s (%s min)"%(lab,g["from"][11:16],g["to"][11:16],g["minutes"]))
print("  pump history: %s, %d events, SMB %s (%s U), manual bolus %s (%s U), temp basals %s"%(c["pumpHistorySource"],len(d["pumpEvents"]),ps["smbCount"],ps["smbUnits"],ps["manualBolusCount"],ps["manualBolusUnits"],ps["tempBasalCount"]))
print("  meals %d, overrides %d, temp targets %d, TDD entries %d"%(len(d["meals"]),len(d["overrides"]),len(d["tempTargets"]),len(d["tdd"])))
print("  settings files %d, changes since last export %d, alerts %d"%(len(s["current"]),len(s["changesSincePreviousExport"]),len(s["alerts"])))
for a in s["alerts"]: print("   ALERT:",a)
PY2
           ;;
  dailytoday) touch "$APP/Documents/daily-export-test-today"
           echo "Test flag set. Within 10 min of the next loop (or right after an app restart), today-so-far is written as iAPS-daily-TEST-today.json (phone only, Debug builds only). Then run: $0 daily";;
  dailytestoff) rm -f "$APP/Documents/daily-export-test-today" "$DX/exports/iAPS-daily-TEST-today.json"
           echo "Test mode off: removed the test flag and the TEST-today file. Real daily files are untouched.";;
  dailyreset) stopapp; rm -rf "$DX"; rm -f "$APP/Documents/daily-export-test-today"
           echo "Removed all daily export files, the pump archive and the test flag. Start the app: every finished day is written again.";;
  stop)    stopapp; echo "App closed.";;
  start)   xcrun simctl launch booted "$BID" >/dev/null && echo "App started.";;
  reset)   stopapp; python3 - "$S" <<'PY'
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d['autoisf_max']=1.2; json.dump(d,open(p,'w'),indent=2)
PY
           echo "Set Auto ISF Max back to factory default 1.2 (simulates the Oct 2 reset). Now: $(val)";;
  delete)  stopapp; mv "$S" "/tmp/freeaps_settings.removed-$(date +%s).json"; echo "Moved the settings file away (simulates a lost file).";;
  break)   stopapp; echo 'this is not json' > "$S"; echo "Overwrote the settings file with junk (simulates a corrupt file).";;
  *)       echo "Usage: $0 show | status | files | backups | icloud | stop | start | reinstall | snapshot | badsnapshot | reset | delete | break | daily | dailytest | dailytoday | dailytestoff | dailyreset"; exit 1;;
esac
