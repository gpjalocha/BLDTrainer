import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';
import basicSsl from '@vitejs/plugin-basic-ssl';

/**
 * One build serves all three targets.
 *
 * - Web (GitHub Pages): `VITE_BASE=/<repo>/ pnpm build`, since Pages serves from a subpath.
 * - iOS / Android: the default base of "/" — Capacitor serves the bundle from the app's own
 *   origin, and a subpath base would break every asset URL.
 *
 * `VITE_LAN=1` (via `pnpm dev:lan`) exposes the dev server to the local network over HTTPS
 * with a self-signed certificate. The HTTPS is not optional decoration: Web Bluetooth is
 * gated on a secure context, and while `http://localhost` is special-cased as one,
 * `http://192.168.x.x` is not — over plain HTTP a phone would load the page with
 * `navigator.bluetooth` undefined and no way to connect a cube.
 */
const lan = process.env.VITE_LAN === '1';

export default defineConfig({
  base: process.env.VITE_BASE ?? '/',
  plugins: [react(), ...(lan ? [basicSsl()] : [])],
  server: {
    // The alg database is imported straight out of the Swift app's Resources/ directory rather
    // than copied here, so the dev server has to be allowed to read above the app root.
    fs: { allow: ['..', '../..', '../../..'] },
    ...(lan
      ? {
          host: true, // bind 0.0.0.0 so other devices on the Wi-Fi can reach it
          port: 5173,
          strictPort: true,
        }
      : {}),
  },
  build: {
    outDir: 'dist',
    // The alg database is ~1.5 MB; keep it a separate chunk so the shell paints before it lands.
    rollupOptions: {
      output: {
        manualChunks: (id) => (id.includes('blddb') ? 'algdb' : undefined),
      },
    },
  },
  worker: { format: 'es' },
});
