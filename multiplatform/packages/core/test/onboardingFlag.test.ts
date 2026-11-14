/**
 * `hasCompletedOnboarding` — the one condition that decides whether the first-run guide takes
 * over the app.
 *
 * The flag postdates every setting it covers, so it cannot simply default to false: this port
 * shipped for months without a guide, and every existing web user has a configured install and
 * no flag. Handing them a tutorial for choices they already made would be a regression, and
 * NOT showing it to a genuinely fresh visitor is the whole reason the guide exists — the
 * shipped defaults are one particular solver's, and a wrong buffer or orientation does not fail
 * loudly, it quietly mislabels every reconstruction.
 */

import { describe, expect, it } from 'vitest';
import { AppSettings } from '../src/settings/appSettings';
import { memoryKV } from '../src/settings/kv';

describe('hasCompletedOnboarding', () => {
  it('is false on a genuinely empty install, so the guide runs', () => {
    expect(new AppSettings(memoryKV()).hasCompletedOnboarding).toBe(false);
  });

  it('back-fills as true when any setting was already stored', () => {
    // An install configured before the guide existed. One stored key is enough — the user has
    // been in Settings, whatever else they left at the default.
    const stored: Record<string, string> = {
      appSolveOrder: 'ecce',
      appTopColor: 'yellow',
      appEdgeBuffers: '["UF"]',
      appMemoWords: '{"AB":"abelard"}',
    };
    for (const [key, value] of Object.entries(stored)) {
      expect(new AppSettings(memoryKV({ [key]: value })).hasCompletedOnboarding, key).toBe(true);
    }
  });

  it('prefers an explicitly stored flag over the back-fill, in both directions', () => {
    // Settings' "Run setup guide" writes false onto a fully configured install; without this
    // the back-fill would immediately answer true again and the button would do nothing.
    const rerun = new AppSettings(
      memoryKV({ appHasCompletedOnboarding: 'false', appSolveOrder: '"ecce"' }));
    expect(rerun.hasCompletedOnboarding).toBe(false);

    const done = new AppSettings(memoryKV({ appHasCompletedOnboarding: 'true' }));
    expect(done.hasCompletedOnboarding).toBe(true);
  });

  it('persists, so finishing the guide survives a reload', () => {
    const kv = memoryKV();
    const first = new AppSettings(kv);
    expect(first.hasCompletedOnboarding).toBe(false);
    first.hasCompletedOnboarding = true;

    expect(new AppSettings(kv).hasCompletedOnboarding).toBe(true);
  });
});
