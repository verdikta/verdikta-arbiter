// Node A4b: one deadline, from receipt (design §11).

const fs = require('fs');
const path = require('path');
const { codeReview } = require('@verdikta/common');
const {
  DEFAULT_DEADLINE_MS, COMMIT_RESERVE_MS, JUSTIFIER_RESERVE_MS, JUROR_FLOOR_MS, createDeadline, juryWorthCalling,
  roundDeadlineAt, maxDeadlineFromEnv, deadlineMsFor
} = require('../../codeReview/time');
const { CodeReviewAbstain } = require('../../codeReview/errors');

describe('the budget', () => {
  it('780 s is the 840 s bridge timeout less the 60 s commit reserve', () => {
    expect(DEFAULT_DEADLINE_MS).toBe(780000);
    expect(COMMIT_RESERVE_MS).toBe(60000);
    expect(DEFAULT_DEADLINE_MS + COMMIT_RESERVE_MS).toBe(codeReview.MAX_DEADLINE_MS);
  });

  it('the justifier reserve is the AI Node\'s, and the juror floor is above the smallest jury it accepts', () => {
    const source = fs.readFileSync(path.join(__dirname, '../../../../ai-node/src/lib/code-review/deadline.ts'), 'utf8');
    const value = (name) => Number(new RegExp(`${name} = ([0-9]+)`).exec(source)[1]);
    expect(JUSTIFIER_RESERVE_MS).toBe(value('JUSTIFIER_RESERVE_MS'));
    expect(JUROR_FLOOR_MS).toBeGreaterThan(value('MIN_JURY_MS'));
  });

  it('a jury is worth calling only while remaining > reserve + floor', () => {
    const limit = JUSTIFIER_RESERVE_MS + JUROR_FLOOR_MS;
    expect(juryWorthCalling(limit)).toBe(false);
    expect(juryWorthCalling(limit + 1)).toBe(true);
    expect(juryWorthCalling(0)).toBe(false);
  });
});

describe('createDeadline', () => {
  let t;
  const make = (over = {}) => createDeadline({ receivedAt: 1000, deadlineMs: 780000, now: () => t, ...over });

  beforeEach(() => { t = 1000; });

  it('remaining is what is left of it, an integer, from receipt', () => {
    const deadline = make();
    expect(deadline.at).toBe(781000);
    expect(deadline.remaining()).toBe(780000);
    t = 1000 + 123.75;
    expect(deadline.remaining()).toBe(779876);
    expect(Number.isInteger(deadline.remaining())).toBe(true);
  });

  it('time already spent before the deadline object existed counts', () => {
    t = 91000;
    expect(make().remaining()).toBe(690000);
  });

  it('never below zero, and never above the budget when the clock steps back', () => {
    const deadline = make();
    t = 781001;
    expect(deadline.remaining()).toBe(0);
    t = -5000;
    expect(deadline.remaining()).toBe(780000);
  });

  it('passed: exactly at the deadline is still in time, a millisecond later is not', () => {
    const deadline = make();
    t = 781000;
    expect(deadline.passed()).toBe(false);
    t = 781001;
    expect(deadline.passed()).toBe(true);
  });

  it('assertOpen throws the deadline abstention, naming what could not happen', () => {
    const deadline = make();
    expect(() => deadline.assertOpen('commit')).not.toThrow();
    t = 781001;
    expect(() => deadline.assertOpen('commit')).toThrow(CodeReviewAbstain);
    expect(() => deadline.assertOpen('commit')).toThrow(/CODE_REVIEW_DEADLINE.*commit/);
  });

  it('abortAtDeadline fires at the deadline, or at the shorter limit it is given, and clear stops it', async () => {
    const real = createDeadline({ receivedAt: Date.now(), deadlineMs: 30 });
    const one = real.abortAtDeadline();
    const started = Date.now();
    await new Promise((resolve) => one.signal.addEventListener('abort', resolve));
    expect(Date.now() - started).toBeLessThan(1000);
    one.clear();

    const long = createDeadline({ receivedAt: Date.now(), deadlineMs: 60000 });
    const two = long.abortAtDeadline({ maxMs: 20 });
    await new Promise((resolve) => two.signal.addEventListener('abort', resolve));
    two.clear();

    const three = long.abortAtDeadline();
    three.clear();
    await new Promise((resolve) => setTimeout(resolve, 5));
    expect(three.signal.aborted).toBe(false);
  });

  it('race gives the work\'s answer in time, else the deadline abstention, and leaves the work alone', async () => {
    const real = createDeadline({ receivedAt: Date.now(), deadlineMs: 60000 });
    await expect(real.race(Promise.resolve('done'), 'run')).resolves.toBe('done');
    await expect(real.race(Promise.reject(new Error('its own')), 'run')).rejects.toThrow('its own');

    const short = createDeadline({ receivedAt: Date.now(), deadlineMs: 20 });
    let finished = false;
    const work = new Promise((resolve) => setTimeout(() => { finished = true; resolve('late'); }, 60));
    await expect(short.race(work, 'run')).rejects.toThrow(/CODE_REVIEW_DEADLINE/);
    await work;
    expect(finished).toBe(true);
  });
});

