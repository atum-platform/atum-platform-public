"""Unit tests for attention_mail."""
from datetime import UTC, datetime, timedelta
import unittest

from attention_mail import collect_mail

T0 = datetime(2026, 12, 24, 10, 0, tzinfo=UTC)
AFTER = int((T0 - timedelta(minutes=60)).timestamp())
BEFORE = lambda h: int((T0 + timedelta(hours=h)).timestamp())
THREADS = lambda n, p='t': [{'sourceId': 'google:gmail', 'threadId': f'{p}-{i}'} for i in range(n)]
NEXT = lambda tok, src='google:gmail': [{'sourceId': src, 'pageToken': tok}]


class AttentionMailTests(unittest.TestCase):
    def test_windows_and_multipage(self):
        cases = [
            ('short_15m', timedelta(minutes=15), [{'threads': THREADS(2)}], [f'after:{AFTER}'], True, (T0 + timedelta(minutes=15)).isoformat(), 2),
            ('exact_12h', timedelta(hours=12), [{'threads': []}], [f'after:{AFTER}'], True, (T0 + timedelta(hours=12)).isoformat(), 0),
            ('behind_2pages', timedelta(hours=12, seconds=1), [{'threads': THREADS(25, 'a'), 'nextPages': NEXT('p2')}, {'threads': THREADS(8, 'b')}],
             [f'after:{AFTER} before:{BEFORE(12)}'] * 2, False, (T0 + timedelta(hours=12)).isoformat(), 33),
            ('empty_nextpages', timedelta(minutes=15), [{'threads': THREADS(1), 'nextPages': []}], [f'after:{AFTER}'], True, (T0 + timedelta(minutes=15)).isoformat(), 1),
        ]
        for label, lag, pages, queries, exp_known, exp_cursor, exp_count in cases:
            with self.subTest(label):
                seen, it = [], iter(pages)
                rows, known, cursor = collect_mail(lambda req: (seen.append(dict(req)), next(it))[1], T0, T0 + lag)
                self.assertEqual(([r['query'] for r in seen], known, cursor, len(rows)), (queries, exp_known, exp_cursor, exp_count))
                if label == 'behind_2pages':
                    self.assertEqual(seen[1], {'action': 'search_mail', 'query': queries[0], 'sourceId': 'google:gmail', 'pageToken': 'p2'})

    def test_full_final_subwindow_and_cap(self):
        cases = [
            ('short_full25', timedelta(minutes=15), [{'threads': THREADS(25)}], 1, False, None, 25),
            ('shrink_6h', timedelta(hours=48), [{'threads': THREADS(25, 'a')}, {'threads': THREADS(12, 'b')}], 2, False, (T0 + timedelta(hours=6)).isoformat(), 12),
            ('shrink_3h', timedelta(hours=48), [{'threads': THREADS(25, 'a'), 'nextPages': NEXT('p2')}, {'threads': THREADS(25, 'b')},
             {'threads': THREADS(25, 'c')}, {'threads': THREADS(9, 'd')}], 4, False, (T0 + timedelta(hours=3)).isoformat(), 9),
            ('always_full25', timedelta(hours=48), [{'threads': THREADS(25)}] * 4, 4, False, None, 25),
            ('budget_8', timedelta(hours=48), [{'threads': THREADS(25, f'p{i}'), 'nextPages': NEXT(f't{i}')} for i in range(9)], 8, False, None, 200),
            ('cap_7_plus_1', timedelta(hours=48), [{'threads': THREADS(25, f'p{i}'), 'nextPages': NEXT(f't{i}')} for i in range(6)]
             + [{'threads': THREADS(25, 'p6')}, {'threads': THREADS(25, 's0'), 'nextPages': NEXT('s1')}], 8, False, None, 175),
            ('page8_24_ok', timedelta(hours=48), [{'threads': THREADS(25, f'p{i}'), 'nextPages': NEXT(f't{i}')} for i in range(7)] + [{'threads': THREADS(24, 'x')}],
             8, False, (T0 + timedelta(hours=12)).isoformat(), 199),
            ('truncated', timedelta(hours=48), [{'threads': THREADS(3), 'truncated': True}], 1, False, None, 3),
            ('partial', timedelta(hours=48), [{'threads': THREADS(3), 'partial': True}], 1, False, None, 3),
        ]
        for label, lag, pages, exp_calls, exp_known, exp_cursor, exp_count in cases:
            with self.subTest(label):
                seen, it = [], iter(pages)
                rows, known, cursor = collect_mail(lambda req: (seen.append(dict(req)), next(it))[1], T0, T0 + lag)
                self.assertEqual((len(seen), known, cursor, len(rows)), (exp_calls, exp_known, exp_cursor, exp_count))
                if label == 'shrink_6h':
                    self.assertEqual([r['query'] for r in seen], [f'after:{AFTER} before:{BEFORE(12)}', f'after:{AFTER} before:{BEFORE(6)}'])

    def test_malformed_rejected(self):
        bad = [
            {'threads': [{}]}, {'threads': [{'error': 'denied'}]}, {'threads': [], 'isError': True},
            {'threads': THREADS(26)}, {'threads': [{'sourceId': 'google:gmail', 'threadId': ' '}]},
            {'threads': [{'sourceId': 'other', 'threadId': 't'}]}, {'threads': [], 'nextPages': NEXT('p1', 'other')},
            None, [], '', {}, {'error': 'rate_limited', 'threads': []}, {'threads': None}, {'threads': ''}, {'threads': {}}, {'threads': [None]},
            {'threads': [], 'nextPages': None}, {'threads': [], 'nextPages': 'tok'}, {'threads': [], 'nextPages': {'sourceId': 'google:gmail', 'pageToken': 't'}},
            {'threads': [], 'nextPages': [None]}, {'threads': [], 'nextPages': [{}]}, {'threads': [], 'nextPages': [{'sourceId': 'google:gmail'}]},
            {'threads': [], 'nextPages': [{'pageToken': 't'}]}, {'threads': [], 'nextPages': [{'sourceId': '', 'pageToken': 't'}]},
            {'threads': [], 'nextPages': [{'sourceId': 'google:gmail', 'pageToken': '  '}]}, {'threads': [], 'nextPages': [{'sourceId': 'google:gmail', 'pageToken': 'a\nb'}]},
            {'threads': [], 'nextPages': [{'sourceId': 'google:gmail', 'pageToken': 't', 'query': 'all'}]}, {'threads': [], 'nextPages': NEXT('t1') + NEXT('t2', 'google:other')},
            {'threads': [], 'next': 't'}, {'threads': [], 'nextPageToken': 't'}, {'threads': [], 'truncated': 'false'}, {'threads': [], 'partial': 1},
        ]
        for payload in bad:
            with self.subTest(payload=payload), self.assertRaises(ValueError):
                collect_mail(lambda _req, p=payload: p, T0, T0 + timedelta(hours=48))
        for pages in ([{'threads': [], 'nextPages': NEXT('dup')}] * 2,
                      [{'threads': [], 'nextPages': NEXT('p1', 'google:gmail')}, {'threads': [], 'nextPages': NEXT('p2', 'google:other')}]):
            with self.subTest(pages=pages), self.assertRaises(ValueError):
                it = iter(pages)
                collect_mail(lambda _req: next(it), T0, T0 + timedelta(hours=48))
        with self.assertRaises(ValueError):
            collect_mail(lambda _req: {'threads': []}, T0.replace(tzinfo=None), T0)
        with self.assertRaises(ValueError):
            collect_mail(lambda _req: {'threads': []}, T0 + timedelta(hours=1), T0)

    def test_cursor_matches_whole_second_query_boundary(self):
        rows, known, cursor = collect_mail(lambda req: {'threads': []}, T0.replace(microsecond=987654), T0 + timedelta(days=1))
        self.assertEqual((rows, known, cursor), ([], False, (T0 + timedelta(hours=12)).isoformat()))

    def test_stalled_retry_can_resolve_exactly_full_oldest_hour(self):
        pages = iter([{'threads': THREADS(25)}, {'threads': THREADS(25), 'nextPages': NEXT('p2')},
                      {'threads': THREADS(1, 'older')}])
        rows, known, cursor = collect_mail(lambda req: next(pages), T0, T0 + timedelta(days=1), retry_stalled=True)
        self.assertEqual((len(rows), known, cursor), (26, False, (T0 + timedelta(hours=3)).isoformat()))


if __name__ == '__main__':
    unittest.main()
