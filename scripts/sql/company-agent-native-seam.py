"""Check real PostgreSQL native grant bytes through the gateway parser."""
import json
import sys

from atum_gateway.cloud import grant_result

count = 0
for filename in sys.argv[1:]:
    with open(filename, encoding="utf8") as source:
        for line in source:
            if line.startswith("NATIVE_GRANT_JSON "):
                projection = json.loads(line.removeprefix("NATIVE_GRANT_JSON "))
                grant = grant_result(projection)
                assert grant.owner == projection["owner"]["companyId"]
                assert grant.reservation == projection["reservationId"]
                count += 1
if count < 2:
    raise AssertionError("native gateway seam must execute both audience profiles")
print(f"COMPANY_AGENT_NATIVE_GATEWAY_OK cases={count}")
