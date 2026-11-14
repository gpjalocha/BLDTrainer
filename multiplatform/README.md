# BLDTrainer — multiplatform

One TypeScript codebase serving **web (GitHub Pages), iOS and Android**.

The Swift app in `../BLDTrainer` is untouched and remains the shipping iOS app and the
reference implementation. This tree is the port; it takes over platform by platform, not in
one cutover.

---

## Why this shape

The decision that governs everything else: **Web Bluetooth does not exist on iOS.** Not in
Safari, not in Chrome for iOS, not in anything — every iOS browser is WebKit, which has never
implemented it. So a hosted web app alone can never be the iOS story.

The answer is one web codebase with a **native Bluetooth layer under the app builds**:

| Target | Shell | Bluetooth | Real cube MAC? |
|---|---|---|---|
| Web (Pages) | browser | Web Bluetooth (Chrome/Edge/Opera) | ✗ guessed or typed |
| Android | Capacitor | native Android BLE | **✓ from the OS** |
| iOS | Capacitor | native CoreBluetooth | ✗ guessed or typed |

That table is the reason `CubeTransport` exists and the reason it exposes `providesMAC`
rather than hiding the difference. On Android the OS hands over the peripheral's MAC, so the
Moyu/GAN key-derivation guesswork — candidate prefixes, the handshake key rotation, the
brickable-write risk — simply does not run. Everywhere else it still does, unchanged.

### Rejected alternatives

- **Kotlin Multiplatform** — shared code must be Kotlin, so the whole app would be ported
  *and* the iOS UI rewritten to consume it. Strictly worse for an existing iOS app.
- **Skip (SwiftUI → Compose transpile)** — supports a SwiftUI subset, and this app leans on
  exactly the weak spots: `Canvas`, custom `Layout`, composed simultaneous gestures, Swift
  Charts, `TabView` pagers.
- **Three native codebases** — best per platform, 3× the maintenance forever, on an app whose
  invariants are still being discovered monthly.

---

## Layout

```
packages/core/    Pure logic. No DOM, no BLE, no framework. Runs in a Worker or a test.
packages/ble/     Transport abstraction + cube drivers + crypto.
apps/app/         React UI. One build; Capacitor wraps it for iOS/Android.
tools/swift-golden/  Runs the SWIFT app to generate cross-implementation test vectors.
```

The dependency rule is one-directional and worth keeping: `app → ble → core`. Nothing in
`core` may import a platform API; nothing in `ble` may import React.

### The transport seam

Drivers never touch Web Bluetooth or Capacitor. They talk to `CubeConnection`, which talks to
a `CubeTransport`. Adding a cube brand is one file in `packages/ble/src/drivers/` plus one
line in `registry.ts`, and it works on all three platforms at once.

Three platform differences are modelled explicitly rather than papered over, because each
changes real behaviour upstream:

- `providesMAC` — see the table above.
- `supportsScanning` — Web Bluetooth cannot enumerate devices; `requestDevice` opens a
  browser-drawn chooser and returns exactly one. The Connect screen branches on this.
- `manufacturerCompanyIds` — a page receives manufacturer data only for company ids declared
  before scanning, which is the web build's only measured MAC source. (Note `0x0000`, an
  unbound Moyu cube: Chromium rejected that id until v130.)

`OperationQueue` serialises every GATT operation on both transports. Android allows exactly
one outstanding operation per connection, and a second one issued early means a callback that
never arrives — an intermittent hang rather than an error. Serialising everywhere means that
failure mode cannot appear on one platform only.

---

## Golden vectors — the thing that keeps two apps honest

`tools/swift-golden/generate.sh` runs the **Swift** implementation and prints derived keys,
ciphertexts, facelet strings and all 24 orientation tables. Those values are asserted in
`packages/*/test/goldenVectors.test.ts`.

This is the only suite that can catch a port that is internally consistent but wrong. If the
TypeScript and the Swift ever disagree about a derived AES key, the two apps stop being able
to talk to the same cube; if they disagree about a facelet string or an orientation table,
they stop tracking the same solve. Neither failure is visible at the call site.

```bash
./tools/swift-golden/generate.sh    # needs macOS + Xcode toolchain, no Node
```

Run it after touching `CubeState`, `CubeOrientation` or `AESHelper` on either side.

---

## Getting started

Requires Node 22 and pnpm 9. Neither is installed on the machine this was scaffolded on —
install Node first (`brew install node` once Homebrew is present, or the installer from
nodejs.org), then:

```bash
corepack enable
pnpm install          # writes pnpm-lock.yaml — commit it, CI runs --frozen-lockfile
pnpm test
pnpm typecheck
pnpm dev
```

