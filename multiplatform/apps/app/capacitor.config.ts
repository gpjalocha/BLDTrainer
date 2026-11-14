import type { CapacitorConfig } from '@capacitor/cli';

const config: CapacitorConfig = {
  appId: 'com.bldtrainer.app',
  appName: 'BLDTrainer',
  webDir: 'dist',
  // No `server.url` — the bundle ships inside the app, so it works offline. A remote URL here
  // would make the app a thin browser over a website, which is the thing App Review rejects.
  ios: {
    contentInset: 'always',
  },
  android: {
    // The BLE plugin needs BLUETOOTH_SCAN / BLUETOOTH_CONNECT at runtime on API 31+.
    // `androidNeverForLocation` is declared at BleClient.initialize (see CapacitorBleTransport)
    // so ACCESS_FINE_LOCATION is not required — cube scanning genuinely is not location work.
    allowMixedContent: false,
  },
};

export default config;
