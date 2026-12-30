"""Concrete composition behind the root-owned /etc/atum-host/ports.py.

Every port is a thin adapter over code that already exists (host_ports.py and the
modules it names). A port whose required enrollment input is absent raises PortNotWired
when used, so the supervisor refuses to start instead of running with a guessed
substitute. `status` lists what is missing and what is wired with a narrower behaviour.
"""
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
from uuid import UUID
from urllib.parse import urlsplit

from attention_host import (
    AttentionToken,
    discover_isolated_agent_roots,
    enrolled_owners,
    pin_selection,
    render as render_attention,
    with_agent_roots,
)

PORTS = ('accounts', 'alerts', 'authority', 'budget', 'cancel', 'clock', 'configure_profile', 'diagnostics',
         'host', 'install', 'matrix_env', 'model_env', 'native_mac', 'payment_authority_commit',
         'payment_authority_state', 'periodic', 'probes', 'resolve_account', 'retries', 'seed_profile',
         'wake')
# Wired, but deliberately narrower than the supervisor's full contract. Reasons are facts, not hopes.
LIMITED = {
    'drive': 'shared /drive folder unavailable pending scoped owner WebDAV token and host sync activation',
    'sleep': 'disabled for activation; optional gateway.sleep_wake policy may be absent',
    'probes': 'sleep disabled: no native admission exclusion, idle sample, cron projection or G14 operation count exists',
    'periodic': 'none: wake hints only matter while sleeping, which probes keep off',
    'diagnostics': 'native HEALTHCHECK readiness only (process_healthy, paused, wedge, alert); no sleep sample',
    'cancel': 'revokes the G14 lifetime of the matching container; G14 owner-Stop receipts stay on the Shell path',
    'alerts': 'operator record always; owner DM needs the agent token_file and DM room from activation.matrix (shared with G14)',
}


class PortNotWired(RuntimeError):
    pass


def canonical_uuid(value, code='invalid_uuid'):
    if not isinstance(value, str) or str(UUID(value)) != value:
        raise ValueError(code)
    return value


def absolute(value, code):
    if not isinstance(value, str) or not Path(value).is_absolute() or '..' in Path(value).parts:
        raise ValueError(code)
    return Path(value)


def agent_tool_ingress(tunnel):
    """Render Cloudflare's remote configuration from the same ports Docker publishes."""
    if tunnel is None:
        return {'ingress': [{'service': 'http_status:404'}]}
    hostname, agents = tunnel['hostname'], tunnel['agents']
    if (set(tunnel) != {'hostname', 'agents'} or
            not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atumplatform\.com', hostname) or
            not isinstance(agents, dict) or not agents or
            any(type(port) is not int or not 19000 <= port <= 19999 for port in agents.values()) or
            len(set(agents.values())) != len(agents)):
        raise ValueError('invalid_agent_tool_tunnel')
    return {'ingress': [
        {'hostname': hostname, 'path': f'^/a/{canonical_uuid(agent)}/mcp$', 'service': f'http://127.0.0.1:{port}'}
        for agent, port in sorted(agents.items())
    ] + [{'service': 'http_status:404'}]}


