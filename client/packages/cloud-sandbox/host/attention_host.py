"""S2 attention enrollment, native MCP render and supervisor token projection."""
import hashlib
import json
import logging
import os
from pathlib import Path
import stat
import tempfile

CONFIG_DIR = Path('/etc/atum/attention')
TOKEN_DIR = Path('/run/atum/attention')
TOOLS = {'google': ('atum-google', 'google'), 'chats': ('atum-owner-chats', 'list_chats')}


def _validated_agent_root(owner_root, agent_path):
    if (not isinstance(agent_path, str) or not Path(agent_path).is_absolute()
            or '..' in Path(agent_path).parts):
        raise ValueError('invalid_attention_agent_roots')
    owner_lexical = Path(owner_root)
    if owner_lexical.is_symlink():
        raise ValueError('invalid_attention_agent_roots')
    candidate = Path(agent_path)
    if candidate != owner_lexical and owner_lexical not in candidate.parents:
        raise ValueError('invalid_attention_agent_roots')
    if candidate.is_symlink():
        raise ValueError('invalid_attention_agent_roots')
    owner_real = Path(os.path.realpath(owner_lexical))
    candidate_real = Path(os.path.realpath(candidate))
    if candidate_real != owner_real and owner_real not in candidate_real.parents:
        raise ValueError('invalid_attention_agent_roots')
    return candidate


def _validated_private_home(owner_root, agent_root, agent):
    """Validate <agent_root>/agents/<agent>/private has no symlink components or realpath escape."""
    validated_root = _validated_agent_root(owner_root, str(agent_root))
    agents_dir = validated_root / 'agents'
    agent_dir = agents_dir / agent
    private_home = agent_dir / 'private'
    for part in (agents_dir, agent_dir, private_home):
        if part.is_symlink():
            raise ValueError('invalid_attention_agent_roots')
    _validated_agent_root(owner_root, str(private_home))
    return private_home


def with_agent_roots(plan, discovered_roots):
    """Apply discovered isolated per-agent roots onto an attention enrollment plan."""
    root, main, agents, start_timer = plan[:4]
    merged = {agent: Path(path) for agent, path in (plan[4] if len(plan) >= 5 else {}).items()}
    for agent in dict.fromkeys([main, *agents]):
        if agent in discovered_roots:
            merged[agent] = _validated_agent_root(root, str(discovered_roots[agent]))
        else:
            merged.setdefault(agent, Path(root))
    return (Path(root), main, list(agents), start_timer, merged)


def discover_isolated_agent_roots(plan):
    """Discover existing isolated per-agent roots (<owner_root>/<agent>/agents/<agent>/private) on disk.

    Preserves any explicitly configured non-default agent root in the plan and
    validates every discovered root and fallback private home with
    _validated_agent_root, rejecting symlinks or realpath escapes outside owner_root.
    """
    root, main, agents, _ = plan[:4]
    existing = plan[4] if len(plan) >= 5 else {}
    owner_root = Path(root)
    if owner_root.is_symlink():
        raise ValueError('invalid_attention_agent_roots')
    discovered = {}
    for agent in dict.fromkeys([main, *agents]):
        current = existing.get(agent)
        if current is not None and Path(current) != owner_root:
            _validated_private_home(owner_root, current, agent)
            continue
        candidate_root = owner_root / agent
        if candidate_root.is_symlink():
            raise ValueError('invalid_attention_agent_roots')
        if candidate_root.is_dir():
            private_home = _validated_private_home(owner_root, candidate_root, agent)
            if private_home.is_dir():
                discovered[agent] = _validated_agent_root(owner_root, str(candidate_root))
                continue
        # Validate the shared fallback private path as well so symlink escapes fail closed.
        _validated_private_home(owner_root, owner_root, agent)
    return with_agent_roots(plan, discovered) if discovered else plan


def enrolled_owners(activation, *, uuid):
    attention = activation.get('attention', {})
    if not isinstance(attention, dict) or set(attention) - {'owners'}:
        raise ValueError('invalid_attention_enrollment')
    entries = attention.get('owners', {})
    if not isinstance(entries, dict):
        raise ValueError('invalid_attention_enrollment')
    owners = activation.get('owners', {})
    enabled = {}
    for owner, entry in entries.items():
        uuid(owner)
        if (not isinstance(entry, dict) or type(entry.get('enabled')) is not bool
                or set(entry) - {'enabled', 'main_agent', 'agents', 'start_timer'}
                or type(entry.get('start_timer', False)) is not bool):
            raise ValueError('invalid_attention_owner')
        if not entry['enabled']:
            if entry.get('start_timer'):
                raise ValueError('invalid_attention_owner')
            continue
        main = uuid(entry.get('main_agent'))
        agents = entry.get('agents', [main])
        if not isinstance(agents, list) or not agents:
            raise ValueError('invalid_attention_agents')
        agents = [uuid(agent) for agent in agents]
        if len(set(agents)) != len(agents):
            raise ValueError('invalid_attention_agents')
        configured_roots = {}
        if owner in owners:
            row = owners[owner]
            if not activation.get('dynamic_host') and not {main, *agents} <= set(row.get('agents', [])):
                raise ValueError('attention_agent_not_enrolled')
            root = Path(row['root'])
            raw_agent_roots = row.get('agentRoots')
            if raw_agent_roots is None:
                raw_agent_roots = row.get('agent_roots')
            elif 'agent_roots' in row and row['agent_roots'] != raw_agent_roots:
                raise ValueError('invalid_attention_agent_roots')
            if raw_agent_roots is not None:
                if not isinstance(raw_agent_roots, dict):
                    raise ValueError('invalid_attention_agent_roots')
                for agent_id, agent_path in raw_agent_roots.items():
                    uuid(agent_id)
                    configured_roots[agent_id] = _validated_agent_root(root, agent_path)
        elif activation.get('dynamic_host'):
            root = Path(activation['owner_root']) / owner
        else:
            raise ValueError('attention_owner_not_enrolled')
        agent_roots = {agent: configured_roots.get(agent, root) for agent in dict.fromkeys([main, *agents])}
        enabled[owner] = (root, main, agents, entry.get('start_timer', False), agent_roots)
    return enabled