Web Bluetooth needs a secure context; `pnpm dev` on `localhost` counts as one.

### Testing on a phone over Wi-Fi

```bash
pnpm dev:lan
```

Serves on `https://<your-lan-ip>:5173` as well as localhost. Your phone needs to be on the
same network; the terminal prints the exact URL.

**The HTTPS is mandatory, not a nicety.** Web Bluetooth is gated on a secure context.
`http://localhost` is special-cased as one, but `http://192.168.x.x` is not — over plain HTTP
the page loads on a phone with `navigator.bluetooth` undefined, and the Connect screen
correctly but uselessly reports that the browser cannot do Bluetooth. `dev:lan` therefore
turns on `@vitejs/plugin-basic-ssl`.

The certificate is self-signed, so the first visit shows a warning; tap through it
("Advanced" → "Proceed"). If a browser refuses to grant Web Bluetooth over the self-signed
origin anyway, the guaranteed fallback is Chrome's
`chrome://flags/#unsafely-treat-insecure-origin-as-secure`, which takes an explicit origin.

What to expect per device:

- **Android Chrome** — the real test. Web Bluetooth works, so the cube should connect. Note
  the MAC still has to be guessed or typed here: `providesMAC` is a property of the *native*
  Android build, not of Chrome on Android.
- **Desktop Chrome/Edge** — works the same as localhost.
- **Any iOS browser** — will show the "Bluetooth unavailable" panel, by design. That is the
  gap the Capacitor iOS build exists to close, and it cannot be worked around in a browser.

`host: true` exposes the dev server to everyone on the network, and Vite's `/@fs/` endpoint
can serve files under the workspace root. Fine on a home network; don't leave it running on a
public one.

### Native shells

The `ios/` and `android/` directories are generated, not checked in:

```bash
pnpm --filter @bld/app exec cap add ios
pnpm --filter @bld/app exec cap add android
pnpm sync:ios      # build + copy the web bundle into the shell
pnpm sync:android
```

Then set the usual native bits once per shell: `NSBluetoothAlwaysUsageDescription` in the iOS
`Info.plist`, and `BLUETOOTH_SCAN` / `BLUETOOTH_CONNECT` in the Android manifest with
`neverForLocation` (the transport already declares `androidNeverForLocation`, so
`ACCESS_FINE_LOCATION` is not needed — cube scanning genuinely is not location work).

### Deployment

**Cloudflare Pages** is the live host, connected to the GitHub repo. It builds from a PRIVATE
repo, which is the whole reason it was picked over GitHub Pages: Pages only serves private
repos on a paid plan, and making this one public would publish the Swift source and
`Tools/memo_words.csv` — a real person's memo words, which is exactly the data the app stopped
shipping in `41f20c2`. Cloudflare publishes only `dist/` (10 files, 2.0 MB, no source maps).

Dashboard settings, for when they need to be re-entered:

| | |
|---|---|
| Root directory | `multiplatform` |
| Build command | `pnpm install --frozen-lockfile && pnpm build` |
| Output directory | `apps/app/dist` |

No `VITE_BASE` — Cloudflare serves from a domain root, so the default `/` is correct. Setting
it here would break every asset URL, which is the one thing easy to get wrong when copying the
Pages job's settings across.

Two repo-side things the build depends on, both easy to lose:

- **`.node-version`** pins the build image to Node 22. Cloudflare's default is older, and the
  version is not something the dashboard settings above record — without this file the first
  build fails on syntax nobody wrote wrong. `nvm`, `fnm`, Netlify and Vercel all read the same
  file, so it is worth keeping wherever this ends up hosted.
- **The build reaches OUT of `multiplatform/`**: `algStore.ts` imports the alg database from
  `../../../../../BLDTrainer/Resources/blddb_algs.json`, i.e. the Swift app's own resources.
  The root directory setting only changes the working directory — the whole repo is checked
  out — so this resolves, but a host that shallow-copies only the build root would fail here.

There is no `_redirects` / SPA fallback because there is no router: tab state is `useState` and
the app never touches the URL, so `index.html` at the root is the only document served.

`.github/workflows/pages.yml` builds and publishes to **GitHub Pages**, gated on the test and
typecheck jobs, and sets `VITE_BASE=/BLDTrainer/` because Pages serves from a subpath. It is
kept as the ready-made alternative if the repo is ever opened up. The native builds use the
default `/` either way.

