import assert from 'node:assert/strict';

export const laneSeconds = 600;
export const groupSecondsMax = 900;
export const promotionBuild = 'promotion-tests';
export const promotionBuildSeconds = 5400;
export const productBuild = 'product';
export const productBuildSeconds = 1500;
const extendedBuilds = new Map([[promotionBuild, promotionBuildSeconds], [productBuild, productBuildSeconds]]);

export function laneBudget(groups, explicit, proof) {
  const proving = groups.includes(promotionBuild);
  assert(!proving || groups.every(name => proof.has(name)), 'the promotion proof runs in a lane of its own');
  const ceiling = Math.max(groupSecondsMax, ...groups.map(name => extendedBuilds.get(name) ?? 0));
  const seconds = explicit ?? (proving ? promotionBuildSeconds : laneSeconds);
  assert(Number.isInteger(seconds) && seconds > 0 && seconds <= ceiling,
    'only the product and AOT promotion builds have extended budgets');
  return seconds;
}

export function groupBudget(name, lane) {
  return Math.min(lane, extendedBuilds.get(name) ?? groupSecondsMax);
}

export function admittedBudget(value, reservedMilliseconds) {
  const milliseconds = Number(value ?? laneSeconds) * 1000;
  assert(Number.isInteger(milliseconds) && milliseconds > reservedMilliseconds &&
    milliseconds <= groupSecondsMax * 1000, 'invalid qualification budget');
  return milliseconds;
}