def load(path_or_config):
    """Validate the one non-secret deployment file; returns (config, activation)."""
    config = path_or_config if isinstance(path_or_config, dict) else json.loads(Path(path_or_config).read_text())
    computer, incarnation = canonical_uuid(config['computer']), canonical_uuid(config['incarnation'])
    act = config['activation']
    url = urlsplit(act['bridge_url'])
    if (url.scheme != 'https' and not (url.scheme == 'http' and url.hostname in {'127.0.0.1', '::1', 'localhost'})
            or not url.hostname or url.username or url.password or url.path not in ('', '/') or url.query or url.fragment):
        raise ValueError('bridge_https_required')
    shell = act.get('shell')
    if shell is not None:
        origin = urlsplit(shell['origin'])
        if origin.scheme != 'https' or not origin.hostname or origin.username or origin.password or origin.path not in ('', '/') or origin.query or origin.fragment:
            raise ValueError('shell_origin_https_required')
        if shell['listen_host'] != '127.0.0.1' or type(shell['listen_port']) is not int or not 1024 <= shell['listen_port'] <= 65535:
            raise ValueError('shell_listen_invalid')
        for key in ('server_ca_file', 'server_cert_file', 'server_key_file'):
            absolute(shell[key], 'shell_tls_path_required')
        if not re.fullmatch('[a-fA-F0-9]{64}', shell['client_fingerprint']):
            raise ValueError('nginx_client_fingerprint_required')
    for key in ('host_credential_file', 'source', 'control'):
        absolute(act[key], key + '_absolute_required')
    plugin = act['plugin']
    absolute(plugin['path'], 'plugin_path_absolute_required')
    if not re.fullmatch('[a-f0-9]{40}', plugin['revision']):
        raise ValueError('plugin_revision_required')
    g14 = act['g14']
    if (not isinstance(g14['listen_host'], str) or not g14['listen_host'] or type(g14['listen_port']) is not int or
            not 1024 <= g14['listen_port'] <= 65535):
        raise ValueError('g14_listen_invalid')
    absolute(g14['workload_key_file'], 'g14_key_absolute_required')
    absolute(g14['directory'], 'g14_directory_absolute_required')
    # Native shared folder awaits platform-scoped WebDAV issuance and host sync activation.
    # Legacy g14 drive_origin/drive_enabled fields no longer enable workspace sync.
    drive = act.setdefault('drive', dict(mode='shared-folder', state='unavailable'))
    if drive not in (dict(mode='shared-folder', state='unavailable'), dict(mode='shared-folder', state='active')):
        raise ValueError('drive_platform_contract_required')

    matrix = act.get('matrix')
    if matrix is not None and not (isinstance(matrix, dict) and isinstance(matrix.get('homeserver'), str) and
                                   matrix['homeserver'].startswith('https://')):
        raise ValueError('matrix_homeserver_https_required')
    listener = act.get('model_listener')
    if listener is not None:
        endpoint = urlsplit(listener['url'])
        if (endpoint.scheme != 'http' or not endpoint.hostname or endpoint.port != listener['listen_port']
                or endpoint.path != '/v1' or endpoint.username or endpoint.password or endpoint.query or endpoint.fragment
                or not isinstance(listener['listen_host'], str) or type(listener['listen_port']) is not int
                or not 1024 <= listener['listen_port'] <= 65535):
            raise ValueError('model_listener_invalid')
    writer = act.get('account_writer')
    if writer is not None:
        absolute(writer['path'], 'account_writer_absolute_required')
        if not re.fullmatch('[a-f0-9]{64}', writer['sha256']):
            raise ValueError('account_writer_sha256_required')
    if 'backup_dir' in act:
        absolute(act['backup_dir'], 'backup_dir_absolute_required')
    g6 = act.get('g6')
    if g6 is not None and not (re.fullmatch('ghcr\\.io/berriai/litellm@sha256:[a-f0-9]{64}', g6['gateway_image']) and
                               re.fullmatch('[a-f0-9]{64}', g6['trial_key_hash'])):
        raise ValueError('g6_pins_required')
    owners = act.get('owners', {})
    dynamic = act.get('dynamic_host', False)
    if type(dynamic) is not bool:
        raise ValueError('dynamic_host_boolean_required')
    if dynamic:
        absolute(act['owner_root'], 'owner_root_absolute_required')
        if not matrix:
            raise ValueError('matrix_homeserver_https_required')
    enrolled = {o for e in config['enrollments'] for o in e['owners']}
    if not dynamic and (not owners or set(owners) != enrolled):
        raise ValueError('owners_must_match_enrollments')
    for owner, row in owners.items():
        canonical_uuid(owner)
        absolute(row['root'], 'owner_root_absolute_required')
        if not re.fullmatch('[A-Za-z0-9_.-]{1,64}', row['credential_binding']) or not row['image']:
            raise ValueError('owner_binding_invalid')
        for agent in row.get('agents', []):
            canonical_uuid(agent)
        for account in row.get('accounts', {}).values():
            sync_card = account.get('syncCardPersona', False)
            if type(sync_card) is not bool or (sync_card and not dynamic):
                raise ValueError('sync_card_persona_requires_dynamic_host')
    enrolled_owners(act, uuid=canonical_uuid)
    desktops = act.get('bot_desktop_agents', {})
    desktop_default = act.get('bot_desktop_default', False)
    if type(desktop_default) is not bool:
        raise ValueError('invalid_bot_desktop_default')
    if not isinstance(desktops, dict) or ((desktops or desktop_default) and not dynamic):
        raise ValueError('bot_desktop_requires_dynamic_host')
    for agent, owner in desktops.items():
        canonical_uuid(agent, 'invalid_bot_desktop_agent')
        canonical_uuid(owner, 'invalid_bot_desktop_owner')
    channels = act.get('company_channels', {})
    if not isinstance(channels, dict) or (channels and (not dynamic or not matrix)):
        raise ValueError('company_channels_require_dynamic_host')
    for agent, channel in channels.items():
        canonical_uuid(agent)
        if not isinstance(channel, dict) or set(channel) != {'company', 'room', 'member_user_id', 'token_file', 'model', 'model_url', 'model_key_file', 'persona_file'}:
            raise ValueError('invalid_company_channel_enrollment')
        canonical_uuid(channel['company'])
        if (not re.fullmatch(r'![^\s:,]+:[^\s,]+', channel['room'])
                or not re.fullmatch(r'@[^\s:,]+:[^\s,]+', channel['member_user_id'])
                or not re.fullmatch(r'[a-zA-Z0-9._/-]{1,128}', channel['model'])):
            raise ValueError('invalid_company_channel_enrollment')
        for field in ('token_file', 'model_key_file', 'persona_file'):
            absolute(channel[field], 'company_channel_file_required')
        endpoint = urlsplit(channel['model_url'])
        if (endpoint.scheme != 'https' or not endpoint.hostname or endpoint.username or endpoint.password
                or endpoint.query or endpoint.fragment or endpoint.path != '/v1'
                or channel['model_url'] == (listener or {}).get('url')):
            raise ValueError('company_model_origin_required')
    for entry in config['enrollments']:
        if (entry['computer'], entry['incarnation']) != (computer, incarnation):
            raise ValueError('enrollment_identity_mismatch')
    agent_tool_ingress(act.get('agent_tool_tunnel'))
    return config, act