def render(owner, enrollment, managed):
    plan = enrollment[owner]
    root, _, agents, _ = plan[:4]
    agent_roots = plan[4] if len(plan) >= 5 else {}
    templates = managed.get('host_authority', {}).get('native_mcp', {})
    endpoints = {}
    for source, (server, tool) in TOOLS.items():
        template = templates.get(server, {})
        if template.get('enabled') is not True or not template.get('url'):
            raise ValueError('attention_requires_enabled_google_and_owner_chats')
        endpoints[source] = {'url': template['url'], 'tool': tool}
    return {
        'account': str(root / 'account' / 'attention'),
        'homes': [str(_validated_private_home(root, agent_roots.get(agent, root), agent)) for agent in agents],
        'token_file': str(TOKEN_DIR / (owner + '.token')),
        'endpoints': endpoints,
    }


def pin_selection(selected):
    # The bridge currently returns the choice tuple without an opaque ID.
    # Bind proof to the effective native selection tuple when no ID is supplied.
    if isinstance(selected.get('selection'), str) and selected['selection']:
        return selected
    choice = [selected['provider'], selected['model'], selected.get('effort')]
    identifier = hashlib.sha256(json.dumps(choice, separators=(',', ':')).encode()).hexdigest()
    return dict(selected, selection='s2-' + identifier)


class AttentionToken:
    """Mirror only the admitted owner's current main-agent Matrix token."""

    def __init__(self, owner, enrollment, account, *, directory=TOKEN_DIR, configs=CONFIG_DIR, uid=0):
        self.root, self.main, _, _ = enrollment[:4]
        raw_roots = enrollment[4] if len(enrollment) >= 5 else {}
        self.agent_roots = {agent: _validated_agent_root(self.root, str(path)) for agent, path in (raw_roots or {}).items()}
        self.main_root = self.agent_roots.get(self.main, Path(self.root))
        self.owner, self.account, self.uid = owner, account, uid
        self.target = Path(directory) / (owner + '.token')
        self.config = Path(configs) / (owner + '.json')
        self.binding = None

    def update_agent_roots(self, discovered_roots):
        for agent, path in (discovered_roots or {}).items():
            self.agent_roots[agent] = _validated_agent_root(self.root, str(path))
        self.main_root = self.agent_roots.get(self.main, Path(self.root))

    def accepts(self, binding):
        if (binding.owner, binding.scope.audience_type, binding.scope.audience_id, binding.scope.agent) != (
                self.owner, 'owner', self.owner, self.main):
            return False
        candidate = Path(binding.root)
        if candidate.is_symlink():
            return False
        return (candidate == self.main_root
                and Path(os.path.realpath(candidate)) == Path(os.path.realpath(self.main_root)))

    def _check_directory(self):
        path = self.target.parent
        info = path.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != self.uid or stat.S_IMODE(info.st_mode) != 0o700:
            raise ValueError('attention_token_directory_untrusted')

    def stage(self, binding, token):
        if not self.accepts(binding):
            return
        try:
            self._check_directory()
            if not token or not self.config.is_file() or self.account(binding).get('isMain') is not True:
                self.target.unlink(missing_ok=True)
                self.binding = None
                return
            fd, temporary = tempfile.mkstemp(prefix='.attention-', dir=self.target.parent)
            try:
                with os.fdopen(fd, 'w') as stream:
                    stream.write(token)
                    stream.flush()
                    os.fsync(stream.fileno())
                os.replace(temporary, self.target)
                self.binding = binding
            finally:
                Path(temporary).unlink(missing_ok=True)
        except Exception:
            self.clear(self.binding)
            logging.getLogger(__name__).warning('attention_token_unavailable')

    def clear(self, binding):
        if binding is None or self.binding != binding:
            return
        try:
            self._check_directory()
            self.target.unlink(missing_ok=True)
            self.binding = None
        except FileNotFoundError:
            self.binding = None
        except (OSError, ValueError):
            logging.getLogger(__name__).warning('attention_token_cleanup_unavailable')

    def retain(self, bindings):
        if self.binding not in bindings:
            self.clear(self.binding)
