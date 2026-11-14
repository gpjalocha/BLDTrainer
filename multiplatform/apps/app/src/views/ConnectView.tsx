/**
 * Port of `BLDTrainer/Views/ConnectView.swift`, with the one branch the Swift version never
 * needed: on the web there is no scan list, because Web Bluetooth cannot enumerate. The page
 * offers the browser's own chooser instead, and says why.
 */

import { useEffect, useState } from 'react';
import type { DiscoveredDevice } from '@bld/ble';
import { CubeNet } from '../components/CubeNet';
import { bluetoothSupportStatus, detectPlatform } from '../platform';
import { useSettings } from '../store/appStore';
import {
  clearGyroPrompt,
  getConnection,
  useBattery,
  useConnectionState,
  useDevices,
  useFacelets,
  useGyroPrompt,
  useLastMove,
  useLogTail,
  useMoveCount,
} from '../store/cubeStore';

export function ConnectView() {
  const connection = getConnection();
  const state = useConnectionState();
  const devices = useDevices();
  const support = bluetoothSupportStatus();
  const [busy, setBusy] = useState(false);
  const [macPrompt, setMacPrompt] = useState<{ suggested: string | null; required: boolean } | null>(null);

  useEffect(() => connection.on('macEntryRequested', setMacPrompt), [connection]);

  // Stop a running scan when the view goes away, mirroring ConnectView.onDisappear — an
  // unbounded scan keeps the radio hot across the whole app.
  useEffect(() => () => void connection.stopScanning(), [connection]);

  if (!support.supported) {
    return (
      <section className="panel">
        <h2>Bluetooth unavailable</h2>
        <p className="warning">{support.reason}</p>
      </section>
    );
  }

  const scan = async () => {
    setBusy(true);
    try {
      if (connection.supportsScanning) {
        await connection.startScanning();
      } else {
        const device = await connection.chooseDevice();
        if (device) await connection.connect(device);
      }
    } finally {
      setBusy(false);
    }
  };

  const connect = async (device: DiscoveredDevice) => {
    setBusy(true);
    try {
      await connection.connect(device);
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="stack">
      <section className="panel">
        <div className="row">
          <button onClick={scan} disabled={busy || state.status === 'connected'}>
            {connection.supportsScanning ? 'Scan for cubes' : 'Choose cube…'}
          </button>
          {state.status === 'connected' && (
            <button onClick={() => void connection.disconnect()}>Disconnect</button>
          )}
        </div>
        <StatusLine />
        {!connection.supportsScanning && state.status !== 'connected' && (
          <p className="hint">
            This browser picks the cube through its own dialog — Web Bluetooth cannot list
            devices in the page. The installed app shows a scan list instead.
          </p>
        )}
      </section>

      {connection.supportsScanning && devices.length > 0 && state.status !== 'connected' && (
        <section className="panel">
          <h2>Cubes found</h2>
          <ul className="device-list">
            {devices.map((d) => (
              <li key={d.id}>
                <button onClick={() => void connect(d)} disabled={busy}>
                  <span className="device-name">{d.name}</span>
                  {d.mac && <span className="device-mac">{d.mac}</span>}
                  {typeof d.rssi === 'number' && <span className="device-rssi">{d.rssi} dBm</span>}
                </button>
              </li>
            ))}
          </ul>
        </section>
      )}

      {state.status === 'connected' && <ConnectedPanel />}
      <GyroPrompt />
      {macPrompt && <MacPrompt prompt={macPrompt} onDone={() => setMacPrompt(null)} />}
      <DiagnosticsPanel />
    </div>
  );
}

function StatusLine() {
  const state = useConnectionState();
  switch (state.status) {
    case 'disconnected':
      return <p className="status">Not connected.</p>;
    case 'scanning':
      return <p className="status">Scanning…</p>;
    case 'connecting':
      return <p className="status">Connecting to {state.device.name}…</p>;
    case 'connected':
      return <p className="status ok">Connected to {state.device.name}</p>;
    case 'error':
      return <p className="status warning">{state.message}</p>;
  }
}

function ConnectedPanel() {
  const connection = getConnection();
  const settings = useSettings();
  const facelets = useFacelets();
  const battery = useBattery();
  const moveCount = useMoveCount();
  const lastMove = useLastMove();

  return (
    <section className="panel">
      <div className="row space-between">
        <h2>Cube</h2>
        <span className="muted">
          {battery}% · {moveCount} moves{lastMove ? ` · last ${lastMove.moveString}` : ''}
        </span>
      </div>
      {/* The user's own orientation, NOT the default: this net exists to confirm the cube is
          tracking, and drawing a white-top/red-front cube for someone who solves yellow-top
          makes a correctly tracking cube look broken. */}
      <CubeNet facelets={facelets} orientation={settings.orientation} size={18} />
      <div className="row">
        {/* The user vouching for the physical cube, not just a re-anchor: the Solve tab's
            ledger is allowed to re-anchor on this, which is what clears a stuck DNF screen
            after the cube slept mid-recovery. */}
        <button onClick={() => connection.assertCubeSolved()}>Reset cube</button>
        <button onClick={() => connection.requestBattery()}>Refresh battery</button>
        {connection.supportsGyro && (
          <button onClick={() => connection.setGyroscopeEnabled(false)}>Disable gyroscope</button>
        )}
        {connection.usesManualMAC && (
          <button onClick={() => connection.forceManualMACEntry()}>Re-enter cube MAC</button>
        )}
      </div>
    </section>
  );
}

/**
 * The cube volunteers that its gyroscope is on; the app has no use for the data and the sensor
 * costs the cube real battery life. The driver raises this once per connection.
 */
function GyroPrompt() {
  const connection = getConnection();
  const pending = useGyroPrompt();
  if (!pending) return null;
  return (
    <section className="panel">
      <div className="confirm">
        <p>Disable gyroscope?</p>
        <p className="hint">
          The app is not using gyroscope data. Turning it off will save your cube&apos;s battery.
        </p>
        <div className="row">
          <button
            className="primary"
            onClick={() => { connection.setGyroscopeEnabled(false); clearGyroPrompt(); }}
          >
            Disable
          </button>
          <button onClick={clearGyroPrompt}>Keep it on</button>
        </div>
      </div>
    </section>
  );
}

function MacPrompt({
  prompt,
  onDone,
}: {
  prompt: { suggested: string | null; required: boolean };
  onDone: () => void;
}) {
  const connection = getConnection();
  const [value, setValue] = useState(prompt.suggested ?? '');

  return (
    <section className="panel">
      <h2>Enter cube MAC address</h2>
      <p className="hint">
        This cube&apos;s encryption key comes from its Bluetooth MAC, which {detectPlatform() === 'android'
          ? 'the app could not read for this device'
          : 'this platform does not expose'}
        . Any BLE scanner app will show it. Accepted as <code>aa:bb:cc:dd:ee:ff</code> or 12 hex digits.
      </p>
      <div className="row">
        <input
          value={value}
          onChange={(e) => setValue(e.target.value)}
          placeholder="aa:bb:cc:dd:ee:ff"
          spellCheck={false}
          autoCapitalize="none"
        />
        <button
          onClick={() => {
            connection.submitManualMAC(value);
            onDone();
          }}
        >
          Use this MAC
        </button>
        <button
          onClick={() => {
            if (prompt.required) void connection.disconnect();
            onDone();
          }}
        >
          Cancel
        </button>
      </div>
    </section>
  );
}

function DiagnosticsPanel() {
  const lines = useLogTail(80);
  const [open, setOpen] = useState(false);
  if (lines.length === 0) return null;
  return (
    <section className="panel">
      <button className="link" onClick={() => setOpen((o) => !o)}>
        {open ? 'Hide' : 'Show'} diagnostics log ({lines.length})
      </button>
      {open && (
        <pre className="log">
          {lines.join('\n')}
        </pre>
      )}
    </section>
  );
}
