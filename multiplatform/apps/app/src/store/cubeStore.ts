/**
 * React bindings over `CubeConnection`.
 *
 * Built on `useSyncExternalStore` with per-field selectors rather than a context object
 * holding the whole connection. That is a direct response to the Swift app's most expensive
 * documented bug: views observing the BluetoothManager re-rendered on EVERY BLE packet, which
 * made the training menu lag and the stats table crawl. Here a component subscribes to the one
 * value it reads, so a move event re-renders the cube net and nothing else.
 */

import { useCallback, useMemo, useSyncExternalStore } from 'react';
import {
  CubeConnection,
  type ConnectionState,
  type CubeConnectionEvents,
  type CubeMoveEvent,
  type DiscoveredDevice,
} from '@bld/ble';
import { CubeState, appSettings } from '@bld/core';
import { makeTransport } from '../platform';

let singleton: CubeConnection | null = null;

export function getConnection(): CubeConnection {
  if (singleton === null) {
    singleton = new CubeConnection({
      transport: makeTransport(),
      // Read live: an orientation change in Settings must apply to the very next move.
      getOrientation: () => appSettings().orientation,
      getVerboseLogging: () => false,
    });
    installGyroPromptLatch(singleton);
  }
  return singleton;
}

/**
 * The gyroscope-disable prompt, latched on the connection rather than held in the view.
 *
 * The driver raises it once per connection, at whatever moment the cube first reports its
 * gyroscope active — which is very often while the user is on another tab, and React unmounts
 * a tab's view when they leave it. A listener installed by `ConnectView` would therefore miss
 * the only notification there is, and the cube would quietly go on draining its battery.
 * Latching here (Swift keeps the equivalent flag on `BluetoothManager`) means the prompt is
 * still waiting whenever the user next opens the tab.
 */
let gyroPromptPending = false;
const gyroListeners = new Set<() => void>();

function notifyGyroListeners(): void {
  for (const l of gyroListeners) l();
}

function installGyroPromptLatch(connection: CubeConnection): void {
  connection.on('gyroPrompt', () => {
    gyroPromptPending = true;
    notifyGyroListeners();
  });
  connection.on('connectionState', (state) => {
    // A prompt belongs to the connection that raised it.
    if (state.status !== 'connected' && gyroPromptPending) {
      gyroPromptPending = false;
      notifyGyroListeners();
    }
  });
}

export function useGyroPrompt(): boolean {
  getConnection(); // ensure the latch exists before anything can read it
  return useSyncExternalStore(
    (onChange) => { gyroListeners.add(onChange); return () => void gyroListeners.delete(onChange); },
    () => gyroPromptPending,
    () => gyroPromptPending,
  );
}

export function clearGyroPrompt(): void {
  if (!gyroPromptPending) return;
  gyroPromptPending = false;
  notifyGyroListeners();
}

/**
 * Subscribe to ONE connection event and read ONE derived value from it.
 *
 * The narrow subscription is the point: a component that shows the battery level must not
 * re-render on every move packet. `getSnapshot` must also return a value that compares equal
 * between renders when nothing changed, which is why the cube state is read as a string.
 */
function useConnectionValue<T>(
  event: keyof CubeConnectionEvents,
  read: (c: CubeConnection) => T,
): T {
  const connection = getConnection();
  const subscribe = useCallback(
    (onChange: () => void) => connection.on(event, () => onChange()),
    [connection, event],
  );
  return useSyncExternalStore(
    subscribe,
    () => read(connection),
    () => read(connection),
  );
}

export function useConnectionState(): ConnectionState {
  return useConnectionValue('connectionState', (c) => c.state);
}

export function useDevices(): readonly DiscoveredDevice[] {
  return useConnectionValue('devices', (c) => c.devices);
}

export function useBattery(): number {
  return useConnectionValue('battery', (c) => c.battery);
}

export function useMoveCount(): number {
  return useConnectionValue('cubeState', (c) => c.moveCount);
}

/**
 * The facelet string rather than the CubeState object: `CubeState` is mutated in place on the
 * move path, so returning it from a snapshot would compare equal to itself and never re-render.
 * A string snapshot is both correct and cheap to compare.
 */
export function useFacelets(): string {
  return useConnectionValue('cubeState', (c) => c.cubeState.asString());
}

export function useLastMove(): CubeMoveEvent | null {
  return useConnectionValue('move', (c) => c.lastMove);
}

/** A bounded log tail for the diagnostics view. */
const logRing: string[] = [];
const LOG_CAPACITY = 500;

export function useLogTail(count = 60): readonly string[] {
  const connection = getConnection();
  const subscribe = useCallback(
    (onChange: () => void) =>
      connection.on('log', (message: string) => {
        logRing.push(`${new Date().toLocaleTimeString()}  ${message}`);
        if (logRing.length > LOG_CAPACITY) logRing.splice(0, logRing.length - LOG_CAPACITY);
        onChange();
      }),
    [connection],
  );
  const snapshot = useSyncExternalStore(
    subscribe,
    () => logRing.length,
    () => logRing.length,
  );
  return useMemo(() => logRing.slice(-count), [snapshot, count]);
}

export { CubeState };
