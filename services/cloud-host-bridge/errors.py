"""Closed wire error vocabulary. Never expose database diagnostics."""
class Failure(Exception):
    def __init__(self, code, status=403):
        self.code = code
        self.status = status
        super().__init__(code)

def unavailable():
    """Retryable 503: the database tier could not serve this call in time."""
    failure = Failure('authority_unavailable', 503)
    failure.retryable = True
    return failure

def notice_refusal(exc):
    # runtime_host_denied maps to host_denied. Revocation affects every sibling.
    if exc.status == 503 or exc.code in ('host_untrusted', 'host_denied'):
        raise exc from None
    return {'ok': False, 'error': {'kind': 'refused', 'code': exc.code, 'retryable': False}}

REFUSALS = {
    **{code: (code, 403) for code in ('brain_client_revoked', 'brain_binding_changed')},
    **{code: (code, 409) for code in ('restriction_epoch_mismatch', 'manifest_stale', 'context_reset_pending',
                                     'file_not_current', 'brain_reset_mismatch', 'brain_not_ready')},
    'video_consent_required': ('video_consent_required', 403),
    'media_protected_refused': ('media_protected_refused', 403),
    **{code:(code,status) for code,status in {
        'subscription_revoked':409, 'subscription_connection_changed':409,
        'subscription_request_too_large':413, 'subscription_response_too_large':502,
        'subscription_relay_offline':503, 'subscription_relay_unavailable':503,
        'subscription_relay_expired':503, 'subscription_relay_failed':503,
    }.items()},
    'runtime_host_denied': ('host_denied', 403),
    'runtime_credential_denied': ('credential_denied', 403),
    'runtime_binding_invalid': ('binding_denied', 403),
    'runtime_invalid': ('invalid_request', 400),
    'runtime_fenced': ('runtime_stale', 403),
    'runtime_superseded': ('runtime_stale', 403),
    'runtime_unregistered': ('binding_denied', 403),
    **{code: (code, 403) for code in ('runtime_stale', 'runtime_ineligible', 'matrix_denied')},
    **{code: (code, 409) for code in ('runtime_busy', 'runtime_not_drained', 'runtime_not_fenced',
       'runtime_move_expired', 'runtime_manifest_invalid', 'runtime_manifest_incomplete', 'runtime_manifest_stale',
       'idempotency_conflict', 'attempt_expired')},
}

def sql_failure(state, message, *, media_selection=False, native_mac=False):
    if state == '40001':
        return Failure('authority_unavailable', 503)
    code = message.split(':', 1)[0]
    if media_selection and code == 'google_route_unavailable':
        return Failure(code, 403)
    if native_mac and code in ('matrix_invalid', 'matrix_conflict'):
        return Failure('invalid_request' if code == 'matrix_invalid' else 'key_conflict', 400 if code == 'matrix_invalid' else 409)
    mapped = REFUSALS.get(code)
    if not mapped and state is None:  # libpq transport failures, including native wait timeouts
        return unavailable()
    return Failure(*mapped) if mapped else Failure('authority_unavailable', 503)
