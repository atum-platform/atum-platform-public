const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export function actionOwnerUserIds(source = process.env.ATUM_ACTION_OWNER_USER_IDS) {
  return [...new Set((source ?? "")
    .split(",")
    .map((value) => value.trim().toLowerCase())
    .filter((value) => UUID_PATTERN.test(value)))];
}

export function isActionOwner(userId: string, source = process.env.ATUM_ACTION_OWNER_USER_IDS) {
  return actionOwnerUserIds(source).includes(userId.toLowerCase());
}
