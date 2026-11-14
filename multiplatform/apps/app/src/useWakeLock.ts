/**
 * Keeps the screen awake for as long as the app is open and visible.
 *
 * The web counterpart of `Services/ScreenWakeManager.swift`, which takes an app-wide hold while
 * the scene is active rather than per-screen ones: every screen in this app is read with both
 * hands on a cube, which is exactly the case the platform's "no touches means nobody is there"
 * idle timer gets wrong. A memo long enough to be worth timing is a memo long enough for the
 * phone to dim in the middle of it.
 *
 * TWO backends, because the standard API does not reach the browser this app is most used in on
 * a phone. See `bluefyScreenDim` below.
 *
 * Three details the standard API forces, each of which breaks the hold if ignored:
 *
 *  - the sentinel is released BY THE BROWSER whenever the page stops being visible, and is NOT
 *    restored when it comes back — so `visibilitychange` has to re-request rather than assume
 *    the hold survived a tab switch, an app switch or a screen lock;
 *  - `request()` REJECTS rather than resolving to null when the platform refuses (Firefox has no
 *    implementation, Android declines below a battery threshold, and any document that is not
 *    currently visible is refused), so every call needs a catch. Failing silently is deliberate:
 *    a screen that dims is worse than one that does not, but it is not worth an error banner;
 *  - the request is async, so the effect can be torn down while one is still in flight. The
 *    `live` flag is what stops that resolution from installing a sentinel nothing will release.
 *
 * Standard-API support is Chrome/Edge, Android, and Safari 16.4+ (and, because of a long-lived
 * WebKit bug, installed iOS PWAs only from 18.4). There is deliberately no muted-video fallback
 * for what is left: it costs real battery for a hold the browser may ignore anyway.
 */

import { useEffect } from 'react';

/**
 * Bluefy's non-standard switch, and why it is worth carrying.
 *
 * On iOS this app is only usable in Bluefy — WebKit has never implemented Web Bluetooth, so
 * Safari can time a solve but can never connect to the cube being solved (`bluetoothSupportStatus`
 * says exactly that). Bluefy is a WKWebView host rather than Safari, and WKWebView embedders do
 * not reliably get the Screen Wake Lock API; Bluefy shipping its own switch is fairly strong
 * evidence it did not have the standard one. Its 3.8.1 release notes document
 * `bluetooth.setScreenDimEnabled(enabled)` as "allows web apps to prevent the device from sleep",
 * so dimming DISABLED is the awake state and `false` is the argument that keeps the screen on.
 *
 * Tried only after the standard API, and structurally detected rather than sniffed from the user
 * agent: it is one vendor's method bolted onto an unrelated namespace, so if a future Bluefy
 * exposes `navigator.wakeLock` the standard path simply wins and this is never reached. Unlike a
 * sentinel it hands back nothing and the browser never releases it for us, which is why the
 * hidden branch of `onVisibilityChange` exists.
 *
 * Accessed through the same structural cast `webBluetooth.ts` uses — the project hand-rolls its
 * Web Bluetooth types rather than depending on `@types/web-bluetooth`.
 */
function bluefyScreenDim(): ((enabled: boolean) => void) | null {
  const bt = (globalThis.navigator as unknown as {
    bluetooth?: { setScreenDimEnabled?: (enabled: boolean) => void };
  } | undefined)?.bluetooth;
  return typeof bt?.setScreenDimEnabled === 'function' ? bt.setScreenDimEnabled.bind(bt) : null;
}

export function useScreenWakeLock(): void {
  useEffect(() => {
    // Typed as always-present by lib.dom, but genuinely undefined on Firefox and on any
    // insecure origin, so the runtime check is not redundant with the types.
    const api = navigator.wakeLock as WakeLock | undefined;
    const setScreenDim = api ? null : bluefyScreenDim();
    if (!api && !setScreenDim) return;

    let live = true;
    let sentinel: WakeLockSentinel | null = null;
    let dimSuppressed = false;

    const acquire = async (): Promise<void> => {
      if (!live || document.visibilityState !== 'visible') return;

      if (setScreenDim) {
        if (dimSuppressed) return;
        try {
          setScreenDim(false);
          dimSuppressed = true;
        } catch {
          // A Bluefy old enough to expose the name but not honour the call. Nothing to do.
        }
        return;
      }

      if (sentinel !== null) return;
      try {
        const next = await api!.request('screen');
        if (!live) { void next.release().catch(() => {}); return; }
        sentinel = next;
        // The browser drops the lock on hide; clearing our handle is what makes the next
        // visibility change re-request instead of believing it still holds one.
        next.addEventListener('release', () => { if (sentinel === next) sentinel = null; });
      } catch {
        // Unsupported, low battery, or the page is not visible after all. Nothing to do.
      }
    };

    const release = (): void => {
      if (setScreenDim) {
        if (!dimSuppressed) return;
        dimSuppressed = false;
        try { setScreenDim(true); } catch { /* see acquire */ }
        return;
      }
      void sentinel?.release().catch(() => {});
      sentinel = null;
    };

    const onVisibilityChange = (): void => {
      if (document.visibilityState === 'visible') { void acquire(); return; }
      // The standard API releases itself on hide. Bluefy's is a plain native flag that would
      // otherwise stay set while the user is reading some other page in the same browser.
      if (setScreenDim) release();
    };

    void acquire();
    document.addEventListener('visibilitychange', onVisibilityChange);
    return () => {
      live = false;
      document.removeEventListener('visibilitychange', onVisibilityChange);
      release();
    };
  }, []);
}
