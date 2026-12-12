# iAPS-Report

A fork of [iAPS](https://github.com/Artificial-Pancreas/iAPS) that writes its own weekly report, daily data files, settings backups and a doctor PDF straight from the phone. No Nightscout needed for any of it.

The reports are built so you can hand them to an AI assistant (I use Claude) once a week and get a careful, data-backed review of how your loop did and whether any setting is worth changing.

> **Branch:** `weekly-report` · **Based on:** upstream iAPS `main` (8.3.8)

---

## ⚠️ Read this first

**This was built for me, and only me.** It fits my body, my pump, my CGM, my settings and the way I live. It was never designed for anyone else.

I'm sharing it because it has really helped me, and I hope others might get something out of it the same way I did. That's all.

**We are not doctors. We are not experts.** We're just people taking care of our own health. If you use any part of this — the app, the process or the prompt — you are doing it on your own, at your own risk, and you should talk to your own doctor.

- **This is DIY medical software. You are responsible for what it does to you.** It is not approved by the FDA or any other regulator. Nothing here is medical advice.
- **It has been tested by one person (me) on one setup:** Omnipod + Dexcom + AutoISF, glucose in mg/dL. Other pumps, CGMs and settings have not been tested.
- **The fork's own code does not change dosing.** Reports, logs, exports and backups only read data. The one exception is settings restore, which writes back settings you already had, and always shows you a Keep / Undo screen. All dosing still comes from upstream iAPS / oref.
- **An AI review is a second opinion, not a doctor.** You decide every change. Change one thing at a time, and write it down.
- If you have never built and run iAPS yourself, start with [upstream iAPS](https://github.com/Artificial-Pancreas/iAPS) and its docs, not this fork.

---

## Why this exists

I run iAPS with AutoISF. Every Friday I review the past week with Claude: time in range, lows, highs, what the AutoISF factors were doing, and whether a setting should move.

That used to mean pulling data out of Nightscout with scripts on a NAS. It broke in quiet ways:

- Nightscout data came in duplicated, so percentages were wrong unless cleaned.
- An iAPS update silently turned off Nightscout upload. **6½ days of data were lost.**
- The same update reset my AutoISF settings to defaults. I had to rebuild them by hand from screenshots.
- Pod and sensor changes, food and notes lived in separate places, so the review often missed why a low happened.

So I moved the whole thing onto the phone. The app already stores everything the loop does. This fork just writes it out.

### Where the idea and the path came from

None of this started with me. The goal I'm working toward, **Full Closed Loop (FCL)** with AutoISF, and the step-by-step path I followed to get there come from the work of others in the DIY looping community:

- **[bernie4375/FCL-potential-autoISF](https://github.com/bernie4375/FCL-potential-autoISF/)** — **the main source.** The FCL e-book: chapters on FCL settings, AutoISF, meal ISF weights, monitoring and troubleshooting, plus about 20 real case studies. This is where my goal and my step-by-step path came from. Its authors are T1 diabetics and parents of T1 kids, not medical professionals, and they say so too.
- **[ga-zelle/autoISF](https://github.com/ga-zelle/autoISF)** — the home of AutoISF. It holds the AutoISF Quick Guide (the setting ranges and start values I check against) and BerNie's guide for Full Closed Loop.
- **[AndroidAPS docs: Full Closed Loop](https://github.com/openaps/AndroidAPSdocs/blob/master/docs/EN/AdvancedOptions/FullClosedLoop.md)** — the AAPS community's write-up on what FCL is, what it asks of you, and its limits.

If you want to understand *why* the weekly process looks the way it does, read those first. They explain it far better than I can, and they were written by people with much more experience than me.

---

## What the fork adds

All fork screens are under **Settings → Configuration**.

| Feature | What it does |
|---|---|
| **Create Report** | Report for this week so far, or the last 7 / 14 / 30 / 90 days. Share it or save it. |
| **Weekly report (automatic)** | Written by the first loop after **Friday 9 AM**. Covers Friday 9 AM → Friday 9 AM. Two files: a full one (raw data) and a small summary (for the AI review). |
| **Daily files (automatic)** | First loop after midnight writes yesterday. Missed days are filled in later. |
| **Doctor PDF** | Time in range, AGP chart, daily table, every low and long high with the notes around it, current settings and every settings change. mg/dL or mmol/L. Doctors usually ask for 90 days, so that option is built in. |
| **Site & Event Log** | Pod and Dexcom changes with body site, equipment problems (occlusion, pod failure, pulled early…), rescue carbs (log only), and free-text notes. Reports show how long each pod and sensor lasted. |
| **Meal photos** | Photos taken in Add Carbs are linked to that meal (up to 4) and included in reports. |
| **AutoISF factor data** | Which factor won (`acce`, `bg`, `dura`, `pp`) in each BG band, time and SMB units spent at the Auto ISF Max cap, and every loop cycle in the hour before each low. |
| **Settings backup + restore** | Signed backup every time a dosing or safety setting is saved. Repairs reset or missing settings at launch, with a Keep / Undo screen. Restores from iCloud on a new phone. |
| **Import Settings from File** | Restore from a backup file. Shows every old → new value. Range-checks each value and never writes one that is out of range. |
| **Autotune history** | iAPS keeps only the latest autotune result. The fork keeps all of them, so reports can show the trend. Works with **Use Autotune OFF**, so it does not change dosing. |
| **Apple Health (optional)** | Heart rate per hour, resting heart rate, workouts, sleep times. Read only. |
| **Custom AI model ID** | Type a newer model ID for AI food analysis without rebuilding the app. |

**Planned, not built yet:** HTTPS / NAS push of reports, AI nutrition web lookup for named restaurants and brands.

### Where the files go

Everything is saved on the phone first, then copied to **iCloud Drive → iAPS**. If iCloud is down, the app keeps looping and copies later.

| File | Folder | Kept |
|---|---|---|
| Daily file | Daily Exports | 90 days |
| Weekly report (full + summary) | Weekly Reports | Forever |
| On-demand report and doctor PDF | Reports | 90 days |
| Meal photos | Meal Photos | 90 days |
| Settings backups | Settings Backups | 30 days |

---

## The weekly process

This is what I do every week, for my own care. It is not a medical protocol and it was not made by a professional. If you try it, change it to fit you, and keep your doctor in the loop.

### During the week

1. **Log as things happen** in Site & Event Log: pod changes, sensor changes, equipment problems, rescue carbs.
2. **Add a note** for anything unusual: sick, travel, exercise, stress, a meal you forgot to enter.
3. **Take a photo** of meals in Add Carbs when you can.
4. **If you change a setting, write it down** with the date, time, old value, new value and why. Keep this in one running file (I call mine `Settings_Change_Log.md`). This is the most important habit in the whole process.

### Friday morning (before 9 AM)

5. *(Optional)* **Settings → Autotune → Run now**, with **Use Autotune OFF**. This puts a fresh autotune result in the report. Do **not** tap "Save as your Normal Basal Rates" unless you mean it. That one changes dosing.

### Friday after 9 AM

6. The weekly report appears on its own in **iCloud Drive → iAPS → Weekly Reports**.
7. Open your AI assistant. Attach:
   - the `…-summary.json` file (phone) **or** the full file (computer),
   - your settings change log,
   - last week's review, if you have it.
8. Paste the review prompt below.
9. Read the review. **You** decide if anything changes.
10. If you make a change, log it right away, and say what you'll look for next Friday.

### Rules I follow

- **One change at a time.** If two settings move together, you can't tell which one did what.
- **Make changes on Friday, after the report.** Then next week's report covers exactly one full week on the new setting.
- **Judge a change on days 4–7**, not days 1–2.
- **Check the equipment first.** A failing pod or a bad sensor can look exactly like a bad setting.
- **Rescue a low with a small fixed amount**, not a big guess.

---

## The review prompt

This is the kind of prompt I use for my own reviews. It was written for me, not for you, and the AI's answers are not medical advice. Paste it into your AI assistant with the files attached. Fill in the parts in `[brackets]`. Leave out anything that doesn't apply to you.

```text
You are helping me review one week of data from my iAPS closed loop.
I make every decision. You are a careful second opinion, not my doctor.

ABOUT ME
- Pump / CGM: [Omnipod 5 pod / Dexcom G7, etc.]
- Algorithm: iAPS [version] with [AutoISF / plain oref]
- Glucose units: [mg/dL or mmol/L]
- My targets: [e.g. time in range 70–180 above 90%, below 70 under 2%, below 54 at 0%]
- Anything going on this week: [sick, travel, new exercise, nothing]

FILES ATTACHED
- This week's iAPS-Report weekly file (summary or full)
- My settings change log (every change, with date, time and reason)
- Last week's review (if attached)

DO THIS, IN ORDER
1. Data check. Say how many loop cycles and CGM readings are in the file
   and whether any days or hours are missing. If data is missing, say so
   before anything else.
2. Headline numbers. Time in range, below 70, below 54, above 180,
   above 250, mean, CV, GMI, total daily insulin. Compare to last week.
3. Equipment. List pod and sensor changes, how long each lasted, and
   every equipment problem. Point out any high or low that lines up with
   a site or sensor problem.
4. Every low. For each one, look at the hour before it, cycle by cycle:
   SMBs given, carbs entered, manual boluses, which AutoISF factor won.
   Tell me the most likely cause in plain words. Do not guess past
   what the data shows.
5. Long highs. Same method. Was it food, missed carbs, a site problem,
   or the loop not giving enough?
6. Meals. Look at the meal photos. Do the carbs I entered look right
   for what is in the photo? List any that look clearly off.
7. Settings. If I changed a setting since the last review, judge it on
   days 4–7 after the change, against the goal I wrote in the log.
   Did it work, make things worse, or is it too early to tell?
   If I changed it on a day other than Friday, warn me which numbers
   that change makes less reliable.
8. Recommendation. Give AT MOST ONE settings change, or say "hold."
   For a change, give:
   - the setting, current value, new value
   - the data behind it (numbers, not feelings)
   - what should get better, and what could get worse
   - a stop rule: the exact result next week that means "undo it"
   Keep the step small. Never suggest changing two settings at once.
   Check your suggestion against the iAPS / AutoISF documentation
   before you give it.

STYLE
- Plain, direct language. Short sentences. No filler.
- Use tables for numbers.
- If something is uncertain, say it once and say why.
- Put the most important finding at the top.
```

**Tips**

- On a phone, attach only the summary file. The full file is big.
- Keep every review. Next week's review is much better when it can see last week's.
- For a monthly or yearly look, attach several weekly full files on a computer.

---

## Doctor visits

1. **Settings → Create Report**. Optional: type your name under Doctor PDF.
2. Pick **Last 90 days**.
3. **Create Report → Share PDF for Doctor** (AirDrop, Mail, Print or Files).

---

## Building it

You need a Mac, Xcode, and an Apple Developer account. Build it the same way as upstream iAPS.

```bash
git clone --recurse-submodules -b weekly-report https://github.com/diabeticdude2/iAPS.git
cd iAPS
```

1. Put your team ID in `ConfigOverride.xcconfig` as `DEVELOPER_TEAM = YOURTEAMID`. This file is git-ignored. Keep it that way.
2. Open **`FreeAPS.xcworkspace`**, not the `.xcodeproj`. The project file won't find the submodules.
3. Xcode sometimes writes your team ID into `project.pbxproj` and some submodules. **Undo that before you commit.** Don't commit submodule changes.

### After every install or update

Updates have reset settings to factory defaults before. Before you call an update done, check:

1. **Pump:** Max Basal and Max Bolus.
2. **AutoISF block:** every value, against your change log.
3. **UI / UX:** Skip Bolus screen, Temp Target button, statistics range.
4. **Nightscout (if you use it):** URL, secret, Connect, Upload and Fetch on. Then confirm new data shows up within about 10 minutes.
5. **Apple Health permission**, if you use it.
6. **Make a report** and check that it has data.

The fork's settings restore should catch most of this, but check anyway.

---

## Privacy and security

These files hold your health data. Treat them like it.

- **Never post a report, daily file or settings backup publicly.** Not in a GitHub issue, not on Discord. Strip it first.
- Report files are plain JSON. Anyone with access to your iCloud Drive can read them. **Turn on two-factor for your Apple ID.**
- Settings backups are signed (so tampering is caught) but **not encrypted**.
- Backups never include your Nightscout secret or AI API keys.
- Upstream iAPS stores AI API keys in plain app settings. They end up in unencrypted iPhone backups on a computer. **Use encrypted local backups**, or don't back up to a computer.
- Sending a report to an AI service sends your health data to that company. Check their privacy terms, and turn off "use my data for training" if they offer it.
- Your Apple team ID and bundle ID go in `ConfigOverride.xcconfig`, which is git-ignored. Don't hard-code them anywhere else.

---

## Known limits

- **Auto ISF Max cap numbers use the setting in place when the report is made.** If you change Auto ISF Max in the middle of a week, the cap numbers for the days before the change are off. Change it on Friday.
- Apple Health can only be read while the phone is unlocked. The daily file waits for the first unlock after midnight (up to 12 hours, then it's written without Health data).
- A meal photo only links to a meal saved from the same Add Carbs screen within 60 minutes.
- Only tested with Omnipod, Dexcom and mg/dL.

---

## Credits and license

Built on [iAPS](https://github.com/Artificial-Pancreas/iAPS) by the Artificial Pancreas community, which builds on OpenAPS, Loop and FreeAPS X. All dosing logic is theirs.

AutoISF by [ga-zelle](https://github.com/ga-zelle/autoISF). The Full Closed Loop approach follows the FCL e-book at [bernie4375/FCL-potential-autoISF](https://github.com/bernie4375/FCL-potential-autoISF/), BerNie's guide in the AutoISF repo, and the [AndroidAPS FCL docs](https://github.com/openaps/AndroidAPSdocs/blob/master/docs/EN/AdvancedOptions/FullClosedLoop.md).

Same license as upstream iAPS. See [LICENSE](LICENSE).