def read_secret(path, *, uid=0):
    """Root-owned, single-link regular file, no group/other access. Value never logged."""
    path = Path(path)
    st = path.lstat()
    if (path.is_symlink() or not stat.S_ISREG(st.st_mode) or st.st_uid != uid or
            stat.S_IMODE(st.st_mode) & 0o077 or st.st_nlink != 1):
        raise ValueError('trusted_secret_file_required')
    value = path.read_text().strip()
    if not value or any(c.isspace() for c in value):
        raise ValueError('secret_file_empty_or_multiline')
    return value


def build_ports(config_or_path, *, uid=0, clock=time.time, runner=None, spawn=subprocess.run):
    """Return the module attributes host_enrollment.supervisor() reads from ports.py."""
    config, act = load(config_or_path)
    computer, incarnation = config['computer'], config['incarnation']
    control, source = Path(act['control']), Path(act['source'])
    owners, cache = dict(act.get('owners', {})), {}
    attention = enrolled_owners(act, uuid=canonical_uuid)
    company_channels = act.get('company_channels', {})
    desktops = act.get('bot_desktop_agents', {})
    desktop_default = act.get('bot_desktop_default', False)
    desktop_roots = {}
    def desktop_root(owner, agent):
        return Path(act['owner_root']) / owner / agent

    def publish_desktops(selected):
        desktop_roots.clear()
        desktop_roots.update(selected)
        for key, instance in cache.items():
            if key[0] == 'host':
                instance.bot_desktop_roots = desktop_roots.get(key[1], {})

    if runner is None:
        from command_runner import CommandRunner
        runner = CommandRunner()

    from hermes_authority import HttpBridge
    from payment_authority import (
        PAYMENT_AUTHORITY_CREDENTIAL_KEY,
        PaymentAuthorityRefused,
        PaymentAuthorityState,
        PlanCredentialPending,
        apply_plan_policy,
        encode_leaf_binding,
        read_borrowed_opencode_row,
        sha256_text,
    )
    pa_state = PaymentAuthorityState(clock=clock)
    discovery_bridge = HttpBridge(act['bridge_url'], read_secret(act['host_credential_file'], uid=uid),
        computer, incarnation, control, {}, allow_loopback_http=True)
    discovery_bridge.payment_authority_state = pa_state

    def payment_authority_commit():
        if hasattr(discovery_bridge, 'payment_authority_commit'):
            return discovery_bridge.payment_authority_commit()
        return pa_state.observe_commit(discovery_bridge._call('/v1/host/payment-authority/commit', {}))

    def discover_owners():
        data = discovery_bridge._call('/v1/host/discovery', {})
        if not isinstance(data, dict) or set(data) != {'owners', 'bindings'}:
            raise ValueError('invalid_discovery')
        from collections import defaultdict
        roots = defaultdict(lambda: defaultdict(list))
        agents = defaultdict(set)
        discovered_agent_roots = defaultdict(dict)
        placements = []
        for row in data['bindings']:
            owner = canonical_uuid(row['owner'])
            agent = canonical_uuid(row['agent'])
            expected = desktop_root(owner, agent)
            root = absolute(row['home_root'], 'invalid_placement_root')
            operator = act.get('owners', {}).get(owner)
            if operator:
                volume = Path(operator['root'])
                if root != volume and volume not in root.parents:
                    raise ValueError('invalid_placement_root')
            elif row['home_root'] != str(expected) and not (
                    root == expected.parent and row.get('audience', 'owner') == 'owner'
                    and (desktop_default or desktops.get(agent) == owner)):
                raise ValueError('invalid_placement_root')
            placements.append((row, owner, agent, root))
            roots[owner][row['credential_binding']].append(row['home_root'])
            agents[owner].add(agent)
            if row.get('audience', 'owner') == 'owner' and not row.get('company_binding'):
                discovered_agent_roots[owner][agent] = str(root)
        selected = [canonical_uuid(owner) for owner in data['owners']]
        if len(set(selected)) != len(selected) or set(selected) != set(roots):
            raise ValueError('invalid_discovery')
        if desktops or desktop_default:
            resolved = [root.resolve() for _, _, _, root in placements]
            eligible = defaultdict(dict)
            for index, (row, owner, agent, root) in enumerate(placements):
                explicit = desktops.get(agent) == owner
                if not explicit and not desktop_default:
                    continue
                safe = (row['home_root'] == str(desktop_root(owner, agent)) and root == resolved[index]
                        and not any(i != index and (other.is_relative_to(root) or root.is_relative_to(other))
                                    for i, other in enumerate(resolved)))
                if explicit and not safe:
                    publish_desktops({})
                    raise ValueError('bot_desktop_requires_isolated_agent_root')
                if (safe and row.get('audience', 'owner') == 'owner'
                        and not row.get('company_binding') and agent not in company_channels):
                    eligible[owner][agent] = root
            publish_desktops(eligible)
        for owner in selected:
            owners.setdefault(owner, dict(root=str(Path(act['owner_root']) / owner), dynamic=True))
            owners[owner]['bindings'] = dict(roots[owner])
            owners[owner]['discovered_agents'] = sorted(agents[owner])
            if discovered_agent_roots[owner]:
                owners[owner].setdefault('agentRoots', {}).update(discovered_agent_roots[owner])
                if owner in attention:
                    attention[owner] = with_agent_roots(attention[owner], discovered_agent_roots[owner])
                    cached_host = cache.get(('host', owner))
                    if cached_host is not None and getattr(cached_host, 'attention_token', None) is not None:
                        cached_host.attention_token.update_agent_roots(discovered_agent_roots[owner])
            cached = cache.get(('authority', owner))
            if cached:
                cached.bridge.bindings = dict(roots[owner])
        return selected

    def known(owner):
        if owner not in owners:
            raise ValueError('owner_not_enrolled')
        return owners[owner]

    def private(*parts):
        directory = control.joinpath(*parts)
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        return directory

    def docker_host(owner, root):
        from gbrain_canary_scope import profile_mount
        from hermes_docker import DockerHost
        from host_ports import ResourceBudget
        budget = ResourceBudget(owner, root, lambda argv: runner.run(argv).stdout.decode())
        host = DockerHost(owner, computer, private('docker', owner),
                          source / 'packages/cloud-computer/runtime.py', budget, runner=runner,
                          read_cache_seconds=2.0)
        host.gbrain_canary_mount = profile_mount
        host.drive_active = act['drive']['state'] == 'active'
        return host

    def host(owner, *, retired_root=None):
        if retired_root is not None:
            # Local operator cleanup from a trusted historical receipt.
            # Never enroll a retired owner or wire a profile launch path.
            return docker_host(canonical_uuid(owner), retired_root)
        row = known(owner)
        if ('host', owner) not in cache:
            cache['host', owner] = docker_host(owner, row['root'])
            if owner in attention:
                cache['host', owner].attention_token = AttentionToken(
                    owner, attention[owner], lambda binding: directory(owner).record(binding), uid=uid)
        cache['host', owner].company_channels = company_channels
        cache['host', owner].bot_desktop_roots = desktop_roots.get(owner, {})
        cache['host', owner].check_desktop_mounts = act.get('dynamic_host', False)
        cache['host', owner].resolve_account = lambda binding: directory(owner).resolve_account(binding)
        cache['host', owner].company_ready = lambda actual: directory(owner).company_ready(actual) if act.get('dynamic_host') else None
        cache['host', owner].listener_url = (act.get('model_listener') or {}).get('url')
        cache['host', owner].agent_tool_tunnel = act.get('agent_tool_tunnel') or {}
        return cache['host', owner]

    def authority(owner):
        row = known(owner)
        if ('authority', owner) not in cache:
            from hermes_authority import HttpBridge, RuntimeAuthority
            bridge = HttpBridge(act['bridge_url'], read_secret(act['host_credential_file'], uid=uid), computer,
                incarnation, private('docker', owner), row.get('bindings', {row.get('credential_binding'): row['root']}),
                allow_loopback_http=True, work_origin=(act.get('shell') or {}).get('origin'))
            bridge.payment_authority_state = pa_state
            cache['authority', owner] = RuntimeAuthority(bridge)
        return cache['authority', owner]

    def native_mac(owner):
        known(owner)
        from mac_enrollment import NativeMacEnrollment
        return NativeMacEnrollment(authority(owner).bridge, clock=clock)

    def retries(owner):
        known(owner)
        from hermes_docker import FileRetries
        return FileRetries(private('retries', owner))

    def wake(owner):
        known(owner)
        from hermes_sleep_wake import WakeStore
        return WakeStore(private('wake', owner))

    def directory(owner):
        row = known(owner)
        if ('directory', owner) not in cache:
            from host_ports import AccountDirectory
            operator = AccountDirectory(owner, act.get('matrix'),
                row.get('accounts', {}), lambda path: read_secret(path, uid=uid))
            if act.get('dynamic_host'):
                from dynamic_host import LiveDirectory, HybridDirectory
                live = LiveDirectory(owner, authority(owner).bridge, act['matrix']['homeserver'],
                    lambda binding: host(owner).credential_stager.credentials.get(binding),
                    company_channels=company_channels, read_secret=lambda path: read_secret(path, uid=uid))
                cache['directory', owner] = HybridDirectory(operator, live)
            else:
                cache['directory', owner] = operator
        return cache['directory', owner]

    def wallet_funding(owner):
        known(owner)
        if ('wallet_funding', owner) not in cache:
            from host_ports import WalletFunding
            cache['wallet_funding', owner] = WalletFunding(host)
        return cache['wallet_funding', owner]

    def alerts(owner):
        known(owner)
        if ('alerts', owner) not in cache:
            from health_sink import AlertSink, MatrixNotice
            cache['alerts', owner] = AlertSink(private('alerts', owner) / 'alerts.sqlite3', authority(owner).bridge,
                MatrixNotice(directory(owner).notice), clock=clock, funding=wallet_funding(owner))
        return cache['alerts', owner]

    def matrix_env(owner):
        known(owner)
        if act.get('dynamic_host'):
            from dynamic_host import LiveMatrixEnv
            return LiveMatrixEnv(directory(owner))
        return directory(owner).matrix_env

    def model_env(owner):
        known(owner)
        import hmac
        from hermes_provisioner import AuthorityRefused, AuthorityUnavailable
        from model_key import ModelKeyPull
        from subscription_models import validate_selection
        pull = ModelKeyPull(authority(owner).bridge)
        listener_config = act.get('model_listener')
        def selection(binding):
            return authority(binding.owner).bridge._call('/v1/runtime/model-selection', {
                'owner': binding.owner, 'agent': binding.scope.agent, 'generation': binding.generation})
        def read_decision(binding):
            return authority(binding.owner).payment_authority(binding)
        def owner_root_for(binding):
            return getattr(binding, 'root', None) or known(binding.owner)['root']
        def build_policy(binding, selected):
            validate_selection(selected)
            enrolled = attention.get(binding.owner)
            if enrolled and binding.scope.audience_type == 'owner' and binding.scope.agent in enrolled[2]:
                selected = pin_selection(selected)
            policy = host(binding.owner).launcher.native_openrouter_policy(selected)
            from hermes_docker import preserve_owner_stt_override
            preserve_owner_stt_override(policy, owner_root_for(binding), binding.scope.agent)
            apply_plan_policy(policy, selected)
            return policy
        def configure(binding, selected):
            policy = build_policy(binding, selected)
            managed = host(binding.owner).control / 'managed' / binding.scope.agent / str(binding.generation) / 'config.yaml'
            if managed.exists():
                from hermes_yaml import safe_load
                config = safe_load(managed.read_text()) or {}
                policy['agent'] = dict(config.get('agent') or {}, **policy['agent'])
                updated = dict(config, **policy)
                if updated != config:
                    temporary = managed.with_suffix('.tmp')
                    temporary.write_text(json.dumps(updated))
                    temporary.chmod(0o444)
                    temporary.replace(managed)
            return policy
        def fence_binding(binding):
            stager = getattr(host(binding.owner), 'credential_stager', None)
            if stager is not None and hasattr(stager, 'fence_binding'):
                stager.fence_binding(binding)
            else:
                pa_state.fence(binding)
        listener = None
        if listener_config is not None:
            from subscription_listener import ManagedModels, SubscriptionListener
            from subscription_models import SubscriptionModels
            if ('model_listener',) not in cache:
                def broker_for(binding):
                    directory(binding.owner).record(binding)
                    key = ('video_model', binding.owner, binding.scope.agent, binding.generation)
                    if key not in cache:
                        cache[key] = ManagedModels(ModelKeyPull(authority(binding.owner).bridge),
                            funding=wallet_funding(binding.owner), media_bridge=lambda b: authority(b.owner).bridge)
                    return SubscriptionModels(
                        binding, control=control, authority=authority(binding.owner),
                        selection=selection, managed=cache[key], configure=configure,
                        payment_authority=read_decision, payment_authority_state=pa_state,
                        fence_binding=fence_binding, policy_for=build_policy,
                        leaf_path=lambda b: host(b.owner).credential_path(b),
                    )
                def verify_process(binding, token):
                    owner_host = host(binding.owner)
                    stager = getattr(owner_host, 'credential_stager', None)
                    if (stager is not None and stager.is_fenced(binding)) or pa_state.is_fenced(binding):
                        raise ValueError('credential_denied')
                    if vars(owner_host).get('host_authority') is not None:
                        import base64
                        import hashlib
                        from authority_control import HostAuthorityControl
                        mxid, owner_mxid, _, _, executor_id = directory(binding.owner).identity(binding)
                        if not executor_id:
                            raise ValueError('device_executor_unavailable')
                        HostAuthorityControl(control / 'authority.sock', owner_uid=uid).request({
                            'action': 'verify', 'binding': {'executorId': executor_id,
                                'ownerPrincipal': binding.owner, 'ownerUserId': owner_mxid,
                                'agentPrincipal': binding.scope.agent, 'agentUserId': mxid},
                            'hostAuthority': {'generation': binding.generation,
                                'credentialId': base64.urlsafe_b64encode(hashlib.sha256(token.encode()).digest()).decode().rstrip('=')}})
                    else:
                        if stager is None:
                            raise ValueError('credential_denied')
                        cred = stager.credentials.get(binding)
                        if (cred is None or cred.expires_at <= clock()
                                or not hmac.compare_digest(token, cred.credential)):
                            raise ValueError('credential_denied')
                cache['model_listener',] = SubscriptionListener(
                    (listener_config['listen_host'], listener_config['listen_port']), broker_for=broker_for,
                    credential_path=lambda binding: host(binding.owner).credential_path(binding), verify_process=verify_process)
            listener = cache['model_listener',]

        def _check_plan_proof(binding, decision):
            proof = pa_state.get_proof(binding, decision['grantKey'])
            row = read_borrowed_opencode_row(owner_root_for(binding))
            expected_rev = decision['grant']['revision']
            return proof is not None and row is not None and row == (expected_rev, proof.digest)

        def _check_capability(binding):
            if listener is None:
                return False
            try:
                return host(binding.owner).supports_credential(binding, PAYMENT_AUTHORITY_CREDENTIAL_KEY) is True
            except Exception:
                return False

        class PaymentAuthorityModelEnv:
            payment_authority_v1 = True
            accepts_prior_pair = True

            def read_decision(self, binding):
                return read_decision(binding)

            def precheck_startable(self, binding):
                from hermes_provisioner import specialist_company
                if specialist_company(binding) or binding.scope.audience_type != 'owner':
                    return True, None
                if not _check_capability(binding):
                    return False, 'runtime_image_required'
                try:
                    decision = read_decision(binding)
                except AuthorityUnavailable:
                    return False, 'authority_unavailable'
                except AuthorityRefused as error:
                    return False, str(error) or 'payment_authority_denied'
                if decision['decision'] != 'authorized':
                    return False, decision['reason'] or 'payment_authority_denied'
                if decision['route'] == 'plan' and not _check_plan_proof(binding, decision):
                    pa_state.demand_proof(binding)
                    return False, 'plan_credential_pending'
                return True, None

            def stage_with_decision(self, binding, *, prior_pair=None):
                from hermes_provisioner import specialist_company
                from payment_authority import requires_restart_transition
                if specialist_company(binding):
                    return pull(binding), None  # company-paid key; no personal model/subscription selection
                # Step 1: capability pre-check BEFORE any decision read or key pull (§5.2, H-39).
                if not _check_capability(binding):
                    raise PaymentAuthorityRefused('runtime_image_required')
                # Step 2: read fresh payment-authority decision d1.
                decision = read_decision(binding)
                if decision['decision'] != 'authorized':
                    if prior_pair is not None:
                        pa_state.fence(binding)
                    raise PaymentAuthorityRefused(decision['reason'] or 'payment_authority_denied')
                # Step 2b (P1-4a): check restart-requiring transition BEFORE any key pull or mint!
                if requires_restart_transition(prior_pair, decision):
                    pa_state.fence(binding)
                    raise PaymentAuthorityRefused('payment_authority_changed')
                route = decision['route']
                # Step 3: route-specific credential handling.
                if route == 'managed':
                    values = pull(binding, decision_id=decision['decisionId'])
                elif route == 'plan':
                    if not _check_plan_proof(binding, decision):
                        pa_state.demand_proof(binding)
                        raise PlanCredentialPending('plan_credential_pending')
                    values = {}  # Keyless own-plan leaf (§5.2, §5.3).
                elif route == 'free':
                    from credential_stager import valid
                    borrowed = authority(owner).bridge._call('/v1/runtime/account/openrouter-free/mint', {
                        'owner': binding.owner, 'agent': binding.scope.agent, 'generation': binding.generation,
                        'computer': binding.computer, 'incarnation': binding.host_instance})
                    if not isinstance(borrowed, dict) or not valid(borrowed.get('api_key')):
                        raise PaymentAuthorityRefused('model_credential_revoked')
                    digest = sha256_text(borrowed['api_key'])
                    if digest != decision['grant']['credentialDigest']:
                        raise PaymentAuthorityRefused('payment_authority_changed')
                    d_after = read_decision(binding)
                    if (d_after['decision'] != 'authorized' or d_after['route'] != 'free'
                            or d_after['grantKey'] != decision['grantKey']
                            or d_after['grant']['credentialDigest'] != digest):
                        raise PaymentAuthorityRefused('payment_authority_changed')
                    pa_state.record_proof(binding, decision['grantKey'], 'free', digest,
                                          revision=decision['grant']['revision'])
                    values = {'OPENROUTER_API_KEY': borrowed['api_key']}
                else:
                    raise PaymentAuthorityRefused('route_unsupported')
                # Step 4: build config from decision (plan clears fallback/vision/image/stt).
                policy = configure(binding, decision['selection'])
                # Step 5: register binding on listener and add v1 leaf markers.
                listener.register(binding)
                values['ATUM_NATIVE_MODEL_CONFIG'] = json.dumps(policy['atum_native_selection'], separators=(',', ':'))
                values['ATUM_S2_MODEL_URL'] = listener_config['url']
                values[PAYMENT_AUTHORITY_CREDENTIAL_KEY] = encode_leaf_binding(decision)
                return values, decision

            def __call__(self, binding):
                return self.stage_with_decision(binding)[0]

        return PaymentAuthorityModelEnv()

    def accounts(owner):
        row = known(owner)
        writer = act.get('account_writer')
        if writer is None:
            raise PortNotWired('accounts')
        from host_ports import AccountMounts, BackupExclusions, load_account_writer
        from supervisor import AccountConnections, NativeAccountPort
        from supervisor_control import BorrowedTokenPull
        def unbound(*args):
            raise RuntimeError('owner_stop_not_bound')  # supervisor.assemble binds both before any tick
        def volume_ready(account_owner):
            if account_owner != owner:
                return False
            root = Path(row['root'])
            if not os.path.ismount(root):
                return False
            device = root.stat().st_dev
            if row.get('dynamic'):
                # Match the existing OwnerStorage mount without provisioning,
                # unlocking, or creating anything in the denial/drain path.
                return device == (Path('/dev/mapper') / ('atum-owner-' + owner)).stat().st_rdev
            return device != root.parent.stat().st_dev

        def enrolled_roots(account_owner):
            # The same validated placement map the bridge uses to accept runtime
            # rows: activation for operator owners, refreshed by discovery.
            if account_owner != owner:
                raise ValueError('owner_not_enrolled')
            placements = authority(owner).bridge.bindings
            if not isinstance(placements, dict):
                raise ValueError('placement_roots_unavailable')
            roots = []
            for value in placements.values():
                values = [value] if isinstance(value, str) else value
                if not isinstance(values, list) or not all(isinstance(root, str) for root in values):
                    raise ValueError('placement_roots_unavailable')
                roots += values
            return roots
        port = NativeAccountPort(authority(owner), BorrowedTokenPull(authority(owner).bridge),
            load_account_writer(writer['path'], writer['sha256'], uid=uid), unbound, AccountMounts(host),
            BackupExclusions(source, act.get('backup_dir', '/etc/atum/backup')), owner_roots={owner: row['root']},
            enrolled_roots=enrolled_roots, volume_ready=volume_ready,
            payment_authority_state=pa_state, payment_authority_commit=payment_authority_commit)
        return AccountConnections(port, unbound, clock=clock, payment_authority_state=pa_state)

    def probes(owner):
        known(owner)
        from host_ports import SleepDisabledProbes
        return SleepDisabledProbes()

    def periodic(owner):
        known(owner)
        # No sleeping agent exists to wake (see LIMITED).

    from host_composition import NativePluginInstaller
    from host_ports import AuthorityCancel, ConfigureProfile, HealthDiagnostics, SeedProfile
    plugin = act['plugin']
    result = dict(accounts=accounts, alerts=alerts, authority=authority, budget=lambda owner: host(owner).budget(),
                cancel=AuthorityCancel(host), clock=clock, configure_profile=ConfigureProfile(source, spawn=spawn),
                diagnostics=HealthDiagnostics(host, clock), host=host, matrix_env=matrix_env, model_env=model_env, native_mac=native_mac, periodic=periodic, probes=probes,
                resolve_account=lambda binding: directory(binding.owner).resolve_account(binding), retries=retries,
                seed_profile=SeedProfile(directory, source, spawn=spawn, publication_directory=act['g14']['directory']), wake=wake,
                install=NativePluginInstaller(None, 'file://' + plugin['path'], plugin['revision']),
                payment_authority_state=pa_state, payment_authority_commit=payment_authority_commit)
    if act.get('dynamic_host'):
        from owner_storage import OwnerStorage
        from owner_escrow import aws_owner_escrow
        from owner_backup import OwnerBackups
        # Lazy credentials: configured instance role only; no app token or secret
        # is copied into config or any backup archive.
        storage = OwnerStorage(runner)
        backup = None
        def prepare_backup(binding, *, operator=False):
            nonlocal backup
            row = known(binding.owner)
            if not operator and not row.get('dynamic') and binding.scope.agent in row.get('agents', []):
                return  # Existing operator-enrolled backup custody stays unchanged.
            if backup is None:
                settings = {**act['owner_protection']['backup'], 'homeserver': act['matrix']['homeserver']}
                backup = OwnerBackups(runner, source, settings,
                    configs=act.get('backup_dir', '/etc/atum/backup'), uid=uid)
            return backup.prepare(binding, directory(binding.owner).record(binding))
        def prepare_owner(owner, *, operator=False):
            from owner_slice import configure_slice, enrolled_agent_count
            count = enrolled_agent_count(known(owner))
            if cache.get(('slice_count', owner)) != count:
                configure_slice(owner, count, lambda argv: runner.run(argv))
                cache['slice_count', owner] = count
            if operator or known(owner).get('dynamic'):
                if storage.custody is None:
                    storage.custody = aws_owner_escrow(act['owner_protection']['escrow'])
                storage(owner, known(owner)['root'], agent_count=count)
        result.update(discover_owners=discover_owners, prepare_owner=prepare_owner, prepare_backup=prepare_backup)
    return result


