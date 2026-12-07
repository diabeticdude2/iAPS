#!/bin/bash
# Fork test helper (weekly-report branch) — iOS SIMULATOR ONLY. Never points at a phone.
# Usage: ForkTools/simtest.sh show | status | files | backups | icloud | stop | start | reinstall | snapshot | badsnapshot | reset | delete | break
#        daily | dailytest | dailytoday | dailytestoff | dailyreset | weekly | cleanold | pdf   (feature 2: daily export)
# reset / delete / break close the app first by themselves; start it again with "start" or by tapping its icon.
set -e
cd "$(dirname "$0")/.."
# Find the installed iAPS app in the running simulator (whatever team ID it was built with).
# Prefers the TEST app (…FreeAPS.test, used since 2026-12-05); falls back to an older …FreeAPS build.
APPS=$(xcrun simctl listapps booted 2>/dev/null | grep -oE '"[A-Za-z0-9.-]+\.FreeAPS(\.test)?"' | tr -d '"' | sort -u)
BID=$(echo "$APPS" | grep '\.test$' | head -1)
[ -n "$BID" ] || BID=$(echo "$APPS" | grep -v '\.test$' | head -1)
OLDBID=$(echo "$APPS" | grep -v '\.test$' | head -1)
[ -n "$BID" ] || { echo "No iAPS app found in a running simulator. Run it from Xcode first."; exit 1; }
APP=$(xcrun simctl get_app_container booted "$BID" data) || { echo "App not found in a running simulator ($BID). Run it from Xcode first."; exit 1; }
S="$APP/Documents/freeaps/freeaps_settings.json"
BK="$APP/Library/Application Support/SettingsBackup"
DX="$APP/Library/Application Support/DailyExport"
# Runs a command but gives up after 5 s (the simulator's iCloud folder can hang when iCloud is stuck).
t5() { perl -e 'alarm 5; exec @ARGV' "$@"; }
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
           D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | grep -i "${BID##*.}$" | head -1); [ -n "$D" ] || D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | head -1)
           if [ -z "$D" ]; then echo "No iCloud folder for iAPS in this simulator yet (iCloud off, not signed in, or no save since)."; exit 0; fi
           echo "iCloud folder: ${D##*/}"
           if ! t5 ls "$D/Documents" >/dev/null 2>&1; then
             echo "  iCloud folder is NOT RESPONDING (iCloud stuck or the container is not ready yet). The app keeps its files on the phone."; exit 0
           fi
           for F in "Settings Backups" "Daily Exports" "Weekly Reports" "Reports"; do
             if [ -d "$D/Documents/$F" ]; then
               echo "  $F: $(t5 ls -A "$D/Documents/$F" | wc -l | tr -d ' ') file(s)"
               t5 ls -lA "$D/Documents/$F" | awk 'NR>1{print "      "$6" "$7" "$8"  "$9}' | tail -3
             else
               echo "  $F: folder not created yet"
             fi
           done;;
  reinstall) stopapp; T="/tmp/iaps-reinstall-$(date +%s)"; mkdir -p "$T"
           mv "$S" "$T/" 2>/dev/null || true; mv "$BK" "$T/SettingsBackup" 2>/dev/null || true
           echo "Removed the app settings file AND all on-phone backups (simulates delete + reinstall). Saved to $T";;
  snapshot|badsnapshot)
           DEV="${APP%%/Containers/*}"
           L=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS*/Documents/"Settings Backups"/iAPS-settings-latest.json 2>/dev/null | grep -i "${BID##*.}/Documents" | head -1)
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
           echo "Meal photos on the phone: $(ls "$APP/Library/Application Support/MealPhotos"/*.jpg 2>/dev/null | wc -l | tr -d ' ') ($(du -sh "$APP/Library/Application Support/MealPhotos" 2>/dev/null | cut -f1))"
           DEV="${APP%%/Containers/*}"
           D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | grep -i "${BID##*.}$" | head -1); [ -n "$D" ] || D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | head -1)
           if [ -n "$D" ]; then if t5 ls "$D/Documents" >/dev/null 2>&1; then echo "In iCloud (Daily Exports): $(t5 ls "$D/Documents/Daily Exports" 2>/dev/null | wc -l | tr -d ' ') file(s)"; else echo "In iCloud: NOT RESPONDING (iCloud stuck)"; fi; else echo "No iCloud folder for iAPS in this simulator."; fi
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
  weekly)  echo "Weekly reports on the phone:"; ls -1r "$DX/weekly" 2>/dev/null | head -6 || echo "  none yet"
           echo "On-demand reports on the phone:"; ls -1r "$DX/reports" 2>/dev/null | head -6 || echo "  none yet"
           DEV="${APP%%/Containers/*}"
           D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | grep -i "${BID##*.}$" | head -1); [ -n "$D" ] || D=$(ls -d "$DEV/Library/Mobile Documents/"*FreeAPS* 2>/dev/null | grep -v watchkit | head -1)
           if [ -n "$D" ]; then
             if t5 ls "$D/Documents" >/dev/null 2>&1; then echo "In iCloud: Weekly Reports $(t5 ls "$D/Documents/Weekly Reports" 2>/dev/null | wc -l | tr -d ' ') file(s), Reports $(t5 ls "$D/Documents/Reports" 2>/dev/null | wc -l | tr -d ' ') file(s)"; else echo "In iCloud: NOT RESPONDING (iCloud stuck)"; fi
           fi
           N=$(ls -1t "$DX/reports"/*-summary.json "$DX/weekly"/*-summary.json 2>/dev/null | head -1)
           [ -n "$N" ] || exit 0
           R="${N%-summary.json}.json"
           python3 - "$N" "$R" <<'PY2'
import json,sys,os
p,r=sys.argv[1:]; d=json.load(open(p)); s=d["summary"]; g=s["glucose"]; i=s["insulin"]; c=d["completeness"]; st=d["settings"]
print("\nChecked: %s (%d KB) and full file (%d KB), both valid JSON" % (os.path.basename(p), os.path.getsize(p)//1024, os.path.getsize(r)//1024 if os.path.exists(r) else -1))
if os.path.exists(r): json.load(open(r))
print("  %s  %s -> %s  reason=%s" % (d["range"], d["periodStart"][:16], d["periodEnd"][:16], d["reason"]))
if g.get("readings"):
    print("  glucose: %s readings, TIR %s%%, <70 %s%%, <54 %s%%, >180 %s%%, >250 %s%%" % (g["readings"],g["percentInRange70to180"],g["percentBelow70"],g["percentBelow54"],g["percentAbove180"],g["percentAbove250"]))
    print("           mean %s, CV %s%%, GMI %s%%, min %s, max %s" % (g["mean"],g["cvPercent"],g["gmiPercent"],g["min"],g["max"]))
print("  insulin: SMB %s (%s U), manual %s (%s U), temp basals %s, TDD avg %s" % (i["smbCount"],i["smbUnits"],i["manualBolusCount"],i["manualBolusUnits"],i["tempBasalCount"],s["tddAveragePerFullDay"]))
print("  carbs %s g in %s entries; lows %d, highs %d, manual boluses listed %d, equipment events %d" % (s["carbs"]["total"],s["carbs"]["entries"],len(s["lows"]),len(s["highs"]),len(s["manualBoluses"]),len(s["equipmentEvents"])))
print("  per-day rows %d; loop runs %s ok / %s failed; pump history %s" % (len(s["perDay"]),c["loopRunsSucceeded"],c["loopRunsFailed"],c["pumpHistorySource"]))
print("  settings changes in period %d (history back to %s), alerts %d" % (len(st["changesDuringPeriod"]), str(st["historyReachesBackTo"])[:16], len(st["alerts"])))
for ch in st["changesDuringPeriod"][-5:]: print("    %s %s %s: %s -> %s" % (ch["at"][5:16], ch["file"], ch["key"] or "(file)", str(ch["before"])[:20], str(ch["after"])[:20]))
for a in st["alerts"]: print("   ALERT:",a)
for b in s["manualBoluses"]: print("    manual bolus %s %s U, minutes from meal: %s" % (b["at"][5:16], b["units"], b.get("minutesFromMeal","no meal within 90 min")))
print("  site log entries %d" % len(d.get("siteLog",[])))
for e in d.get("siteLog",[]): print("    %s %s %s %s" % (e["at"][5:16], e["event"], e.get("site",""), e.get("notes","")))
at=d.get("autotune",{}); cur=at.get("current")
print("  autotune: %d run(s) in period, current result: %s" % (len(at.get("runsInPeriod",[])), ("sens %s, carb ratio %s" % (cur.get("sens"), cur.get("carb_ratio"))) if isinstance(cur,dict) else "none"))
ev=d.get("eventSummary",{})
print("  rescue carbs: %s (%s g) — via Hypo Treatment %s, log only %s; equipment problems %s; notes %s" % (ev.get("rescueCarbsCount"),ev.get("rescueCarbsGrams"),ev.get("rescueViaHypoTreatmentCount"),ev.get("rescueLogOnlyCount"),ev.get("equipmentProblems"),ev.get("noteCount")))
h=d.get("health",{})
print("  health: heart-rate hours %d, resting days %d, workouts %d, sleep periods %d, in-bed periods %d %s" % (len(h.get("heartRateHourly",[])),len(h.get("restingHeartRateDaily",[])),len(h.get("workouts",[])),len(h.get("sleep",[])),len(h.get("inBed",[])),("ERRORS: %s" % h["errors"]) if h.get("errors") else ""))
for w in h.get("workouts",[]): print("    workout %s %s %s min" % (w["start"][5:16], w["type"], w["minutes"]))
for sl in h.get("sleep",[]): print("    sleep %s -> %s, %s h asleep" % (sl["asleep"][5:16], sl["awake"][5:16], sl["hoursAsleep"]))
for sl in h.get("inBed",[]): print("    in bed %s -> %s, %s h" % (sl["asleep"][5:16], sl["awake"][5:16], sl["hoursAsleep"]))
print("  meal photos: %d meal(s)" % len(d.get("mealPhotos",[])))
for m in d.get("mealPhotos",[]): print("    %s %s g carbs %s: %s" % (m["at"][5:16], m["carbs"], m.get("name",""), ", ".join(m["files"])))
for l in d.get("podAndSensorLifetimes",[]): print("    %s on %s at %s: %s" % (l["kind"], l["start"][5:16], l.get("site","?"), ("%s h" % l["hours"]) if "hours" in l else ("still on, %s h so far" % l["hoursSoFar"])))
PY2
           ;;
  cleanold) # Removes the fake data the simulator wrote to the REAL app ID's iCloud folder, then deletes that old app
           # from the SIMULATOR only. Never touches the phone.
           DEV="${APP%%/Containers/*}"
           for D in "$DEV/Library/Mobile Documents/"*FreeAPS*; do
             case "$D" in *test*|*watchkit*) continue;; esac
             [ -d "$D/Documents" ] || continue
             for F in "Daily Exports" "Reports" "Weekly Reports" "Settings Backups"; do
               if [ -d "$D/Documents/$F" ]; then echo "Removing simulator test data: ${D##*/}/Documents/$F ($(ls "$D/Documents/$F" | wc -l | tr -d ' ') files)"; rm -rf "$D/Documents/$F"; fi
             done
           done
           if [ -n "$OLDBID" ]; then xcrun simctl uninstall booted "$OLDBID" && echo "Removed the old app ($OLDBID) from the simulator."; fi
           echo "Now in the Simulator menu: Features > Trigger iCloud Sync, so iCloud deletes the files too.";;
  pdf)     P=$(ls -1t "$DX/reports"/*-doctor.pdf 2>/dev/null | head -1)
           [ -n "$P" ] || { echo "No doctor PDF yet. Create Report in the app first."; exit 0; }
           cp "$P" ~/Desktop/ && echo "Copied ${P##*/} to your Desktop." && open ~/Desktop/"${P##*/}";;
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
  *)       echo "Usage: $0 show | status | files | backups | icloud | stop | start | reinstall | snapshot | badsnapshot | reset | delete | break | daily | dailytest | dailytoday | dailytestoff | dailyreset | weekly | cleanold | pdf"; exit 1;;
esac
