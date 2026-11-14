import { useEffect, useState } from 'react';
import { ConnectView } from './views/ConnectView';
import { TrainView } from './views/TrainView';
import { SolveView } from './views/SolveView';
import { StatsView } from './views/StatsView';
import { SettingsView } from './views/SettingsView';
import { OnboardingView } from './views/OnboardingView';
import { detectPlatform } from './platform';
import { usePersistOnHide, useSettings, useStoresLoaded } from './store/appStore';
import { prewarmScrambleProvider } from './workers/scrambleProvider';
import { TabIcon, type TabIconName } from './components/TabIcons';
import { useScreenWakeLock } from './useWakeLock';

/** Tab root, mirroring the Swift app's Connect / Train / Solve / Stats / Settings. */
const TABS: { id: string; label: string; icon: TabIconName; ready: boolean; blockedOn: string | null }[] = [
  { id: 'connect', label: 'Connect', icon: 'connect', ready: true, blockedOn: null },
  { id: 'train', label: 'Train', icon: 'train', ready: true, blockedOn: null },
  { id: 'solve', label: 'Solve', icon: 'solve', ready: true, blockedOn: null },
  { id: 'stats', label: 'Stats', icon: 'stats', ready: true, blockedOn: null },
  { id: 'settings', label: 'Settings', icon: 'settings', ready: true, blockedOn: null },
];

/**
 * `public/` is served from the build's base, which is "/" for the Capacitor shells but
 * "/<repo>/" on GitHub Pages — so the icon must be addressed through `BASE_URL`, never as a
 * bare "/app-icon-128.png".
 */
const APP_ICON = `${import.meta.env.BASE_URL}app-icon-128.png`;

export function App() {
  const [tab, setTab] = useState<string>('connect');
  const active = TABS.find((t) => t.id === tab)!;
  /**
   * The first-run guide replaces the tabs entirely until it is finished or skipped, the way
   * the Swift app presents it as a `fullScreenCover`. Settings' "Run setup guide" simply puts
   * the flag back, so it comes round again from here rather than through a second route.
   *
   * The flag back-fills as true for any install that already stored a setting, so an existing
   * user is never shown a tutorial for choices they have already made.
   */
  const settings = useSettings();
  const onboarding = !settings.hasCompletedOnboarding;
  // The bulk stores live in IndexedDB; settings are synchronous, so only the data tabs wait.
  const loaded = useStoresLoaded();
  usePersistOnHide();
  // App-wide, not per-screen: every screen here is read with both hands on a cube, which is
  // exactly what the idle timer's "no touches means nobody is there" assumption gets wrong.
  useScreenWakeLock();

  // The solver's tables take ~350 ms to build and the worker's module graph a moment to load.
  // Doing both now, in the background, is what makes the first scramble appear instantly
  // instead of after a visible stall on the first Solve-tab visit.
  useEffect(() => { prewarmScrambleProvider(); }, []);

  const needsData = tab === 'train' || tab === 'stats' || tab === 'solve';

  return (
    <div className="app">
      {/* One sticky bar: brand on the left, tabs beside it — the usual web shape, rather than
          the phone tab bar this started as. Under 640px the tabs wrap onto their own
          full-width row and spread evenly, which is the phone layout again, just at the top. */}
      <header className="topbar">
        <div className="topbar-inner">
          <div className="brand">
            <img className="brand-icon" src={APP_ICON} alt="" width={26} height={26} />
            <span className="wordmark">BLDTrainer</span>
            <span className="platform-badge">{detectPlatform()}</span>
          </div>

          {!onboarding && (
          <nav className="topnav">
            {TABS.map((t) => (
              <button
                key={t.id}
                className={`${t.id === tab ? 'active' : ''}${t.ready ? '' : ' pending'}`}
                onClick={() => setTab(t.id)}
                aria-current={t.id === tab ? 'page' : undefined}
              >
                <TabIcon name={t.icon} />
                <span>{t.label}</span>
              </button>
            ))}
          </nav>
          )}
        </div>
      </header>

      <main>
        {onboarding ? <OnboardingView />
          : needsData && !loaded ? (
          <section className="panel"><p className="hint">Loading your data…</p></section>
        ) : tab === 'connect' ? <ConnectView />
          : tab === 'train' ? <TrainView />
            : tab === 'solve' ? <SolveView />
            : tab === 'stats' ? <StatsView />
              : tab === 'settings' ? <SettingsView />
                : (
                  <section className="panel">
                    <h2>{active.label}</h2>
                    <p className="hint">Not ported yet. Waiting on {active.blockedOn}</p>
                  </section>
                )}
      </main>
    </div>
  );
}
