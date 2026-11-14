/**
 * `AppSettings` must survive whatever it finds in storage.
 *
 * The constructor runs during module init of an app-wide singleton, so anything it throws takes
 * the whole web app down before a single component renders — and since the offending value is
 * in localStorage, a reload reproduces it forever with no in-app way out. That makes every read
 * here a trust boundary, not a formality.
 *
 * The colours were the one unguarded pair: a cast rather than a check. An unrecognised colour
 * slips past `isValidOrientationPair` (`front !== OPPOSITE[junk]` compares against `undefined`)
 * and then throws in `makeOrientation` on `WCA_VECTOR[junk]`.
 */

import { describe, expect, it } from 'vitest';
import { AppSettings } from '../src/settings/appSettings';
import { memoryKV } from '../src/settings/kv';
import { CUBE_COLORS, isCubeColor, isValidOrientationPair } from '../src/cube/CubeOrientation';

describe('isCubeColor', () => {
  it('accepts exactly the six colours', () => {
    for (const c of CUBE_COLORS) expect(isCubeColor(c)).toBe(true);
  });

  it('rejects everything else, including non-strings', () => {
    for (const junk of ['', 'White', 'purple', '"white"', 'undefined', 0, null, undefined, {}, ['white']]) {
      expect(isCubeColor(junk), String(junk)).toBe(false);
    }
  });
});

describe('AppSettings with corrupt stored colours', () => {
  it('constructs and lands on a usable orientation instead of throwing', () => {
    const settings = new AppSettings(memoryKV({ appTopColor: 'purple', appFrontColor: 'chartreuse' }));

    expect(isCubeColor(settings.topColor)).toBe(true);
    expect(isCubeColor(settings.frontColor)).toBe(true);
    expect(isValidOrientationPair(settings.topColor, settings.frontColor)).toBe(true);
    // `makeOrientation` returned a real object, not the null that would have left the derived
    // tables on the default while the fields claimed something else.
    expect(settings.orientation.top).toBe(settings.topColor);
    expect(settings.orientation.userFaceColors).toHaveLength(6);
  });

  it('falls back per field, keeping a good colour next to a bad one', () => {
    // A JSON-quoted value is the realistic corruption: these two are stored RAW, unlike every
    // other key, so a writer that assumed JSON puts `"green"` on disk rather than `green`.
    const badTop = new AppSettings(memoryKV({ appTopColor: '"green"', appFrontColor: 'red' }));
    expect(badTop.topColor).toBe('white');
    expect(badTop.frontColor).toBe('red');

    const badFront = new AppSettings(memoryKV({ appTopColor: 'green', appFrontColor: 'nonsense' }));
    expect(badFront.topColor).toBe('green');
    expect(badFront.frontColor).toBe('red');
  });

  it('still repairs a pair that is valid-but-impossible after the fallback', () => {
    // Falling back to 'red' when the stored top is 'red' would be an illegal pair; the existing
    // `nextValidFront` repair has to run after the substitution, not instead of it.
    const settings = new AppSettings(memoryKV({ appTopColor: 'red', appFrontColor: 'junk' }));
    expect(settings.topColor).toBe('red');
    expect(isValidOrientationPair(settings.topColor, settings.frontColor)).toBe(true);
  });

  it('leaves a genuinely valid stored pair alone', () => {
    const settings = new AppSettings(memoryKV({ appTopColor: 'yellow', appFrontColor: 'blue' }));
    expect(settings.topColor).toBe('yellow');
    expect(settings.frontColor).toBe('blue');
  });
});
