"""Platform service entrypoint. Enrollment config and DSN are platform-only."""
import json
import logging
import os
import re
from pathlib import Path
from app import Bridge, create_app
from auth import Enrollment, canonical_uuid
from rpc import SQLRPC

def application():
    config = json.loads(Path(os.environ['ATUM_HOST_BRIDGE_CONFIG']).read_text())
    if 'company_s2_enabled' in config and type(config['company_s2_enabled']) is not bool:
        raise ValueError('company_s2_enabled must be a boolean')
    # Bounded database session reuse defaults on; explicit false rolls back to
    # one login per call. The mode is chosen here only and never changes at runtime.
    sql_session_pool = config.get('sql_session_pool', True)
    if type(sql_session_pool) is not bool:
        raise ValueError('sql_session_pool must be a boolean')
    enrollments = []
    for entry in config.get('enrollments', []):
        enrollments.append(Enrollment(canonical_uuid(entry['computer']),
            canonical_uuid(entry['incarnation']), entry['digest'],
            frozenset(canonical_uuid(owner) for owner in entry.get('owners', []))))
    # Missing shell_digest keeps Shell control routes unavailable. A legacy
    # supervisor_control key is ignored so live SSM configs continue to boot.
    shell_digest = config.get('shell_digest')
    if shell_digest is not None:
        if not isinstance(shell_digest, str) or not re.fullmatch('[a-f0-9]{64}', shell_digest):
            raise ValueError('invalid shell configuration')
    from token_pull import ShellTokenReader
    token_read=ShellTokenReader(config['shell_token']) if 'shell_token' in config else None
    opencode_read=ShellTokenReader(config['shell_opencode_mint']) if 'shell_opencode_mint' in config else None
    openrouter_free_read = (
        ShellTokenReader(config['shell_openrouter_free_mint'])
        if 'shell_openrouter_free_mint' in config else None
    )
    model_read=ShellTokenReader(config['model_key']) if 'model_key' in config else None
    from google_route import GoogleRoute
    google_route = GoogleRoute(config['google_route']) if 'google_route' in config else None
    from chatgpt_relay import ControllerRelay
    relay = ControllerRelay(config['chatgpt_relay']) if 'chatgpt_relay' in config else None
    guest_read = None
    if 'guest' in config:
        try:
            guest_read = ShellTokenReader(config['guest'])
        except Exception:
            logging.getLogger(__name__).warning('optional_guest_setup_unavailable')
    bridge = Bridge(SQLRPC(os.environ['DATABASE_URL'], session_pool=sql_session_pool), enrollments,
        shell_digest=shell_digest, chatgpt_relay=relay, token_read=token_read, opencode_read=opencode_read, openrouter_free_read=openrouter_free_read, model_read=model_read, dynamic=True, google_route=google_route,
        guest_read=guest_read,
        company_s2_enabled=config.get('company_s2_enabled'),
        company_turn_read=ShellTokenReader(config['shell_company_turn']) if 'shell_company_turn' in config else None,
        company_health_read=ShellTokenReader(config['shell_company_health']) if 'shell_company_health' in config else None,
        matrix_read=ShellTokenReader(config['shell_matrix_token']) if 'shell_matrix_token' in config else None,drain_timeout_seconds=config.get('drain_timeout_seconds',900))
    if bridge.company_s2_enabled and (bridge.company_turn_read is None or bridge.company_health_read is None):
        raise ValueError('company_s2_enabled requires shell_company_turn and shell_company_health')
    return create_app(bridge)


if __name__ == '__main__':
    import uvicorn
    logging.basicConfig(level=logging.INFO)
    uvicorn.run(application(), host='0.0.0.0', port=8080, access_log=False)
