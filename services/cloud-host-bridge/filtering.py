"""Release only validated canonical rows from the requested enrolled owner."""
from datetime import datetime
from auth import canonical_uuid
from errors import Failure

ROW_FIELDS = frozenset(('owner','agent','runtime','generation','state','audience',
    'desired','incarnation','image','home_root','credential_binding','moving_deadline',
    'computer','handover','target_runtime','target_computer','manifest','updated_at'))

def timestamp(value):
    try:
        parsed = datetime.fromisoformat(value)
        if parsed.utcoffset() is None or parsed.utcoffset().total_seconds() != 0:
            raise ValueError()
        return parsed.timestamp()
    except (TypeError, ValueError, OverflowError):
        raise Failure('authority_unavailable',503) from None

def runtime_row(row, *, allow_member=False):
    try:
        if not isinstance(row,dict) or not ROW_FIELDS.issubset(row):
            raise ValueError()
        if ('ratelimit_override_applied' in row and type(row['ratelimit_override_applied']) is not bool
                or 'ratelimit_override_receipt' in row):
            raise ValueError()
        for key in ('owner','agent','computer','incarnation'):
            canonical_uuid(row[key])
        for key in ('handover','target_computer'):
            if row[key] is not None:
                canonical_uuid(row[key])
        allowed_audiences = ('owner', 'company', 'member') if allow_member else ('owner', 'company')
        if (type(row['generation']) is not int or not 0 <= row['generation'] <= 9007199254740990
                or row['runtime'] != 'hermes' or row['audience'] not in allowed_audiences
                or row['state'] not in ('active','moving') or row['desired'] not in ('running','draining','stopped')
                or any(not isinstance(row[key],str) or not row[key] for key in ('image','home_root','credential_binding'))):
            raise ValueError()
        company = row.get('company_binding')
        if row['audience'] == 'owner':
            if company is not None:
                raise ValueError()
        else:
            if (not isinstance(company, dict) or not isinstance(company.get('audience'), dict)
                    or company['audience'].get('kind') != row['audience']
                    or any(company.get(key) != row[key] for key in ('owner', 'agent', 'computer', 'incarnation', 'generation'))):
                raise ValueError()
            canonical_uuid(company['audience'].get('id'))
            canonical_uuid(company.get('memberPrincipal'))
            if ('membershipIncarnation' not in company or any(
                    type(company.get(key)) is not int or not 1 <= company[key] <= 9007199254740990
                    for key in ('generation', 'authorityGeneration', 'bindingRevision', 'membershipEpoch'))):
                raise ValueError()
            if company.get('companyId') != row['owner'] or company.get('payer') != row['owner']:
                raise ValueError()
            if row['audience'] == 'company':
                if (company['audience']['id'] != row['owner']
                        or company.get('budgetScope') != row['owner']
                        or company.get('membershipIncarnation') is not None):
                    raise ValueError()
            elif row['audience'] == 'member':
                canonical_uuid(company.get('membershipIncarnation'))
                if (company['audience']['id'] != company['memberPrincipal']
                        or company.get('budgetScope') != company['membershipIncarnation']):
                    raise ValueError()
        timestamp(row['updated_at'])
        if row['moving_deadline'] is not None:
            timestamp(row['moving_deadline'])
    except (Failure, ValueError, TypeError, AttributeError):
        raise Failure('authority_unavailable',503) from None
    return row

def rows_for_owner(rows, host, owner, *, allow_member=False):
    if not isinstance(rows,list):
        raise Failure('authority_unavailable',503)
    for row in rows:
        # Snapshots cover the whole computer. A different owner's valid pair
        # must not disable personal pulls or drains for the requested owner.
        runtime_row(row, allow_member=allow_member or (isinstance(row, dict) and row.get('owner') != owner))
    return [row for row in rows if row['owner'] == owner
            and row['computer'] == host.computer and row['incarnation'] == host.incarnation]

def verify_binding(row, host, body, *, allow_member=False):
    runtime_row(row, allow_member=allow_member)
    expected = {**{key: body[key] for key in ('owner','agent','generation')},
                'computer':host.computer,'incarnation':host.incarnation}
    if any(row[key] != value for key,value in expected.items()):
        raise Failure('binding_denied')
