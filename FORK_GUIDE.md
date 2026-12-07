# iAPS-Report fork — user guide

What this fork adds to iAPS, and how to use it. Nothing below changes dosing unless it says so.

## Where things are

All fork screens are under **Settings → Configuration**:

| Button | What it does |
|---|---|
| Import Settings from File | Restore settings from a backup file, with a review of every change |
| Create Report | Report for this week so far, or the last 7 / 14 / 30 / 90 days, to share or save |
| Site & Event Log | Pod and Dexcom sensor changes with body site; equipment problems; rescue carbs (log only); notes for the review |

## Automatic files (nothing to do)

| File | When | Where (iCloud Drive) | Kept |
|---|---|---|---|
| Daily file | First loop after midnight writes yesterday; missed days are filled in | Daily Exports | 90 days |
| Weekly report (full + small summary) | First loop after Friday 9 AM; covers Friday 9 AM → Friday 9 AM | Weekly Reports | Forever |
| On-demand report (Create Report) | When you tap it | Reports | 90 days |
| Meal photos | When you save a meal that has a photo | Meal Photos | 90 days |
| Settings backups | Every time a dosing/safety setting is saved | Settings Backups | 30 days |

Every file is saved on the phone first. If iCloud is down, the app keeps working and copies the files later.

## Weekly review on the phone

1. Open the Claude app and attach the **summary** file (`…-summary.json`) from Files → iCloud Drive → Weekly Reports.
2. Ask for the weekly review. The finished review is saved as a document you can read on the phone.
3. The full file (raw data) is for reviews on the Mac and for monthly / yearly reviews.

## PDF for doctor visits

1. Settings → **Create Report**. Optional: type your name under **Doctor PDF** (printed on every page).
2. Pick **Last 90 days** (or any period) → **Create Report** → **Share PDF for Doctor** (AirDrop, Mail, Print, Files).
3. Pages: summary (time in range with hours, mean, GMI, CV, TDD, SMB vs manual bolus, carbs, lows, rescue carbs,
   pod/sensor changes, equipment problems) · glucose by time of day (AGP: median, 25–75 %, 5–95 %) · daily table ·
   lows and long highs, each with the notes logged from 3 h before until 1 h after it (meals, rescue carbs,
   problems, site changes, notes) · current settings and every settings change in the period.
4. The PDF is also saved to iCloud Drive → Reports (deleted after 90 days).

## Autotune for reports (without changing dosing)

iAPS keeps only the latest autotune result. This fork keeps every result, so reports can show how autotune's
suggested basal, ISF and carb ratio change over the weeks.

To run it when you want it in a report:

1. Settings → **Autotune**.
2. Leave **Use Autotune OFF**.
3. Tap **Run now** and wait for the result.
4. Done. The result is saved and appears in the next daily file and every report covering that day.

Why leave it off: with Use Autotune **off**, the loop ignores the autotune result for dosing (checked in the code:
`makeProfiles` passes the autotune file only when Use Autotune is on). Turning it on, even briefly, makes the loop
dose from autotune's values until you turn it off again.

**Do not tap "Save as your Normal Basal Rates"** on the Autotune screen unless you really want autotune's basal
rates to replace your basal profile. That button changes dosing.

## Site & Event Log

- Pick the body site, add a note if you want, set **When** back if you are logging after the fact, then tap the button.
- Pod: **Log Pod Change**. Sensor: **Change** (new sensor on), **Start** (warm-up started), **Stop** (ended or pulled).
- Swipe left on an entry under Recent to delete a mistake.
- Reports show how long each pod and sensor lasted.
- **Equipment Problem**: pick the type (occlusion, pod failure, pulled early, sensor failure, site problem…), add notes, Log Problem.
- **Rescue Carbs (log only)**: pick 4 / 8 / 15 / 20 g (or adjust), what you took, Log. These carbs are **not** given to the loop.
  To give rescue carbs to the loop with SMBs paused, use **Add Carbs → Hypo Treatment** instead — those are marked as rescue carbs automatically.
- **Note**: free text for the weekly review (illness, travel, exercise, stress…).

## Meal photos

- In Add Carbs, take a photo, or press and hold the camera button → **Choose from Library**.
- Save the meal as usual. The photo is linked to that meal (up to 4 photos per meal).
- A photo is only linked to a meal saved in the same Add Carbs screen, within 60 minutes. Closing Add Carbs without saving drops it.

## AI food analysis: use a newer model without a rebuild

The app's model lists are built in, so a new AI model used to need a rebuild. In Add Carbs → food search settings
(gear) → **Custom Model ID (advanced)**, type the provider's exact model ID (for example `claude-fable-5-2`).

- Empty box = the model picked in the list is used.
- The model picked in the list still sets speed and timeouts, so pick the closest one.
- Only letters, numbers and `. - _ : /` are accepted; anything else is ignored (shown in red) and the list model is used.
- A wrong ID shows the provider's error (for example "model not found") when you analyse food; fix the box.

## Apple Health: heart rate, workouts, sleep

- Turn it on once: **Settings → Create Report → Allow Heart Rate, Workouts & Sleep**. Read only; nothing is written to Health.
- Reports and daily files include heart rate per hour (avg/min/max), resting heart rate per day, workouts, and sleep
  (asleep/awake times, no stages).
- Apple Health can only be read while the phone is unlocked, so the daily file is written the first time the phone
  is unlocked after midnight (at the latest 12 hours after midnight, then without Health data).
- Apple never tells an app what you allowed. If reports show no heart rate, check Health → Sharing → Apps → iAPS.

## Safety rules for this fork

- The simulator and the phone test app build as **iAPS Test** (own app ID, iCloud folder and App Group), so test data never mixes with the real app.
- The test app must never be connected to Nightscout, the real pod or the real Dexcom.
- Any future "apply this suggested change" button must require a human tap for every single change.

## Testing helper (Mac, simulator only)

`ForkTools/simtest.sh daily | weekly | icloud | dailytoday | dailytestoff | cleanold | …` — run without arguments for the full list.
