/**
 * Direct port of `BLDTrainerTests/ScrambleProgressTests.swift`, case for case.
 *
 * Several of these pin reported field bugs (the over-turned "D2" that produced a spurious
 * "Fix: D2", the commuting "R L" swap read as a divergence), so they are worth carrying over
 * verbatim rather than rewriting.
 */

import { describe, expect, it } from 'vitest';
import {
  canonicalizedInverse, evaluateScrambleProgress, reducedMoves,
} from '../src/solve/scrambleProgress';

const evaluate = evaluateScrambleProgress;

describe('scramble progress', () => {
  it('matches an in-order execution', () => {
    const p = evaluate(['R', 'L'], ['R', 'L']);
    expect(p.status).toBe('scrambled');
    expect(p.tokenStates).toEqual(['matched', 'matched']);
    expect(p.correctionMoves).toEqual([]);
  });

  it('does not call a swapped opposite-face pair a fix', () => {
    // "R L" performed as "L R" — these commute, so this is not a divergence.
    const p = evaluate(['R', 'L'], ['L', 'R']);
    expect(p.status).toBe('scrambled');
    expect(p.tokenStates).toEqual(['matched', 'matched']);
    expect(p.correctionMoves).toEqual([]);
  });

  it('treats the second half of a swappable pair done first as pending, not a fix', () => {
    const p = evaluate(['R', 'L', 'U'], ['L']);
    expect(p.status).toBe('noFix');
    expect(p.tokenStates).toEqual(['pending', 'matched', 'pending']);
    expect(p.correctionMoves).toEqual([]);
  });

  it('reports a genuine wrong second move as a fix', () => {
    expect(evaluate(['R', 'L', 'U'], ['L', 'D']).status).toBe('fix');
  });

  it('does not treat non-opposite faces as swappable', () => {
    // R and U are on different axes but are not opposite faces — out of order is a real divergence.
    expect(evaluate(['R', 'U'], ['U', 'R']).status).toBe('fix');
  });

  it('un-matches a double turn that was over-turned back to identity', () => {
    // Reported bug, part 1: four D quarter turns net to identity, so "D2" must fall back to
    // pending rather than staying green with a spurious "Fix: D2".
    const p = evaluate(['D2', 'U'], ['D', 'D', 'D', 'D']);
    expect(p.status).toBe('noFix');
    expect(p.tokenStates).toEqual(['pending', 'pending']);
    expect(p.correctionMoves).toEqual([]);
  });

  it('lets a commuting single proceed while an earlier double is undone', () => {
    // Reported bug, part 2: the old matcher wrongly reported "Fix: U'" here.
    const p = evaluate(['D2', 'U'], ['D', 'D', 'D', 'D', 'U']);
    expect(p.status).toBe('noFix');
    expect(p.tokenStates).toEqual(['pending', 'matched']);
    expect(p.correctionMoves).toEqual([]);
  });

  it('allows a same-axis group to be completed out of order', () => {
    const p = evaluate(['D2', 'U'], ['U', 'D', 'D']);
    expect(p.status).toBe('scrambled');
    expect(p.tokenStates).toEqual(['matched', 'matched']);
    expect(p.correctionMoves).toEqual([]);
  });

  it('marks a half-done double as partial', () => {
    const p = evaluate(['D2', 'U'], ['D']);
    expect(p.status).toBe('noFix');
    expect(p.tokenStates).toEqual(['partial', 'pending']);
    expect(p.correctionMoves).toEqual([]);
  });

  it('reports a stray move after a full scramble as a fix', () => {
    const p = evaluate(['R'], ['R', 'F']);
    expect(p.status).toBe('fix');
    expect(p.tokenStates).toEqual(['matched']);
    expect(p.correctionMoves).toEqual(["F'"]);
  });

  it('compresses a correction across commuting faces', () => {
    // The fix for "U D U D U" must read "U D2", not "U' D' U' D' U'".
    const p = evaluate(['F2'], ['U', 'D', 'U', 'D', 'U']);
    expect(p.status).toBe('fix');
    expect(p.correctionMoves).toEqual(['U', 'D2']);
  });

  it('does not report a fix further down the line after a commuting swap', () => {
    const p = evaluate(['R', 'L', 'U', 'D2'], ['L', 'R', 'U']);
    expect(p.status).toBe('noFix');
    expect(p.tokenStates).toEqual(['matched', 'matched', 'matched', 'pending']);
    expect(p.correctionMoves).toEqual([]);
  });
});

describe('canonicalizedInverse', () => {
  it('cancels a same face across an intervening same-axis turn', () => {
    // "D2 U2 D2" from an adjacent-only merge must collapse to "U2".
    expect(canonicalizedInverse(['D', 'D', 'U', 'U', 'D', 'D'])).toEqual(['U2']);
  });

  it('inverts and reverses', () => {
    expect(canonicalizedInverse(['L', 'L', 'U', 'B', 'B'])).toEqual(['B2', "U'", 'L2']);
  });
});

describe('reducedMoves', () => {
  it('combines and cancels across commuting moves', () => {
    expect(reducedMoves(['D', 'D'])).toEqual(['D2']);
    expect(reducedMoves(['D', "D'"])).toEqual([]);
    expect(reducedMoves(['D2', 'D'])).toEqual(["D'"]);
    expect(reducedMoves(['U2', 'D', "U'"])).toEqual(['U', 'D']);
    expect(reducedMoves(['U2', 'D', 'U2'])).toEqual(['D']);
    expect(reducedMoves(['F', 'F', 'U', "U'", 'U'])).toEqual(['F2', 'U']);
    expect(reducedMoves(['D', 'D', 'D', 'D', 'D', 'D'])).toEqual(['D2']);
  });
});