def pending(act):
    """Ports whose required enrollment input is absent; the factory refuses to start with any."""
    names = set() if 'account_writer' in act else {'accounts'}
    for row in act.get('owners', {}).values():

        matrix_agents = (act.get('matrix') or {}).get('agents', {})
        if any(agent not in row.get('accounts', {}) or agent not in matrix_agents for agent in row.get('agents', [])):
            names |= {'matrix_env', 'resolve_account', 'seed_profile'}
    return sorted(names)


def trusted_cert(path, uid, *, secret=False):
    st = Path(path).lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_uid != uid or st.st_mode & (0o077 if secret else 0o022):
        raise ValueError('trusted_cert_required')
    return Path(path).read_bytes()


def status(config_or_path, *, uid=0):
    config, act = load(config_or_path)
    missing = pending(act)
    shell = act.get('shell')
    shell_status = 'missing'
    if shell:
        try:
            for key in ('server_ca_file', 'server_cert_file', 'server_key_file'):
                trusted_cert(shell[key], uid, secret=key.endswith('key_file'))
            shell_status = 'ready'
        except (OSError, ValueError):
            shell_status = 'tls_files_unavailable'
    if shell_status != 'ready':
        missing.append('shell')
    tokens = {}
    for row in act.get('owners', {}).values():
        for agent in row.get('agents', []):
            try:
                token = act.get('matrix', {}).get('agents', {}).get(agent, {}).get('token_file')
                if not token:
                    raise ValueError('missing')
                read_secret(token, uid=uid)
                tokens[agent] = 'ready'
            except (OSError, ValueError):
                tokens[agent] = 'missing_or_untrusted'
    if any(value != 'ready' for value in tokens.values()):
        missing.append('matrix_tokens')
    legacy_executors = {}
    for row in act.get('owners', {}).values():
        for agent in row.get('agents', []):
            executor = act.get('matrix', {}).get('agents', {}).get(agent, {}).get('executor_id')
            try:
                canonical_uuid(executor)
                if executor in legacy_executors.values():
                    raise ValueError('duplicate_executor')
                legacy_executors[agent] = executor
            except (ValueError, TypeError, AttributeError):
                missing.append('legacy_executors')
    missing = sorted(set(missing))
    return dict(computer=config['computer'], incarnation=config['incarnation'], owners=sorted(act.get('owners', {})),
                wired=sorted(set(PORTS) - set(missing)), not_wired=missing, shell=shell_status, matrix_tokens=tokens, legacy_executors=legacy_executors,
                limited={name: ('shared folder activated; supervisor verifies mount health before admission'
                    if name == 'drive' and act['drive']['state'] == 'active' else LIMITED[name])
                    for name in sorted(LIMITED)}, ok=not missing)


