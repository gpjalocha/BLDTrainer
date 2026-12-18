# BLD Trainer

A training app for blindfolded (BLD) Rubik's Cube solving with a Bluetooth smart cube, for
iPhone and iPad.

- **Train every case.** Corner and edge 3-style comms, LTCT, T2C, parity, corner twists and edge
  flips, each timed on its own (recognition, execution, TPS, fluency). Slow cases come back
  until you hit your target.
- **Full BLD solves.** Random-state scrambles with a live scramble check, a hold-to-start
  timer with automatic memo/execution split, and mo3/ao5/ao12/mo100 statistics.
- **Reconstruction.** Every solve is split into the algs you actually performed, matched
  against thousands of published algs, replayed in 3D, and on a DNF the likely mistake is
  highlighted.
- **Your system.** Any buffer order, lettering scheme and solving orientation; your own memo
  words; your own main alg per case.

No account, no ads, no analytics, no network access. See the [privacy policy](PRIVACY.md).

## Supported cubes

Tested with MoYu WeiLong AI (v10) and GAN smart cubes. Giiker, GoCube / Rubik's Connected,
QiYi / Tornado V4 and the original MoYu AI are supported experimentally.

## Building

Open `BLDTrainer.xcodeproj` in Xcode and run on a physical iPhone or iPad. The simulator has
no Bluetooth, so it can show the app but cannot connect a cube. There are no package
dependencies. Unit tests: `⌘U`, or

```
xcodebuild -scheme BLDTrainer -destination 'platform=iOS Simulator,name=<simulator>' test
```

`multiplatform/` holds a TypeScript port of the app for the web.

## Support

Bugs and questions: [open an issue](https://github.com/gpjalocha/BLDTrainer/issues). If a
cube connects but reports no moves, attach the log from Settings ▸ Data ▸ Diagnostics log.

## Licence

BLD Trainer is free software: you can redistribute it and/or modify it under the terms of
the GNU General Public License version 3, as published by the Free Software Foundation. See
[LICENSE](LICENSE). It comes with no warranty.

It builds on two GPL-3.0 projects:

- [csTimer](https://github.com/cs0x7f/cstimer) by cs0x7f and contributors. The smart-cube
  Bluetooth drivers are ported from it.
- [blddb](https://github.com/nbwzx/blddb) by nbwzx and contributors. The bundled algorithm
  database (`BLDTrainer/Resources/blddb_algs.json`) is generated from its data by
  `Tools/blddb/convert_blddb.py`.
