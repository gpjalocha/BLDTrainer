/**
 * The 3D reconstruction player — the React counterpart of `Views/CubeReconstructionView.swift`.
 *
 * Replays a recorded solve 1:1 against the wall clock: the schedule carries each move's real
 * completion time, so the playback shows the pauses and the bursts exactly as they happened.
 * Rendering is a plain 2D canvas over `project`'s painter-sorted, backface-culled quads — the
 * cube is convex, so a depth sort is exact and no WebGL is needed.
 *
 * The drag rotates the view (azimuth and elevation), never the cube: a whole-cube ROTATION in
 * the solve is a real move in the schedule and animates as its own regrip keyframe.
 */

import { useCallback, useEffect, useRef, useState } from 'react';
import {
  DEFAULT_ORIENTATION, faceColor, project, scheduleStartTime, stateAt,
  type CubeColor, type CubeOrientation, type ReconstructionSchedule,
} from '@bld/core';

const SWATCH: Record<CubeColor, string> = {
  white: '#f5f5f7',
  yellow: '#ffd60a',
  red: '#e5342b',
  orange: '#ff8c00',
  green: '#1db954',
  blue: '#1f6feb',
};

/** Interior plastic. Drawn for every exposed cubie face so the cube reads as solid. */
const BODY = '#111214';

const SPEEDS = [0.25, 0.5, 1, 2] as const;

export interface CubeReconstructionPlayerProps {
  schedule: ReconstructionSchedule;
  orientation?: CubeOrientation;
  /** Called with the playhead on every frame, so a caller can highlight the active row. */
  onTimeChange?: (t: number) => void;
  /**
   * A time being scrubbed elsewhere (the execution staircase). While non-null the cube shows
   * THAT instant instead of its own playhead and playback is paused, so dragging over the
   * staircase drives the cube — the other half of the link `onTimeChange` provides.
   *
   * It deliberately does not move `timeRef`: releasing the scrub returns the cube to wherever
   * playback actually was, rather than leaving the playhead wherever the finger happened to lift.
   */
  externalScrub?: number | null;
  height?: number;
}

