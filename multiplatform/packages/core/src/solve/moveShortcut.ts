/**
 * Port of `BLDTrainer/Models/MoveShortcut.swift`.
 *
 * Recognises short "gesture" patterns in the live move stream so the user can drive the app
 * from the cube instead of reaching for the phone mid-session.
 *
 * Every pattern is deliberately NET-IDENTITY (four quarter turns of one face, or a turn and its
 * inverse): performing one leaves the cube exactly as it was, so a shortcut can never corrupt
 * the tracked state, complete a case by accident, or leave a scramble half-turned. The
 * trade-off is that a genuine `U U'` mistake correction is indistinguishable from the resume
 * gesture — which is why `U U'` is matched ONLY while a session is paused and nothing else is
 * reading the stream.
 *
 * Moves are the user-orientation strings the move events carry, so "U" is the face the user
 * actually has on top.
 */

/** The patterns the app listens for, named once so UI labels and matchers cannot drift apart. */
export const MoveShortcut = {
  /** Four quarter turns of U — training's "reset the cube", solve's "(un)mark the last solve DNF". */
  uQuadLabel: 'U4',
  /**
   * Four counter-clockwise quarter turns of U — solve's "remove the last solve". Spelled out
   * because, unlike the others, direction is what distinguishes it.
   */
  uPrimeQuadLabel: "U'4",
  /** Four quarter turns of D — training's "pause". */
  dQuadLabel: 'D4',
  /** A turn and its inverse — training's "resume" (matched only while paused). */
  uInverseLabel: "U U'",

  uQuad: ['U', 'U', 'U', 'U'] as readonly string[],
  uPrimeQuad: ["U'", "U'", "U'", "U'"] as readonly string[],
  dQuad: ['D', 'D', 'D', 'D'] as readonly string[],
  uInverse: ['U', "U'"] as readonly string[],
  uPrimeInverse: ["U'", 'U'] as readonly string[],
} as const;

export class MoveShortcutDetector {
  /**
   * Longest gap tolerated between two consecutive moves of one pattern, in seconds. A shortcut
   * is a deliberate flick of one face; anything slower is the user thinking, so the buffer is
   * dropped rather than left waiting to be completed by an unrelated later turn.
   */
  maxGap = 1.2;

  private recent: string[] = [];
  private lastTime: number | null = null;
  /** Only as long as the longest pattern the app matches (`U U U U`). */
  private readonly capacity = 4;

  /** `time` is in seconds (any monotonic clock, as long as it is consistent). */
  register(move: string, time: number): void {
    if (this.lastTime !== null && time - this.lastTime > this.maxGap) this.recent.length = 0;
    this.lastTime = time;
    this.recent.push(move);
    if (this.recent.length > this.capacity) {
      this.recent.splice(0, this.recent.length - this.capacity);
    }
  }

  /**
   * True when the moves just registered end with `pattern`. Consumes the buffer on a hit, so a
   * fifth `U` after a `U4` starts a fresh pattern instead of firing it again.
   */
  consume(pattern: readonly string[]): boolean {
    if (pattern.length > this.recent.length) return false;
    const tail = this.recent.slice(this.recent.length - pattern.length);
    if (!tail.every((m, i) => m === pattern[i])) return false;
    this.reset();
    return true;
  }

  /** As `consume`, but for a pattern whose direction does not matter (`U4` either way). */
  consumeQuadEitherDirection(face: string): boolean {
    return this.consume([face, face, face, face]) || this.consume([`${face}'`, `${face}'`, `${face}'`, `${face}'`]);
  }

  reset(): void {
    this.recent.length = 0;
    this.lastTime = null;
  }
}
