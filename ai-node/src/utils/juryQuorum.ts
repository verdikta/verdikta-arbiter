/**
 * How many of a request's jurors must answer before the arbiter answers at all.
 *
 * One of them, by default (owner decision 2026-12-31): when some of a jury's models are down
 * the arbiter answers with the ones that are available, and only a jury of no answers gives
 * no answer. The arbiter stays useful through a provider's outage.
 *
 * The cost is known. From 2026-11 to 2026-12-31 the default was every juror, after a month of
 * bounty records (20 October to 21 November 2026) in which 12 of 314 two-juror evaluations
 * were answered by one model, and three of bounty 398's six: on its third submission two
 * arbiters each ran a different lone juror and rejected it for different reasons. Before
 * 2026-11 the default was half. An answer from part of a jury says so in its justification
 * and its metadata (models_requested, models_successful, models_failed).
 *
 * Below the minimum the route answers 400. The External Adapter then returns an error in
 * commit mode and commits nothing. Code mode has always required every juror.
 *
 * MIN_SUCCESSFUL_MODELS_PERCENT is the operator's override: a share of the jurors, from 0
 * (one juror) to 1 (every juror). 1 is the rule of 2026-11, 0.5 the one before it.
 */

/** One juror: requiredJurors never returns less. */
export const DEFAULT_MIN_SUCCESSFUL_MODELS_PERCENT = 0;

/**
 * The share of jurors that must answer, from MIN_SUCCESSFUL_MODELS_PERCENT.
 *
 * A value that is not a number is not a setting, so the default holds. A number outside the
 * range is held to it: above 1 means every juror, 0 or less means one juror (requiredJurors
 * never returns less than one, where the unchecked value let a jury of no answers through).
 *
 * @param raw - The environment variable as it is set, if it is.
 */
export function minSuccessfulModelsPercent(raw: string | undefined): number {
  if (raw === undefined || raw.trim() === '') return DEFAULT_MIN_SUCCESSFUL_MODELS_PERCENT;
  const value = Number(raw);
  if (!Number.isFinite(value)) {
    console.warn(`⚠️ MIN_SUCCESSFUL_MODELS_PERCENT is not a number; one juror is enough, as by default`);
    return DEFAULT_MIN_SUCCESSFUL_MODELS_PERCENT;
  }
  return Math.min(1, Math.max(0, value));
}

/**
 * @param jurors - The number of models in the request's jury.
 * @param percent - The share that must answer (minSuccessfulModelsPercent).
 * @returns The number of jurors that must answer: at least one, at most all.
 */
export function requiredJurors(jurors: number, percent: number): number {
  return Math.min(jurors, Math.max(1, Math.ceil(jurors * percent)));
}
