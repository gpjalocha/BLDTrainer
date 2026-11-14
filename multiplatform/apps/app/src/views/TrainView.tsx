/**
 * The Train tab: the menu, and the live session it launches.
 *
 * The session gets its cube through a thin adapter over `CubeConnection` — the core session
 * model deliberately knows nothing about BLE, which is what lets it be driven by a fake cube in
 * the tests.
 */

import { useMemo, useState } from 'react';
import type { TrainingConfig, TrainingCubeSource } from '@bld/core';
import { CubeState } from '@bld/core';
import { getConnection } from '../store/cubeStore';
import { useConnectionState } from '../store/cubeStore';
import { TrainMenuView } from './TrainMenuView';
import { TrainSessionView } from './TrainSessionView';

/** Adapts `CubeConnection` to the cube surface a training session needs. */
function makeCubeSource(): TrainingCubeSource {
  const connection = getConnection();
  return {
    get cubeState(): CubeState { return connection.cubeState; },
    get moveCount(): number { return connection.moveCount; },
    resetCubeState: () => connection.resetCubeState(),
    subscribeMoves: (listener) =>
      connection.on('move', (e) => listener({ moveString: e.moveString, timestamp: e.timestamp })),
  };
}

export function TrainView() {
  const [config, setConfig] = useState<TrainingConfig | null>(null);
  const connectionState = useConnectionState();
  const cube = useMemo(makeCubeSource, []);

  if (config) {
    return (
      <TrainSessionView
        // Remount on a new session so the model starts clean.
        key={JSON.stringify({ ...config, selectedPairs: [...(config.selectedPairs ?? [])] })}
        config={config}
        cube={cube}
        onExit={() => setConfig(null)}
      />
    );
  }

  return (
    <div className="stack">
      {connectionState.status !== 'connected' && (
        <p className="warn-banner">
          No cube connected — a session will show cases but cannot detect your execution.
        </p>
      )}
      <TrainMenuView onStart={setConfig} />
    </div>
  );
}