export function CubeReconstructionPlayer({
  schedule, orientation = DEFAULT_ORIENTATION, onTimeChange, externalScrub = null,
  height = 260,
}: CubeReconstructionPlayerProps) {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const [playing, setPlaying] = useState(false);
  const [speed, setSpeed] = useState<number>(1);
  // The playhead lives in a ref as well as state: the animation loop must read and write it
  // every frame without re-subscribing, while the scrubber needs a rendered value.
  const timeRef = useRef(0);
  const [displayTime, setDisplayTime] = useState(0);
  // Default framing, matching `CubeReconstructionView.swift`: looking at the cube's RIGHT-front.
  // A NEGATIVE azimuth is what brings R forward — the positive default this was ported with
  // showed the L face instead, i.e. the mirror of the view the iOS app opens on.
  const viewRef = useRef({ azimuth: -0.5, elevation: 0.6 });
  const dragRef = useRef<{ x: number; y: number } | null>(null);
  // Mirrored into a ref so `draw` — which the animation loop calls directly — sees the current
  // scrub without being rebuilt, and so the loop's own frames render the scrubbed instant too.
  const scrubRef = useRef<number | null>(externalScrub);
  scrubRef.current = externalScrub;

  const start = Math.max(0, scheduleStartTime(schedule) - 0.4);
  const end = schedule.finishTime;

  const setTime = useCallback((t: number) => {
    const clamped = Math.min(Math.max(t, start), end);
    timeRef.current = clamped;
    setDisplayTime(clamped);
    onTimeChange?.(clamped);
  }, [start, end, onTimeChange]);

  // Reset the playhead whenever a different solve is loaded.
  useEffect(() => {
    timeRef.current = start;
    setDisplayTime(start);
    setPlaying(false);
  }, [schedule, start]);

  /** Draw one frame at the current playhead. */
  const draw = useCallback(() => {
    const canvas = canvasRef.current;
    if (!canvas) return;
    const ctx = canvas.getContext('2d');
    if (!ctx) return;

    const dpr = window.devicePixelRatio || 1;
    const cssW = canvas.clientWidth;
    const cssH = canvas.clientHeight;
    if (canvas.width !== Math.round(cssW * dpr) || canvas.height !== Math.round(cssH * dpr)) {
      canvas.width = Math.round(cssW * dpr);
      canvas.height = Math.round(cssH * dpr);
    }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, cssW, cssH);

    const { state, turning } = stateAt(schedule, scrubRef.current ?? timeRef.current);
    const faces = project(state, {
      azimuth: viewRef.current.azimuth,
      elevation: viewRef.current.elevation,
      turning,
    });

    // The cube spans about 3 units plus the diagonal; scale to fit with a margin. The divisor
    // is against the SHORTER side, so it is the margin the cube keeps when the canvas is at
    // its tightest — a rotation must not clip a corner off at any angle the drag can reach.
    const scale = Math.min(cssW, cssH) / 5.2;
    const cx = cssW / 2;
    const cy = cssH / 2;

    for (const f of faces) {
      ctx.beginPath();
      f.corners.forEach(([x, y], i) => {
        // Canvas y grows downward; the model's y grows up.
        const px = cx + x * scale;
        const py = cy - y * scale;
        if (i === 0) ctx.moveTo(px, py);
        else ctx.lineTo(px, py);
      });
      ctx.closePath();
      ctx.fillStyle = f.face === null ? BODY : SWATCH[faceColor(f.face, orientation)];
      ctx.fill();
      ctx.lineWidth = f.face === null ? 1 : 1.5;
      ctx.strokeStyle = '#0b0b0c';
      ctx.stroke();
    }
  }, [schedule, orientation]);

  // Redraw on any input that is not the playback loop (scrub, drag, new solve).
  useEffect(() => { draw(); }, [draw, displayTime, externalScrub]);

  // A scrub elsewhere takes the cube over, so playback stops rather than fighting the finger.
  useEffect(() => {
    if (externalScrub !== null) setPlaying(false);
  }, [externalScrub]);

  useEffect(() => {
    if (!playing) return;
    let raf = 0;
    let last = performance.now();
    const step = (now: number) => {
      const dt = ((now - last) / 1000) * speed;
      last = now;
      const next = timeRef.current + dt;
      if (next >= end) {
        timeRef.current = end;
        setDisplayTime(end);
        onTimeChange?.(end);
        setPlaying(false);
        draw();
        return;
      }
      timeRef.current = next;
      setDisplayTime(next);
      onTimeChange?.(next);
      draw();
      raf = requestAnimationFrame(step);
    };
    raf = requestAnimationFrame(step);
    return () => cancelAnimationFrame(raf);
  }, [playing, speed, end, draw, onTimeChange]);

  const onPointerDown = (e: React.PointerEvent<HTMLCanvasElement>) => {
    dragRef.current = { x: e.clientX, y: e.clientY };
    e.currentTarget.setPointerCapture(e.pointerId);
  };
  const onPointerMove = (e: React.PointerEvent<HTMLCanvasElement>) => {
    const d = dragRef.current;
    if (!d) return;
    viewRef.current = {
      azimuth: viewRef.current.azimuth + (e.clientX - d.x) * 0.01,
      // Clamped so the cube never flips through the poles, where the projection degenerates.
      elevation: Math.min(Math.max(viewRef.current.elevation + (e.clientY - d.y) * 0.01, -1.4), 1.4),
    };
    dragRef.current = { x: e.clientX, y: e.clientY };
    draw();
  };
  const endDrag = () => { dragRef.current = null; };

  const togglePlay = () => {
    // Restarting from the end replays from the top rather than sitting still.
    if (!playing && timeRef.current >= end - 1e-6) setTime(start);
    setPlaying((p) => !p);
  };

  return (
    <div className="stack">
      <canvas
        ref={canvasRef}
        className="cube3d"
        style={{ height }}
        onPointerDown={onPointerDown}
        onPointerMove={onPointerMove}
        onPointerUp={endDrag}
        onPointerCancel={endDrag}
      />
      <div className="row">
        <button className="primary" onClick={togglePlay}>{playing ? 'Pause' : 'Play'}</button>
        <button onClick={() => { setPlaying(false); setTime(start); }}>Restart</button>
        <span className="muted mono">
          {((externalScrub ?? displayTime) - start).toFixed(2)}s
        </span>
        <div className="seg">
          {SPEEDS.map((s) => (
            <button key={s} className={speed === s ? 'on' : ''} onClick={() => setSpeed(s)}>
              {s}&times;
            </button>
          ))}
        </div>
      </div>
      {/* `value` follows an external scrub too, so the slider never disagrees with the cube. */}
      <input
        type="range"
        min={start}
        max={end}
        step={0.01}
        value={externalScrub ?? displayTime}
        onChange={(e) => { setPlaying(false); setTime(Number(e.target.value)); }}
      />
      <p className="hint">Drag the cube to look around. The replay runs at the solve’s real pace.</p>
    </div>
  );
}