It is **`workflow_dispatch` only**. It used to run on every push touching `multiplatform/**`,
which was described here as "inert while the repo is private" — it was not. `configure-pages`
fails outright on a private repo, so every such push carried a failing check, and so did any PR
showing them. Everything before the Pages steps passes, so restoring the push trigger is the
only change needed if this repo ever goes public.

---

## Port status

All five tabs work, and the solve reconstruction — the deepest layer of solve mode — is ported
and verified. What remains are a few screens the app is usable without.

**Done**

- **`packages/core`**
  - Cube model: `CubeState` (moves, group product, inverse, facelets), `CubeOrientation`
    (all 24 frames), sticker maps, canonical lettering, buffer ordering.
  - BLD: the full case generators (3-cycles, LTCT, 2/3-twists, e-flips, parity), display
    lettering, memo words, memo-word CSV import/export.
  - Solver: Kociemba two-phase with typed-array tables (~5 ms mean, ~300 ms warm-up in Node),
    random-state scrambles, live scramble progress.
  - Sessions: the training session model and the solve session model, both
    framework-agnostic and driven by interfaces so tests use a fake cube.
  - Storage: settings (localStorage), training times and solve history (IndexedDB), backup
    export/import in the Swift app's own file format.
  - Algs: `RawMoveKey` canonicalisation, the blddb lookup with all four readings (identity,
    rotation orbit, setup conjugate, cyclic shift), the user's alg store, custom-alg store,
    the training auto-learner, and the corrected-mistake re-insertion.
  - **Reconstruction**: the cube render model (geometry, moves, orthographic projection), the
    move-token algebra behind seam cancellations, the solve analyzer, the DNF mistake detector
    (WHAT) and localizer (WHERE, including slice/wide drift), the timed playback schedule, the
    resolved-row pipeline both the solution card and the 3D player read from, and the execution
    staircase's geometry (step points per move, stage bands, pause bands, scrub readouts).
- **`packages/ble`** — transport abstraction, both transports, AES, and all six drivers:
  Moyu v10 (full, incl. key confirmation and prefix discovery), GAN v2/v3/v4, Giiker, GoCube,
  Moyu MHC, Qiyi.
- **`apps/app`** — all five tabs: Connect, Train (menu, case tables with book icons, live
  session, learning mode, post-session alg questions), Solve (hold-to-arm timer, space-bar
  control, scramble progress, stat table), Stats (per-case tables and detail, solve history,
  and the reconstruction screen with a canvas 3D player), Settings (order, buffers,
  orientation, lettering editor, memo dictionary, data transfer), and the nine-step first-run
  setup guide. The solver runs in a Web Worker, prewarmed at app start; the 1.5 MB alg database
  is fetched lazily on first use.
  The Solve tab also carries the **times table** (one row per solve with the trailing
  mo3/ao5/ao12 that ended on it), which the Swift app gained at the same time.
- **Tests** — 488, including cross-implementation golden vectors generated by RUNNING the
  Swift app's own code, a check that all ~24k published blddb keys round-trip through the
  TypeScript reduction, and the analyzer cross-checked against `SolveAnalyzer.swift` itself
  over ten real captured solves (byte-identical output).

**Not ported yet**

1. **Custom-alg capture** — defining an alg by executing it on the cube (`AddCustomAlgView`
   and the spelling engine). The STORE is ported, so custom algs survive a backup import; only
   the on-cube editor is missing.
2. **Stat-column reorder** — iOS lets the user long-press a stats column and drag it to another
   slot, across pages, persisting the order. Here all six columns are on screen at once and the
   order is fixed, so there is nothing to page between and much less to reorder. The charts
   those columns open ARE ported (see below).
3. **The derived-metrics backfill** — TPS, exec-per-alg and fluency are computed for each solve
   as it is recorded, but never retroactively for solves that arrived another way (a backup
   import, or a history that predates the metric). Those cells read as an em dash, NOT as a DNF
   — the two are different states and `statCell` keeps them apart on purpose.

Historical note: porting the analyzer turned up a STALE expectation in `SolveAnalyzerTests.swift`
— its parity test asserted `RFU-BDR`, the pre-fix behaviour its own source comment describes as a
bug, while `SolveAnalyzer.swift` actually prints `UFR-BDR`. The TypeScript port matched the real
Swift code rather than the test, and the Swift assertion has since been corrected to match.

### First-run setup guide

`apps/app/src/views/OnboardingView.tsx`, gated in `App.tsx` on
`AppSettings.hasCompletedOnboarding`. Nine steps — welcome, import-or-configure, solving order,
edge buffers, corner buffers, orientation, lettering, memo words, summary — replacing the tabs
entirely until it is finished or skipped, the way the Swift app presents it as a
`fullScreenCover`.

