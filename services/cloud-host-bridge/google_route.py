"""Platform-owned certified route policy, carried over the existing host binding."""
import hashlib
import json
import re
from auth import canonical_uuid
from errors import Failure

MODEL = 'openai/gpt-6-luna'
PROVIDER = 'atum_nguyet_thuc_zdr'

class GoogleRoute:
    def __init__(self, config):
        self.url = config['url']
        self.images = frozenset(config['certified_images'])
        if not re.fullmatch(r'http://[a-zA-Z0-9.-]+:[0-9]{1,5}/v1', self.url) or not self.images:
            raise ValueError('invalid certified Google route')
        self.policy = dict(revision=config['revision'], route_url=self.url,
            model=MODEL, providers=[PROVIDER], zdr=True, data_collection='deny', allow_fallbacks=False)
        if not isinstance(config['revision'], str) or not config['revision']:
            raise ValueError('route revision required')
        self.digest = hashlib.sha256(json.dumps(self.policy, sort_keys=True, separators=(',', ':')).encode()).hexdigest()

    async def dispatch(self, bridge, headers, body, *, publish):
        if set(body) != {'owner','agent','generation','computer','incarnation'}:
            raise Failure('invalid_request',400)
        def check_target(host):
            for key in ('owner','agent','computer','incarnation'):
                canonical_uuid(body[key])
            if (body['owner'] not in host.owners or body['computer'] != host.computer
                or body['incarnation'] != host.incarnation or type(body['generation']) is not int):
                raise Failure('binding_denied')
        def route_followup(host, rows):
            row = next((r for r in rows if all(r.get(k)==v for k,v in body.items())), None)
            if row is None or row.get('image') not in self.images:
                raise Failure('binding_denied')
            return 'host_google_route', dict(
                p_computer=host.computer,p_incarnation=host.incarnation,p_digest=host.digest,
                p_owner=body['owner'],p_agent=body['agent'],p_generation=body['generation'],
                p_image=row['image'],p_route_url=self.url,p_route_digest=self.digest,p_publish=publish)
        _, result = await bridge.host_rpc(
            headers, 'agent_runtime_host_snapshot', check=check_target, followup=route_followup)
        if result is not True:
            raise Failure('binding_denied')
        return dict(self.policy, digest=self.digest, **body)
