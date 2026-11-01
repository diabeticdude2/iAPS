# STOP — read before installing this fork on a real phone

Current phase (2026-10-31): **Xcode Simulator only.** Phone install is a later phase.

The live iAPS on the phone stays untouched. The test build installs as a SEPARATE app. Before that first install, every item must be checked:

- [ ] **Different bundle ID** from the live iAPS (set in ConfigOverride.xcconfig, never committed).
- [ ] **Different APP_GROUP_ID** — the default `group.com.<TEAM>.loopkit.LoopGroup` would be shared with the live app.
- [ ] **Nightscout NOT configured** in the test app. The live app has Fetch ON and stores carbs fetched from Nightscout → the real loop would dose for test carbs.
- [ ] **Pump Simulator + Glucose Simulator only.** Never pair the Omnipod or connect the Dexcom from the test app.
- [ ] **Deny Apple Health** when the test app asks (it writes BG, carbs, insulin).
- [ ] **Online Backup (open-iaps.app) OFF** in the test app.
- [ ] First test on the phone = settings import into the blank test app.
