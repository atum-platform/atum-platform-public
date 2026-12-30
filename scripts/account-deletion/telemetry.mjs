import { arr, pages, part } from './http.mjs';
import { Pending, requireFact, uuid } from './operator.mjs';

async function posthogPersons(client, path, distinctId) {
  return pages(`${path}/?${new URLSearchParams({ distinct_id: distinctId })}`, async cursor => {
    const url = new URL(cursor, 'https://posthog.invalid');
    requireFact(url.pathname === `${path}/` && url.searchParams.getAll('distinct_id').length === 1 &&
      url.searchParams.get('distinct_id') === distinctId, 'posthog_page_mismatch');
    const { data } = await client(cursor);
    return { items: data.results, next: data.next };
  });
}

async function erasePostHog(client, scope, saved, save) {
  for (const target of arr(scope)) {
    const { projectId, distinctIds, captureAbsent } = target;
    requireFact(/^[1-9][0-9]*$/u.test(projectId) && (arr(distinctIds).length > 0 || captureAbsent === true), 'posthog_scope_unverified');
    const path = `/api/projects/${part(String(projectId))}/persons`;
    const lookup = async () => {
      const people = new Set();
      for (const id of distinctIds) {
        requireFact(typeof id === 'string' && id.length > 0, 'posthog_distinct_id_unverified');
        for (const person of await posthogPersons(client, path, id)) {
          requireFact(uuid.test(person.id) && arr(person.distinct_ids).includes(id), 'posthog_person_scope_mismatch');
          people.add(person.id);
        }
      }
      return [...people];
    };
    const people = await lookup();
    requireFact(people.length > 0 || saved[projectId]?.length || captureAbsent === true, 'posthog_person_or_events_unverified');
    const known = [...new Set([...(saved[projectId] ?? []), ...people])];
    if (known.length !== saved[projectId]?.length) {
      saved[projectId] = known;
      save();
    }
    for (const id of arr(saved[projectId])) {
      requireFact(uuid.test(id), 'posthog_person_scope_mismatch');
      const personPath = `${path}/${part(id)}/`;
      const remaining = await client(personPath, { accept: [200, 404] });
      if (remaining.status === 200) {
        requireFact(remaining.data.id === id && arr(remaining.data.distinct_ids).some(id => distinctIds.includes(id)),
          'posthog_person_scope_mismatch');
        await client(`${personPath}?delete_events=true&delete_recordings=true`, { method: 'DELETE', accept: [202, 404], json: false });
      }
      const status = await client(`${path}/deletion_status?${new URLSearchParams({ person_uuid: id })}`);
      const jobs = arr(status.data.results);
      requireFact(status.data.next == null && jobs.every(job => job.person_uuid === id), 'posthog_deletion_status_unverified');
      if (!jobs.length || jobs.some(job => job.status !== 'completed' || !Number.isFinite(Date.parse(job.delete_verified_at)))) {
        throw new Pending('posthog_erasure_pending');
      }
    }
    if ((await lookup()).length) throw new Pending('posthog_person_remaining');
  }
}

async function eraseSentry(client, scope) {
  for (const { organization, projectId, userId } of arr(scope)) {
    requireFact(typeof userId === 'string' && /^[A-Za-z0-9_:@.-]{1,200}$/u.test(userId) && /^[0-9]+$/u.test(projectId),
      'sentry_scope_unverified');
    const path = `/api/0/organizations/${part(organization)}/replays/`;
    const query = new URLSearchParams({ query: `user.id:"${userId}"`, project: String(projectId), statsPeriod: '90d' });
    for (const field of ['id', 'project_id', 'user']) query.append('field', field);
    const scan = () => pages(`${path}?${query}`, async cursor => {
      const url = new URL(cursor, 'https://sentry.invalid');
      requireFact(url.pathname === path && [...new Set(query.keys())].every(key =>
        JSON.stringify(url.searchParams.getAll(key)) === JSON.stringify(query.getAll(key))), 'sentry_page_mismatch');
      const { data, headers } = await client(cursor);
      const results = arr(data.data);
      const nextLink = (headers.get('link') ?? '').split(/,(?=\s*<)/u).find(entry => /rel="next"/u.test(entry));
      const next = nextLink && /results="true"/u.test(nextLink) ? /^\s*<([^>]+)>/u.exec(nextLink)?.[1] : null;
      requireFact(!nextLink || !/results="true"/u.test(nextLink) || next, 'sentry_pagination_unverified');
      return { items: results, next };
    });
    for (const replay of await scan()) {
      requireFact(String(replay.project_id) === String(projectId) && replay.user?.id === userId && /^[a-f0-9]{32}$/u.test(replay.id),
        'sentry_replay_scope_mismatch');
      const response = await client(`/api/0/projects/${part(organization)}/${part(String(projectId))}/replays/${part(replay.id)}/`,
        { method: 'DELETE', accept: [204, 404], json: false });
      requireFact([204, 404].includes(response.status), 'sentry_replay_delete_unverified');
    }
    if ((await scan()).length) throw new Pending('sentry_replay_remaining');
  }
}

export function telemetryEffect({ posthog, sentry }) {
  return async ({ scope, saved, save }) => {
    requireFact(scope.ingressFenced === true && scope.retentionPolicy === 'account_deletion_2026_11' &&
      scope.inventoryComplete === true, 'telemetry_scope_unverified');
    saved.posthog ??= {};
    await erasePostHog(posthog, scope.posthog, saved.posthog, save);
    await eraseSentry(sentry, scope.sentry);
    return true;
  };
}
