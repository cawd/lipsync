/** Tuning for the hold-and-slide reading gesture. Distances are in points. */
export const gesture = {
  /** Contact shows at once; a stray tap shorter than this never shares images. */
  dwellMs: 100,
  lockDistance: 92,
  minLockDistance: 30,
  /** High starts lock after this share of the room above them. */
  highStartRatio: 0.65,
  /** Sideways drift allowed per point of upward travel. */
  driftAllowance: 0.7,
};
