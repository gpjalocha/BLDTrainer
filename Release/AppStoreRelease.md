# BLD Trainer — App Store release kit (1.3, build 11)

Everything to paste into App Store Connect, plus the checklist of what still has to happen
outside the code. Character limits are App Store Connect's; every field below fits.

---

## 1. How to publish, step by step

The app is published as **free and open source under GPL-3.0** (decided November 2026). That
settles the licensing question: the app's own source is public under the same licence as
csTimer and blddb, and Settings ▸ About links to it. Do the steps in order.

### Step 1: Make the source public (GitHub) ✅ (done November 2026, checked 5 December 2026)

**github.com/gpjalocha/BLDTrainer** is public. Anyone with the link can read and clone it,
no GitHub account needed. GitHub has no "only people with the link" setting for repositories:
a repository is either public (anyone can find it) or private (only invited collaborators).
GPL-3.0 needs the source available to everyone who gets the app, so public is the right
setting.

How the two repositories split:
- `gpjalocha/BLDTrainer` (local remote `origin`, **public**) holds release snapshots only:
  one squashed commit per App Store release on branch `public-main`, pushed as `main`. It has
  no development history, because that history contains your personal memo words.
- `gpjalocha/BLDTrainer-private` (local remote `private`, **private**) is where development
  happens.

To publish a release snapshot (Claude does this when asked):

```
git commit-tree <release-commit>^{tree} -p public-main -m "BLD Trainer <version>"
git branch -f public-main <new commit>
git push origin public-main:main
```

Never push a development branch to `origin`. `Tools/memo_words.csv` stays on your disk and is
gitignored. Every commit shows your author email (gpjalocha@gmail.com). Nothing secret is in
the code: no keys, tokens or passwords.

Push the snapshot **before** the app goes live, so the in-app "Source code" link shows the
code that shipped.

### Step 2: Xcode 26 ✅ (checked 14 November 2026)

Apple's rule since 28 April 2026: "Apps uploaded to App Store Connect must be built with
Xcode 26 or later". **Xcode 26.6** (iOS 26.5 SDK) is installed at `/Applications/Xcode.app` and selected with `xcode-select`.
With it:
- the app builds with no new warnings;
- the full test suite passes (263 tests). The only failures were the known-flaky random-comm
  tests in `SolveAnalyzerTests`, which pass on rerun;
- every tab was checked on the iOS 26 simulator.

The new SDK switches the app to the Liquid Glass design: a floating tab bar on iPhone, and
tabs at the top on iPad. Nothing broke.

Before archiving, open `BLDTrainer.xcodeproj` and run the app on your iPhone. Xcode 26 can
deploy to iOS 26.5; Xcode 16.1 could not.

### Step 3: Record the review demo video

The reviewer will not have a smart cube, and Guideline 2.1 requires that they can see the
main features working.

1. Record 1–2 minutes on your phone (Control Center ▸ Screen Recording) showing:
   connecting a cube, one training session, and one full solve with its reconstruction.
2. Upload it unlisted to YouTube or Google Drive (anyone with the link can view).
3. Paste the link into the review notes in section 4.

### Step 4: Archive and upload build 11

1. In Xcode, set the run destination to **Any iOS Device (arm64)**.
2. Product ▸ Archive. When the Organizer opens: **Distribute App ▸ App Store Connect ▸
   Distribute**.
3. Wait for the "ready" email from App Store Connect (5–30 minutes).
4. Install build 11 from TestFlight and smoke-test it on a real cube:
   - connect;
   - one training session;
   - one learning-mode session: stall mid-alg and check the alg appears after 5 s;
   - one DNF solve (check the instant return to the scramble);
   - "I've solved my cube";
   - Bluetooth off and on in Control Center while on the Connect tab;
   - Settings ▸ About ▸ Source code opens GitHub.

### Step 5: Fill in App Store Connect

**Status (5 December 2026, filled in by Claude):** done and saved: the 1.3 version page text
(promotional text, description, keywords, support URL, version 1.3, review notes with a
`<VIDEO LINK>` placeholder, manual release), App Information (subtitle, Utilities/Education,
content rights, the new 7-step age questionnaire → 4+), privacy policy URL switched from the old
gist to the repo's PRIVACY.md, price Free, availability 174 countries **excluding China
mainland** (China now requires a Security Assessment and an AIGC declaration). DSA status was
already "non-trader". Still yours: press **Publish** on App Privacy, fill in the copyright and
review contact (name, phone, email: all three are required together), the video link,
screenshots (the "App Previews and Screenshots" tab), build 11. The store name is
**3x3 BLD Trainer**. Ignore the "macOS App 1.0" record: the iPad app reaches Apple silicon Macs
through Pricing and Availability without it.

