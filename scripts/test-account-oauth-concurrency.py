"""Independent PostgreSQL computers across a slow provider gap; synthetic credentials only."""
import json
import subprocess
import sys

psql = [sys.argv[1], '-X', '-qAt', '-v', 'ON_ERROR_STOP=1']
def run(sql):
    result = subprocess.run(psql + ['-c', sql], capture_output=True, text=True, timeout=15)
    assert result.returncode == 0, result.stderr
    return result.stdout.strip()

owner = json.loads(run("select atum.matrix_resolve_principal('https://oauth-concurrency.test','SYNTHETIC')"))['principal']
sealed = 'v1.'+'A'*16+'.'+'B'*22+'.'+'C'*40
connection = run(f"select atum.provider_oauth_connect('{owner}','{sealed}',1,clock_timestamp()+interval '5 minutes',3600)")
a = subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    # The first Shell session commits prepare before the simulated provider request.
    a.stdin.write(f"select atum.provider_oauth_prepare('{owner}');\n")
    a.stdin.flush()
    claim = json.loads(a.stdout.readline())
    assert claim['state'] == 'refresh', claim
    run(f"update atum_private.provider_connections set refresh_lease_until=refresh_lease_until-interval '90 seconds' where owner='{owner}'")
    # Another actual connection mints while the first refresh is still outstanding.
    second = json.loads(run(f"select atum.provider_oauth_prepare('{owner}')"))
    assert second['state'] == 'cached' and second['revision'] == claim['revision'], second
    a.stdin.write(f"select atum.provider_oauth_finish('{owner}','{connection}','{claim['attempt']}','success','{sealed}',clock_timestamp()+interval '1 hour',3600);\n")
    a.stdin.flush()
    assert a.stdout.readline().strip() == 't'
    latest = json.loads(run(f"select atum.provider_oauth_prepare('{owner}')"))
    assert latest['revision'] == claim['revision']+1 and latest['state'] == 'cached', latest
    print('G13_CONCURRENCY_OK independent_sessions=2 slow_gap_seconds=90 rotated_pair_retained=1')
finally:
    a.stdin.close()
    a.wait(timeout=15)
    run(f"delete from atum_private.provider_connections where owner='{owner}' and provider='openai_codex'")
