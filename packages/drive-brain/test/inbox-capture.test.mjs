import assert from 'node:assert/strict';
import { mkdir, mkdtemp, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import {
  DriveBrain,
  documents,
  driveLink,
  extractSourceCitationPath,
  parseYamlFrontmatter,
} from '../src/index.mjs';

const DRIVE_BASE = 'https://drive.example/dav/spaces/fixture';

const VOICE_CAPTURE_INBOX_FIXTURE = [
  '---',
  'type: voice-capture',
  'capture_id: 0b5e2c1a-1234-4567-89ab-cdef01234567',
  'captured_at: 2026-12-01T14:32:05+07:00',
  'source: atum-iphone',
  'trigger: control',
  'duration_s: 412',
  'route: inbox',
  'jev_hint: "@raymond:atumplatform.com"',
  'matrix: "https://matrix.to/#/!roomid/$eventid"',
  '---',
  '# Book dentist for Thursday morning',
  '',
  'Raymond, book the dentist for Thursday morning and remind me to bring the insurance card.',
  '',
].join('\n');

const VOICE_CAPTURE_UNTRANSCRIBED_FIXTURE = [
  '---',
  'type: voice-capture',
  'capture_id: 2c4e6a80-1234-4567-89ab-cdef01234567',
  'captured_at: 2026-12-01T15:05:10+07:00',
  'source: atum-iphone',
  'trigger: control',
  'duration_s: 18',
  'route: inbox_untranscribed',
  'matrix: "https://matrix.to/#/!roomid/$eventid2"',
  '---',
  '# Voice note',
  '',
  '_(No transcript. The recording is in your Voice capture chat.)_',
  '',
].join('\n');

const VOICE_CAPTURE_CANCELLED_VI_FIXTURE = [
  '---',
  'type: voice-capture',
  'capture_id: 7a8b9c0d-1234-4567-89ab-cdef01234567',
  'captured_at: 2026-12-01T16:12:00+07:00',
  'source: atum-iphone',
  'trigger: control',
  'duration_s: 29',
  'route: inbox',
  'cancelled_command: "@raymond:atumplatform.com"',
  'matrix: "https://matrix.to/#/!roomid/$eventid3"',
  '---',
  '# Lưu ý & kế hoạch',
  '',
  'Lưu ý & kế hoạch cho cuộc họp sáng mai.',
  '',
].join('\n');

test('drive-brain selects action-button-voice §2.8 Brain/0. Inbox voice-capture fixtures cleanly', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-inbox-capture-')));
  try {
    const brainRoot = join(root, 'Drive/Brain');
    const inboxDir = join(brainRoot, '0. Inbox');
    await mkdir(inboxDir, { recursive: true });

    const primaryName = '2026-12-01 1432 Voice – Book dentist [0b5e2c].md';
    const collisionName = '2026-12-01 1432 Voice – Book dentist [0b5e2c] (2).md';
    const untranscribedName = '2026-12-01 1505 Voice – Voice note [2c4e6a].md';
    const viAmpName = '2026-12-01 1612 Voice – Lưu ý & kế hoạch [7a8b9c].md';

    await writeFile(join(inboxDir, primaryName), VOICE_CAPTURE_INBOX_FIXTURE, 'utf8');
    await writeFile(join(inboxDir, collisionName), VOICE_CAPTURE_INBOX_FIXTURE, 'utf8');
    await writeFile(join(inboxDir, untranscribedName), VOICE_CAPTURE_UNTRANSCRIBED_FIXTURE, 'utf8');
    await writeFile(join(inboxDir, viAmpName), VOICE_CAPTURE_CANCELLED_VI_FIXTURE, 'utf8');
    // Confirm draft-suffixed files are excluded while real captures pass.
    await writeFile(join(inboxDir, 'ignored.draft.md'), '# Draft', 'utf8');

    const rows = await documents(brainRoot, DRIVE_BASE);
    assert.equal(rows.length, 4);

    const primaryPath = `Brain/0. Inbox/${primaryName}`;
    const primary = rows.find(row => row.path === primaryPath);
    assert.ok(primary, 'primary Brain/0. Inbox voice-capture note must be selected');
    assert.equal(primary.file, primaryPath);
    assert.equal(primary.status, 'current');
    assert.equal(extractSourceCitationPath(primary.content), primaryPath);
    assert.doesNotMatch(primary.content, /^draft:/m, 'voice-capture frontmatter must not contain a draft: key');

    const fm = parseYamlFrontmatter(primary.content);
    assert.equal(fm.hasFrontmatter, true, 'projected document preserves YAML frontmatter at byte 0');
    assert.deepEqual(fm.strippedKeys, []);
    assert.match(fm.sanitizedFrontmatter, /type: voice-capture/);
    assert.match(fm.sanitizedFrontmatter, /capture_id: 0b5e2c1a-1234-4567-89ab-cdef01234567/);
    assert.match(primary.content, /Status: current/);
    assert.match(primary.content, /Raymond, book the dentist for Thursday morning/);
    assert.ok(
      primary.content.includes(`Source: [${primaryPath.replace(/[\[\]\\]/g, '\\$&')}](${driveLink(DRIVE_BASE, primaryPath)})`),
      'citation must escape [id6] brackets in label and encode path in URL',
    );

    const collisionPath = `Brain/0. Inbox/${collisionName}`;
    const collision = rows.find(row => row.path === collisionPath);
    assert.ok(collision, 'collision (2).md capture note must also be selected');
    assert.notEqual(collision.file, primary.file, 'distinct paths must project to distinct staged paths');
    assert.notEqual(collision.slug, primary.slug, 'distinct paths must project to distinct slugs');

    const untranscribed = rows.find(row => row.path === `Brain/0. Inbox/${untranscribedName}`);
    assert.ok(untranscribed, 'inbox_untranscribed fixture must be selected');
    assert.match(untranscribed.content, /_\(No transcript\. The recording is in your Voice capture chat\.\)_/);

    const viAmpPath = `Brain/0. Inbox/${viAmpName}`;
    const viAmp = rows.find(row => row.path === viAmpPath);
    assert.ok(viAmp, 'Vietnamese and & fixture must be selected');
    assert.ok(viAmp.content.includes(driveLink(DRIVE_BASE, viAmpPath)));
    assert.match(viAmp.content, /cancelled_command: "@raymond:atumplatform\.com"/);

    // Verify DriveBrain.snapshot() scans the exact same 4 entries with a deterministic digest.
    const brain = new DriveBrain({
      root: join(root, 'private-index'),
      brain: brainRoot,
      driveBase: DRIVE_BASE,
      binary: '/nonexistent/gbrain',
    });
    const snap = await brain.snapshot();
    assert.equal(snap.complete, true);
    assert.deepEqual(snap.entries.map(entry => entry.source), rows.map(row => row.path));
    assert.match(snap.digest, /^[0-9a-f]{64}$/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test('drive-brain multi-root selection accepts clean 3-folder Inbox/Voice notes and Brain/0. Inbox fixtures with no draft: key', async () => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-clean-inbox-capture-')));
  try {
    const brainRoot = join(root, 'Drive/Brain');
    const inboxRoot = join(root, 'Drive/Inbox');
    await mkdir(join(brainRoot, '0. Inbox'), { recursive: true });
    await mkdir(join(inboxRoot, 'Voice notes'), { recursive: true });

    const filename = '2026-12-01 1432 Voice – Book dentist [0b5e2c].md';
    await writeFile(join(brainRoot, '0. Inbox', filename), VOICE_CAPTURE_INBOX_FIXTURE, 'utf8');
    await writeFile(join(inboxRoot, 'Voice notes', filename), VOICE_CAPTURE_INBOX_FIXTURE, 'utf8');

    const rows = await documents([
      { name: 'Brain', path: brainRoot },
      { name: 'Inbox', path: inboxRoot },
    ], DRIVE_BASE);
    assert.equal(rows.length, 2);

    const legacyPath = `Brain/0. Inbox/${filename}`;
    const cleanInboxPath = `Inbox/Voice notes/${filename}`;
    const legacy = rows.find(row => row.path === legacyPath);
    const clean = rows.find(row => row.path === cleanInboxPath);
    assert.ok(legacy, 'Brain/0. Inbox fixture selected under Brain root');
    assert.ok(clean, 'Inbox/Voice notes fixture selected under Inbox root');
    assert.equal(clean.root, 'Inbox');
    assert.equal(clean.file, cleanInboxPath);
    assert.equal(clean.status, 'current');
    assert.equal(extractSourceCitationPath(clean.content), cleanInboxPath);
    assert.doesNotMatch(clean.content, /^draft:/m, 'voice-capture fixture must carry no draft: key');
    assert.equal(parseYamlFrontmatter(clean.content).hasFrontmatter, true);
    assert.match(clean.content, /type: voice-capture/);
    assert.match(clean.content, /capture_id: 0b5e2c1a-1234-4567-89ab-cdef01234567/);
    assert.ok(clean.content.includes(driveLink(DRIVE_BASE, cleanInboxPath)));
    assert.match(clean.content, /\\\[0b5e2c\\\]/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});