**It matters more here than on the phone.** The shipped defaults are one particular solver's: a
full nine-buffer edge float order (`DEFAULT_EDGE_BUFFERS`) and a personal lettering scheme, not
Speffz. A wrong buffer or orientation does not fail loudly — it quietly mislabels every
reconstruction, and a buffer left in the list takes its pieces out of the earlier buffers'
training cases. A browser tab has no install ritual to suggest looking at Settings first, so
without the guide those defaults are simply what the app is. The port ran without it for months
on the reasoning that everything it writes is reachable from Settings, which is true and beside
the point.

Every step writes straight to `AppSettings` through **the same controls the Settings tab uses** —
`BufferListEditor` and `OrientationRows` moved to `components/SettingsControls.tsx` for exactly
this, and the lettering and memo steps open the Settings sheets unchanged. No draft state, no
apply step: leaving early keeps what was answered, and only finishing or skipping sets the flag.

`hasCompletedOnboarding` **back-fills as true when any setting is already stored**
(`appSettings.ts`, pinned by `onboardingFlag.test.ts`). The flag postdates the settings it
covers, so without that back-fill every existing web user would have been handed a tutorial for
choices they had already made. Settings → Run setup guide simply writes the flag back to false,
which is why an explicitly stored value has to win over the back-fill in both directions.

The import fork applies a backup in **replace** mode, which is right here and only here: a
first-run device has nothing of its own to preserve, and a merge would leave the shipped default
buffers and lettering fighting the imported ones. It shares `applyBackup`
(`packages/core/src/storage/backupApply.ts`) with the Settings transfer sheet — the store-touching
half of the import, split out of `DataTransferView` so the two callers cannot drift apart on the
ordering traps (top colour before front, absent fields left alone, the flush before the report).
`backupTransfer.ts` keeps its pure merge functions; `backupApply.ts` takes its stores as an
argument so `backupApply.test.ts` drives it over memory-backed instances.

### Solve-stats charts

Tapping a stat column opens its distribution below the table; tapping the chart flips to a
progression line over the same window and back. Ported in full, including the tier bands and
the draggable percentile dividers that recolor the table live.

The math is in `packages/core/src/solve/statDensity.ts`, NOT in the view — in Swift all of it
is private statics on `SolveStatDensityView`, where none of it can be tested. It is pinned by
golden vectors that `tools/swift-golden/generate.sh` produces by slicing those very functions
out of the Swift file and running them, because a KDE that is subtly wrong still draws a
smooth, plausible hump. (`statDensity.test.ts`; a 0.5% change to the bandwidth fails six of
them.)

## Where the web app deliberately differs from iOS

These are choices, not porting gaps — don't "fix" them back to match Swift.

- **Navigation sits at the TOP**, as a sticky bar carrying the app icon, the wordmark and the
  five tabs. The Swift app docks its tab bar to the bottom, which is right for a native app and
  wrong for a web page. Under 640px the tabs wrap onto their own full-width row with the icon
  above the label — the phone tab bar shape again, just at the top of the page.
- **Content is capped at `--content-max` (900px) and centred.** The Swift app deliberately
  stretches to the full iPad width (a `phoneContentWidth()` cap was tried and reverted), but a
  desktop browser is far wider than an iPad and full-bleed put table columns a screen apart.
- **Two screens widen past that column** (`.wide-level`, `--level-max` 1220px, 1420px above
  1500px): the Solve tab, which puts the times table in a left rail beside the timer, and the
  reconstruction, which lays out player | solution | staircase side by side. They widen their
  OWN level rather than `main` widening for every tab, so nothing else moves. The breakout is a
  symmetric negative margin, **not a `100vw` width** — `100vw` includes the scrollbar and
  overflows by its width on every desktop that shows one — and because a negative margin needs
  a floor, the grid and the breakout live in the same `min-width: 1290px` query and can never
  disagree about when to switch. Below it both stack, which is also the phone and Capacitor
  layout. Note `main` is `box-sizing: border-box`, so its CONTENT column is `--content-max`
  minus its own page padding; the margin gives that back too, or every level lands 32px short.
- **The times table is a page on iOS and a rail here, and its rows are tappable.** Swift makes
  it the Solve tab's swipe-left page opposite the reconstruction; a browser has no pager, and at
  desktop width there is simply room for both at once. Same rows, same `solveTimesRows`. iOS
  keeps the page read-only because the reconstruction is one swipe the other way — a tap would
  only be a second route to a screen already at hand; here the tap IS the route, and it opens
  the reconstruction over the tab.
