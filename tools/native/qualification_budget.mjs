import assert from 'node:assert/strict';

export const laneSeconds = 600;
export const groupSecondsMax = 900;
export const promotionBuild = 'promotion-tests';
export const promotionBuildSeconds = 5400;

export function laneBudget(groups, explicit) {
  const promotes = groups.includes(promotionBuild);
  const seconds = explicit ?? (promotes ? promotionBuildSeconds : laneSeconds);
  assert(Number.isInteger(seconds) && seconds > 0 &&
    seconds <= (promotes ? promotionBuildSeconds : groupSecondsMax),
  'only the AOT promotion build has an extended budget');
  return seconds;
}

export function groupBudget(name, lane) {
  return name === promotionBuild ? lane : Math.min(lane, groupSecondsMax);
}

export function admittedBudget(value, reservedMilliseconds) {
  const milliseconds = Number(value ?? laneSeconds) * 1000;
  assert(Number.isInteger(milliseconds) && milliseconds > reservedMilliseconds &&
    milliseconds <= groupSecondsMax * 1000, 'invalid qualification budget');
  return milliseconds;
}