In appstoreconnect.apple.com ▸ Apps ▸ BLD Trainer (the TestFlight record is the same app):

1. **App Information:**
   - subtitle, categories, content rights (section 2);
   - age rating questionnaire: "None"/"No" everywhere → 4+.
2. **Pricing and Availability:** Free, all countries.
3. **App Privacy:**
   - Privacy Policy URL: `https://github.com/gpjalocha/BLDTrainer/blob/HEAD/PRIVACY.md`
   - data collection: "No, we do not collect data" (section 3).
4. **EU Digital Services Act trader status** (Business ▸ or the app's App Information page;
   required to sell in the EU):
   - **Trader**: your name, address, phone and email are shown publicly on the EU store
     page.
   - **Non-trader**: fits an individual publishing a free app with no business purpose.
   It is your declaration to make. If you later charge money, it becomes Trader.
5. **iOS App ▸ 1.3 (Prepare for Submission):**
   - Screenshots: drag in `Release/screenshots/iphone-6.9/*` (iPhone 6.9") and
     `ipad-13/*` (iPad 13").
   - Promotional text, description, keywords, What's New: from section 2.
   - Support URL: `https://github.com/gpjalocha/BLDTrainer#support`
   - Copyright: `2026 <your full name>`
   - Build: select build 11.
   - App Review Information: sign-in not required, notes from section 4 with the video
     link, your contact details.
   - Version Release: **Manually release this version**.
6. **Add for Review ▸ Submit.** Review usually takes 1–3 days. If it is rejected, the
   message says which guideline; paste it to Claude.
7. When it is approved, press **Release This Version**.

## 2. App information

| Field | Value |
|---|---|
| Name (30) | `BLD Trainer` |
| Subtitle (30) | `Blindfolded smart cube trainer` |
| Bundle ID | `com.bldtrainer.app` |
| Primary category | Utilities |
| Secondary category | Education |
| Age rating | 4+ (answer "None" to every questionnaire item) |
| Price | Free |
| Copyright | `2026 <your full name>` |
| Content rights | "Yes, it contains third-party content" ▸ "Yes, I have the necessary rights". The blddb algorithms and csTimer-derived code are used under GPL-3.0, which this app complies with by being GPL-3.0 itself. |
| Export compliance | Already answered in Info.plist (`ITSAppUsesNonExemptEncryption = false`) |

If the name `BLD Trainer` is taken, fallbacks: `BLD Trainer: Blind Cube`,
`BLDTrainer – Blindfold Cube`.

### Keywords (100 bytes — this is 96)

```
blindfolded,bld,3-style,smart cube,speedcubing,cube timer,commutator,memo,letter pairs,speedcube
```

Brand names (GAN, MoYu, Rubik's…) are deliberately left out. Apple rejects other companies'
trademarks in keywords (Guideline 2.3.7). The description can still name the cubes the app
works with, because that is a factual compatibility statement.

### Promotional text (170)

```
Train blindfolded solving on a Bluetooth smart cube: drill every comm, time full BLD solves with memo/exec splits, and see exactly where a DNF went wrong.
```

### Description (4000)

```
BLD Trainer is a training tool for blindfolded (BLD) speedcubers. Connect a Bluetooth smart cube and the app follows every turn you make — so it can time each algorithm on its own, reconstruct your solves, and tell you where a DNF went wrong.

TRAIN EVERY CASE
• Corner and edge 3-style comms — one first target at a time, or a marathon through a whole buffer
• LTCT, parity, corner 3-twists, corner 2-twists and edge flips
• Each case is timed separately: recognition, execution, TPS and fluency
• Slow cases come back automatically until you hit your target time
• Prioritize your slowest or least-practised cases
• Learning mode shows your alg after a short hesitation, without recording the attempt
• Control the session from the cube: U4 resets the case, D4 pauses

FULL BLD SOLVES
• Random-state scrambles for full solves, corners only or edges only
• Live scramble check — every token turns green as you scramble, with the exact fix if you slip
• Hold-to-start timer with automatic memo/execution split
• Detects the solved cube automatically; +2 for a finish that is one turn off
• mo3, ao5, ao12 and mo100 for memo, execution, total, TPS, exec per alg and fluency

RECONSTRUCTION
• Every solve is reconstructed into the algs you actually performed, matched against thousands of published algs, slices and wide moves included
• 3D replay of the solve in real time, with an execution timeline
• On a DNF the app pinpoints the likely mistake and highlights it in the reconstruction

YOUR SYSTEM, YOUR WAY
• Any buffer order, any lettering scheme (Speffz and Chichu presets included), any solving orientation
• Your own memo words — type them in or import a CSV
• Pick your main alg for each case; the app learns your algs from what you execute
• Back up and move all your data to another device as one file

PRIVATE BY DESIGN
No account, no ads, no analytics, no network access. Everything stays on your device.

FREE AND OPEN SOURCE
BLD Trainer is free software under the GNU GPL v3. The source code is on GitHub: github.com/gpjalocha/BLDTrainer

SUPPORTED CUBES
Tested with MoYu WeiLong AI (v10) and GAN smart cubes. Giiker, GoCube / Rubik's Connected, QiYi / Tornado V4 and the original MoYu AI are supported experimentally.

A Bluetooth smart cube is required for training and timing. Stats, history and settings work without one.
```

### What's new in this version (for 1.3)

```
• Faster return to the next scramble after a DNF
• "I've solved my cube" now resets the cube's tracked state everywhere, just like Reset Cube
• The Start Training button stays docked at the bottom in every mode
• Learning mode now also shows your alg when you get stuck partway through it
• Clearer Bluetooth guidance: tells you whether Bluetooth is off or the app lacks permission, and how to fix it
• New About section in Settings with the app version, acknowledgements and a link to the source code
• BLD Trainer is now free and open source (GPL-3.0)
```

---

## 3. App Privacy (the "nutrition label")

Answer **"No, we do not collect data from this app."** That matches `PRIVACY.md` and
`PrivacyInfo.xcprivacy`: there are no network requests, no SDKs and no analytics. Exported
backups and diagnostics logs go only where the user sends them, which does not count as
collection.

Privacy manifest: `PrivacyInfo.xcprivacy` declares UserDefaults (reason CA92.1). Nothing
else needs declaring: no file timestamp, disk space, boot time or keyboard APIs are used.

---

## 4. App Review information

**Sign-in required:** No.

**Notes:**

```
BLD Trainer is a training tool for blindfolded speedcubing that reads turns from a Bluetooth smart cube (MoYu WeiLong AI v10, GAN, and others). Timing and training need a physical smart cube; a demo video of those flows on real hardware is here: <VIDEO LINK>

Without a cube you can still check:
• The first-run setup guide (solve order, buffers, orientation, lettering scheme, memo words)
• Solve tab: random-state scrambles generate and display; swipe left for the times table
• Train tab: every training type, its case table and session options
• Stats tab and Settings, including data export/import and the diagnostics log
• Connect tab: scanning for cubes, and Bluetooth-off / permission guidance

The app collects no data and makes no network requests. Bluetooth is used only to read the cube's turns.
```

**Contact:** your name, phone, gpjalocha@gmail.com.

---

## 5. Screenshots

**Final.** Taken on 14 November 2026 with Xcode 26.6 on the iOS 26.5 simulators (iPhone 17 Pro
Max and iPad Pro 13-inch (M4)), so they show the Liquid Glass design that ships. They use
seeded demo data (made-up times and solves) and a simulated connected cube. Status bar: 9:41,
full battery, English locale.

| Set | Size | Required |
|---|---|---|
| `iphone-6.9/` | 1320 × 2868 | Yes (iPhone 6.9"). App Store Connect scales it down for smaller iPhones. |
| `ipad-13/` | 2064 × 2752 | Yes, because the app runs on iPad (`TARGETED_DEVICE_FAMILY = 1,2`). |

Suggested order: 1 solve timer + stats → 2 reconstruction → 3 training session →
4 case stats → 5 times table → 6 cube connect. App Store Connect allows up to 10 per set.
Plain captures are accepted. Caption frames are optional and can be added in any mockup
tool.

How they were made: a scratch copy of the project (never this repo) got a `#if`-free test
hook that (a) seeds 160 synthetic full solves, built from real blddb comms, plus training
times for every corner and edge pair, (b) fakes a connected `WCU_MY32_2C6A` cube, and
(c) opens a chosen tab or page from `SIMCTL_CHILD_SHOT_*` launch variables. Ask Claude to
redo it when the UI changes.

---
