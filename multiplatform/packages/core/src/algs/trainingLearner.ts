/**
 * The training-session alg auto-learner — the `learnAlgs(from:preferred:)` half of
 * `BLDTrainer/Services/AlgDatabase.swift`.
 *
 * The same rule solve mode applies to a clean reconstruction, plus one training-only addition:
 * here the case is KNOWN up front, so an ambiguous execution is worth remembering as a question
 * rather than being dropped.
 *
 * Per execution: canonicalise, drop it if it contained a corrected mistake (extra moves that
 * cancelled — not a clean performance to learn from), then take the same four readings `match`
 * uses, in the same order, and learn from the candidate TEXTS that reading produces. On the
 * identity orbit those are the published algs; on a fallback they are the wrapped forms, which
 * is the point — every fallback reading expands move-for-move back to what the hands turned, and
 * the execution already replayed to this case's state, so the wrapped text is a correct alg for
 * the case. Recording the unwrapped db alg would be the guess.
 */

import type { CubeState } from '../cube/CubeState';
import type { TrainingConfig, TrainingExecution } from '../training/trainingSession';
import { categoryFor } from '../training/trainingSession';
import {
  algDatabase, preferredTableForTraining, stateKey, type AlgDatabase,
} from './algDatabase';
import { canonicalRawMoveKey } from './rawMoveKey';
import { userAlgStore, type UserAlgStore } from './userAlgStore';

/** A case whose execution matched several published algs; only the user knows which they did. */
export interface TrainingAlgChoice {
  pair: string;
  caseKey: string;
  /** Every published alg with those executed moves, db order. */
  candidates: string[];
}

/**
 * A case whose execution matches NO published alg — not as executed, not regripped, not as any
 * conjugate reading. There is nothing to pick and nothing to auto-learn: the only way to record
 * it is for the user to spell out what their hands did.
 */
export interface TrainingUnknownAlg {
  pair: string;
  state: CubeState;
  /** The executed moves exactly as the cube reported them. */
  moves: string[];
  caseKey: string;
}

export interface TrainingLearnOutcome {
  /** Cases that gained a main alg from this session. */
  learnedMains: string[];
  /** Cases where a DIFFERENT unambiguous alg joined the user's alternatives. */
  learnedAlternatives: string[];
  /** Cases now asking which alg the user performed. */
  choices: TrainingAlgChoice[];
  /** Cases the db has no alg for at all. */
  unknown: TrainingUnknownAlg[];
}

export function learnAlgsFromExecutions(
  executions: readonly TrainingExecution[],
  config: TrainingConfig,
  db: AlgDatabase = algDatabase(),
  store: UserAlgStore = userAlgStore(),
): TrainingLearnOutcome {
  const preferred = preferredTableForTraining(config.pieceType);
  const learnedMains: string[] = [];
  const learnedAlternatives: string[] = [];
  const choices: TrainingAlgChoice[] = [];
  const unknown: TrainingUnknownAlg[] = [];

  for (const execution of executions) {
    const canonical = canonicalRawMoveKey(execution.moves);
    if (!canonical.key || canonical.hadCorrections) continue;
    const caseKey = stateKey(execution.state);
    const candidates = db.algCandidates(execution.moves, preferred);

    if (!candidates) {
      unknown.push({ pair: execution.pair, state: execution.state, moves: execution.moves, caseKey });
      continue;
    }
    if (candidates.length === 1) {
      const only = candidates[0]!;
      if (store.setMainIfUnset(only, caseKey)) {
        learnedMains.push(execution.pair);
      } else if (store.mainAlg(caseKey) !== only && !store.isAlternative(only, caseKey)) {
        store.addAlternative(only, caseKey);
        learnedAlternatives.push(execution.pair);
      }
    } else if (store.requestChoice(candidates, caseKey)) {
      choices.push({ pair: execution.pair, caseKey, candidates });
    }
  }

  return { learnedMains, learnedAlternatives, choices, unknown };
}

/**
 * The `AlgLearner` a training session takes, wired to the real database and store.
 *
 * `onOutcome` receives the result so the finished screen can offer the questions; the session
 * itself deliberately knows nothing about any of this.
 */
export function makeAlgLearner(
  onOutcome: (outcome: TrainingLearnOutcome) => void,
  db: AlgDatabase = algDatabase(),
  store: UserAlgStore = userAlgStore(),
) {
  return {
    learn(executions: TrainingExecution[], config: TrainingConfig): void {
      if (!db.isLoaded) return;
      onOutcome(learnAlgsFromExecutions(executions, config, db, store));
    },
    mainAlg(caseKey: string): string | null {
      return store.mainAlg(caseKey);
    },
  };
}

/** Re-exported so callers do not need to reach into the training module for it. */
export { categoryFor };
