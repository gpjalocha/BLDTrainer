/**
 * Which transport this build is running over, decided once at startup.
 *
 * Capacitor exposes `window.Capacitor` only inside the native shells, so the web bundle never
 * even imports the native plugin (`CapacitorBleTransport` loads it dynamically). One build
 * artefact, three runtimes.
 */
import { CapacitorBleTransport, WebBluetoothTransport, type CubeTransport } from '@bld/ble';

export type Platform = 'ios' | 'android' | 'web';

export function detectPlatform(): Platform {
  const cap = (globalThis as { Capacitor?: { getPlatform?: () => string } }).Capacitor;
  const p = cap?.getPlatform?.();
  return p === 'ios' || p === 'android' ? p : 'web';
}

export function isNative(): boolean {
  return detectPlatform() !== 'web';
}

export function makeTransport(): CubeTransport {
  return isNative() ? new CapacitorBleTransport() : new WebBluetoothTransport();
}

/**
 * Whether this runtime can talk to a cube at all.
 *
 * The honest answer on iOS Safari and every other iOS browser is no, and it always will be:
 * WebKit has never implemented Web Bluetooth. The Connect screen says so plainly and points
 * at the App Store build rather than letting the user hunt for a scan button that cannot work.
 */
export function bluetoothSupportStatus(): { supported: boolean; reason?: string } {
  if (isNative()) return { supported: true };
  const nav = globalThis.navigator as { bluetooth?: unknown; userAgent?: string } | undefined;
  if (nav?.bluetooth) return { supported: true };

  const ua = nav?.userAgent ?? '';
  const isIOS = /iPad|iPhone|iPod/.test(ua) || (/Macintosh/.test(ua) && 'ontouchend' in globalThis.document);
  if (isIOS) {
    return {
      supported: false,
      reason:
        'No browser on iOS or iPadOS can connect to a Bluetooth cube — every one of them uses ' +
        'WebKit, which does not implement Web Bluetooth. Install the BLDTrainer app instead; ' +
        'it uses the same code with a native Bluetooth layer.',
    };
  }
  return {
    supported: false,
    reason:
      'This browser does not support Web Bluetooth. Chrome, Edge or Opera on Windows, macOS, ' +
      'Linux, ChromeOS or Android will work. Safari and Firefox do not implement it.',
  };
}