def main(argv=None):
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['status', 'agent-tool-ingress', 'attention-owners', 'attention-render'])
    parser.add_argument('--config', required=True)
    parser.add_argument('--owner')
    parser.add_argument('--managed')
    args = parser.parse_args(argv)
    if args.command in ('attention-owners', 'attention-render'):
        try:
            _, act = load(args.config)
            owners = enrolled_owners(act, uuid=canonical_uuid)
            if args.command == 'attention-owners':
                for owner, plan in sorted(owners.items()):
                    print(owner, int(plan[3]))
            else:
                if args.owner in owners:
                    owners[args.owner] = discover_isolated_agent_roots(owners[args.owner])
                managed = json.loads(Path(args.managed).read_text())
                print(json.dumps(render_attention(args.owner, owners, managed), indent=2))
        except (OSError, ValueError, KeyError, TypeError):
            print('invalid attention enrollment or managed MCP configuration', file=sys.stderr)
            return 2
        return 0
    try:
        if args.command == 'agent-tool-ingress':
            _, activation = load(args.config)
            print(json.dumps(agent_tool_ingress(activation.get('agent_tool_tunnel')), indent=2))
            return 0
        result = status(args.config)
    except Exception as exc:
        print(json.dumps(dict(ok=False, error=type(exc).__name__ + ':' + (exc.args[0] if exc.args and isinstance(exc.args[0], str) else ''))))
        return 2
    print(json.dumps(result, sort_keys=True))
    return 0 if result['ok'] else 3


if __name__ == '__main__':
    sys.exit(main())
