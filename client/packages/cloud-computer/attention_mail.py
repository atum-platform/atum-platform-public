"""Bounded incremental Gmail search pagination helper."""
from datetime import timedelta

PAGE_LIMIT = 8
PAGE_SIZE = 25
SOURCE = 'google:gmail'
OVERLAP = timedelta(minutes=60)
SEGMENTS = (timedelta(hours=12), timedelta(hours=6), timedelta(hours=3), timedelta(hours=1))


def _valid_token_str(value, max_len):
    return (isinstance(value, str) and 1 <= len(value) <= max_len
            and bool(value.strip()) and all(ord(c) >= 0x20 and ord(c) != 0x7F for c in value))


def _next_page(value, seen_tokens):
    nexts = value.get('nextPages', [])
    if not isinstance(nexts, list) or len(nexts) > 1:
        raise ValueError('mail_pagination_invalid')
    if not nexts:
        return None
    entry = nexts[0]
    if not isinstance(entry, dict) or set(entry) != {'sourceId', 'pageToken'}:
        raise ValueError('mail_pagination_invalid')
    source_id, page_token = entry['sourceId'], entry['pageToken']
    if source_id != SOURCE or not _valid_token_str(page_token, 512):
        raise ValueError('mail_pagination_invalid')
    if page_token in seen_tokens:
        raise ValueError('mail_pagination_loop')
    seen_tokens.add(page_token)
    return {'sourceId': source_id, 'pageToken': page_token}


def _read_window(fetch, query, max_calls):
    rows, token, seen_tokens = [], None, set()
    incomplete, calls = False, 0
    while calls < max_calls:
        request = {'action': 'search_mail', 'query': query}
        if token is not None:
            request.update(token)
        value = fetch(request)
        calls += 1
        if not isinstance(value, dict) or value.keys() - {'threads', 'nextPages', 'partial', 'truncated'}:
            raise ValueError('mail_response_invalid')
        for flag in ('truncated', 'partial'):
            if flag in value and not isinstance(value[flag], bool):
                raise ValueError('mail_response_invalid')
        part = value.get('threads')
        if not isinstance(part, list) or len(part) > PAGE_SIZE:
            raise ValueError('mail_threads_invalid')
        for row in part:
            if (not isinstance(row, dict) or 'error' in row or row.get('sourceId') != SOURCE
                    or not _valid_token_str(row.get('threadId'), 200)):
                raise ValueError('mail_thread_invalid')
        rows.extend(part)
        if value.get('truncated') is True or value.get('partial') is True:
            incomplete = True
        token = _next_page(value, seen_tokens)
        if token is None:
            if incomplete:
                return rows, 'incomplete', calls
            return rows, ('complete' if len(part) < PAGE_SIZE else 'full_final'), calls
    return rows, 'budget', calls


def collect_mail(fetch, cursor_dt, now, *, retry_stalled=False):
    """Read mail incrementally from cursor_dt toward now within PAGE_LIMIT total calls."""
    if cursor_dt.tzinfo is None or now.tzinfo is None:
        raise ValueError('timezone_required')
    if cursor_dt > now:
        raise ValueError('mail_cursor_in_future')
    after_epoch = int((cursor_dt - OVERLAP).timestamp())
    if cursor_dt + SEGMENTS[0] >= now:
        rows, status, _ = _read_window(fetch, f'after:{after_epoch}', PAGE_LIMIT)
        return (rows, True, now.isoformat()) if status == 'complete' else (rows, False, None)
    remaining, first_rows = PAGE_LIMIT, None
    # A dense window can consume all eight calls before we get to shrink it.
    # Start small next tick. An ambiguous full final page at exactly one
    # hour can still be resolved by a complete wider query from the same start.
    for span in (reversed(SEGMENTS) if retry_stalled else SEGMENTS):
        if remaining <= 0:
            break
        segment_end = (cursor_dt + span).replace(microsecond=0)
        rows, status, used = _read_window(fetch, f'after:{after_epoch} before:{int(segment_end.timestamp())}', remaining)
        remaining -= used
        if first_rows is None:
            first_rows = rows
        if status == 'complete':
            return rows, False, segment_end.isoformat()
        if status != 'full_final':
            break
    return first_rows or [], False, None