- **The Solve tab's stats table shows all six columns at once**, where iOS pages them three at
  a time (Times / Moves). A phone cannot show six columns of times legibly and a browser can,
  and the pager cost a tap to answer "how did my TPS compare to my exec" — two numbers that
  were never on screen together. Below 620px the headers drop their uppercasing and wrap at an
  explicit `<wbr>` after the slash, rather than the columns overflowing into each other.
- **The solve type is three buttons, not a dropdown.** There are exactly three, they are
  switched constantly, and a `<select>` hid two of them behind a tap that also said nothing
  about what the choices were.
- **The Stats tab opens on whatever the user was just doing** (`store/statsNav.ts`, the
  counterpart of Swift's `StatsNavContext`): the Train and Solve tabs publish their current
  category/buffer or solve type, and Stats reads it ONCE at mount. Consumed once is the whole
  design — a value that stuck would snap the selection back on every re-render.
- **The tab icons are hand-drawn SVG**, not SF Symbols — those are an Apple-licensed system
  font, not an asset this app owns. The Connect icon is the exception and is an exact replica of
  `Views/ConnectTabIcon.swift`, numbers and stroke weights included, because that one is the
  app's own artwork. The app icon itself is the real `AppIcon-1024.png`, downscaled.

- **A stat-chart divider is a drag handle, not a hold.** iOS grabs one on a ~0.25 s still
  hold, because a distance-0 SwiftUI drag is the only gesture it can attach there and a plain
  tap near a line would otherwise jump the threshold. Here a pointerdown within grab range arms
  the nearest divider immediately and the threshold only moves once the pointer leaves a small
  deadzone — no timer, and it reads the same under a finger or a mouse. Releasing inside the
  deadzone is still a tap and still flips the chart.

**Known gap:** the Swift app hides its tab bar for the whole solve attempt
(`isSolveInProgress`, i.e. any phase but `.idle`) and rejects tab changes while one is running.
The web app has no such guard — on either the old bottom bar or the new top one, a stray tap
mid-solve switches tabs.

## Invariants carried over from the Swift app

Ported with their reasoning intact; each was a real shipped bug. Read the comments before
"simplifying" any of them.

- The Moyu key gate **fails open for reading and closed for writing.** Parsing a packet cannot
  hurt the cube; writing one under a wrong key hands it an arbitrary opcode, and the hardware
  is reported to be brickable through that channel.
- The cube **does not stream unprompted** — the handshake is what starts move reporting, so it
  is sent before the key is confirmed, and it is sent *after* the subscription is confirmed
  (a reply arriving before that is delivered to nobody, and it is the reply that anchors the
  move counter).
- An **invalid-slot move packet must not advance the move counter**, and that check runs before
  the first-packet baseline anchor.
- The confirmation oracle tests **payload structure, never a bare packet type** — a type byte
  matches noise about once in 85 packets.
- **Nothing observes the whole connection object.** The Swift app's most expensive bug was
  views re-rendering on every BLE packet; `useSyncExternalStore` with per-field selectors is
  the structural fix, not a convention.
- **The screen wake lock is app-wide, not per-screen** (`useWakeLock.ts`), matching
  `ScreenWakeManager`'s hold-while-active: every screen here is read with both hands on a cube,
  which is exactly what the idle timer's "no touches means nobody is there" assumption gets
  wrong. Two web-only details are load-bearing — the browser releases the sentinel whenever the
  page is hidden and does NOT restore it, so `visibilitychange` re-requests; and `request()`
  rejects rather than resolving null when the platform refuses (Firefox, low battery), so the
  failure is caught and ignored rather than surfaced.
- **A picked CSV is decoded from its BYTES, never with `File.text()`.** That helper decodes as
  UTF-8 unconditionally and substitutes U+FFFD for anything else instead of failing, so a memo
  dictionary saved by Excel on a Polish Windows (Windows-1250) imported as a full set of words
  with every `ł`, `ą` and `ż` replaced — a successful-looking import over corrupted data.
  `decodeMemoWordsCSV` tries UTF-8 strictly first (it is the only candidate that can be ruled
  out, since invalid sequences throw), then scores the legacy single-byte candidates and reports
  which it used. The UI must keep offering the override for as long as the file is `ambiguous`,
  not merely while the encoding was `guessed`: a picker that disappears once used lets a first
  wrong correction become permanent. Exports carry a UTF-8 BOM for the same round trip's sake.
- **The gyroscope prompt is latched on the connection, not held in `ConnectView`.** The driver
  raises it once per connection, very often while the user is on another tab — and React
  unmounts a tab's view when they leave it, so a listener in the view would miss the only
  notification there is.