// Dispatcher TODO item 16: the aggregator sends the round's deadline with each request, and the
// adapter's own deadline follows it.
describe('the round\'s deadline', () => {
  const NOW = 1_800_000_000_000;

  it('is data.request.deadline in unix seconds, as a number or a string of digits', () => {
    expect(roundDeadlineAt({ request: { deadline: 1_800_000_900 } }, NOW)).toBe(1_800_000_900_000);
    expect(roundDeadlineAt({ request: { deadline: '1800000900' } }, NOW)).toBe(1_800_000_900_000);
  });

  it('is unknown without one (an aggregator from before it), or when the value is no deadline', () => {
    for (const request of [undefined, null, {}, { deadline: null }, { deadline: '' }, { deadline: 0 }, { deadline: -5 }, { deadline: 1.5 },
      { deadline: '0x6b49d200' }, { deadline: 'soon' }, { deadline: {} }, { deadline: [1_800_000_900] }, { deadline: true }, { deadline: Infinity },
      [{ deadline: 1_800_000_900 }], 'deadline', 1_800_000_900]) {
      expect(roundDeadlineAt({ request }, NOW)).toBeNull();
    }
    expect(roundDeadlineAt(undefined, NOW)).toBeNull();
    expect(roundDeadlineAt(null, NOW)).toBeNull();
    // beside the cid and aggId it is not looked for: only the request's own parameters carry it
    expect(roundDeadlineAt({ deadline: 1_800_000_900 }, NOW)).toBeNull();
  });

  it('a deadline already past is the round\'s all the same; one further off than the longest round and an hour is not', () => {
    expect(roundDeadlineAt({ request: { deadline: 1_799_999_000 } }, NOW)).toBe(1_799_999_000_000);
    expect(roundDeadlineAt({ request: { deadline: 1_800_000_000 + 86400 + 3600 } }, NOW)).toBe((1_800_000_000 + 86400 + 3600) * 1000);
    expect(roundDeadlineAt({ request: { deadline: 1_800_000_000 + 86400 + 3601 } }, NOW)).toBeNull();
    expect(roundDeadlineAt({ request: { deadline: 1_800_000_000_000 } }, NOW)).toBeNull();     // milliseconds by mistake
  });
});

describe('a request\'s budget', () => {
  const T0 = 1_800_000_000_000;
  const base = { deadlineMs: 780000, maxDeadlineMs: 3_000_000, receivedAt: T0 };

  it('the fixed deadline when the round\'s is not known, deferred or not', () => {
    expect(deadlineMsFor({ ...base })).toBe(780000);
    expect(deadlineMsFor({ ...base, roundDeadlineAt: null, deferred: true })).toBe(780000);
  });

  it('a 900 s round drawn just now leaves 840 s: the fixed 780 s for a commit answered in place, the 840 s for a deferred one', () => {
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 900000 })).toBe(780000);
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 900000, deferred: true })).toBe(840000);
  });

  it('a round that leaves less gets less: its deadline less the 60 s commit reserve', () => {
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 400000 })).toBe(340000);
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 400000, deferred: true })).toBe(340000);
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 400000.7 })).toBe(340000);
  });

  it('nothing when the round is over or leaves no more than the reserve', () => {
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 60000, deferred: true })).toBe(0);
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 - 5000, deferred: true })).toBe(0);
  });

  it('a long round: the fixed deadline for a commit answered in place, the round\'s time up to the ceiling for a deferred one', () => {
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 7_200_000 })).toBe(780000);
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 1_800_000, deferred: true })).toBe(1_740_000);
    expect(deadlineMsFor({ ...base, roundDeadlineAt: T0 + 7_200_000, deferred: true })).toBe(3_000_000);
  });

  it('with no ceiling set, or one below the fixed deadline, the fixed deadline is the most', () => {
    expect(deadlineMsFor({ deadlineMs: 780000, receivedAt: T0, roundDeadlineAt: T0 + 7_200_000, deferred: true })).toBe(780000);
    expect(deadlineMsFor({ ...base, maxDeadlineMs: 600000, roundDeadlineAt: T0 + 7_200_000, deferred: true })).toBe(780000);
  });

  it('CODE_REVIEW_MAX_DEADLINE_MS: 7,140 s by default; a whole number of milliseconds from the floor to a day less the commit reserve sets it', () => {
    expect(maxDeadlineFromEnv({})).toBe(7_140_000);                                // the longest round, 7,200 s, less the commit reserve
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '1800000' })).toBe(1_800_000);
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: ' 1800000 ' })).toBe(1_800_000);
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '86340000' })).toBe(86_340_000);
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '780000' })).toBe(780000);          // an operator's lower ceiling
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '86340001' })).toBe(7_140_000);
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '500000' })).toBe(7_140_000);       // below the fixed deadline: not a ceiling
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: '500000' }, 300000)).toBe(500000);
    expect(maxDeadlineFromEnv({ CODE_REVIEW_MAX_DEADLINE_MS: 'long' }, 300000)).toBe(7_140_000);
    expect(maxDeadlineFromEnv(undefined, 0)).toBe(7_140_000);
    expect(maxDeadlineFromEnv({}, 8_000_000)).toBe(8_000_000);                     // never below the floor
  });
});
