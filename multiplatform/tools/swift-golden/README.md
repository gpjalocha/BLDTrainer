# Swift golden-vector harness

Runs the **Swift** implementation and prints the values the TypeScript golden suites assert
against (`packages/core/test/goldenVectors.test.ts`, `packages/ble/test/goldenVectors.test.ts`).

```bash
./generate.sh
```

Requires a macOS machine with Xcode's toolchain — no Node needed, and no Xcode project build:
the sources are pure logic and run as a script.

Run this after changing `CubeState`, `CubeOrientation` or `AESHelper` on either side. If the
two implementations diverge, the two apps stop being able to talk to the same cube and stop
being able to read each other's backup files, and neither failure is visible at the call site.

`_generated_cube.swift` / `_generated_aes.swift` hold the harness `main` bodies; the script
concatenates them onto freshly-read app sources so the vectors always reflect the current app.
