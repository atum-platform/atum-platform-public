"""Emit a SCRAM verifier locally; BRIDGE_PW/BILLING_PW never enter SQL statements.
Generated credentials are printable ASCII so SASLprep cannot change their bytes.
"""
import argparse
import base64
import hashlib
import hmac
import os
from pathlib import Path
import sys


def verifier(password, variable='BRIDGE_PW'):
    if len(password) < 40 or not all(33 <= ord(c) <= 126 for c in password):
        raise ValueError(f'{variable} must be at least 40 printable ASCII characters (no spaces)')
    salt = os.urandom(16)
    salted = hashlib.pbkdf2_hmac('sha256', password.encode('ascii'), salt, 4096)
    stored = hashlib.sha256(hmac.digest(salted, b'Client Key', 'sha256')).digest()
    server = hmac.digest(salted, b'Server Key', 'sha256')
    b64 = lambda b: base64.b64encode(b).decode('ascii')
    return f'SCRAM-SHA-256$4096:{b64(salt)}${b64(stored)}:{b64(server)}'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--sql-output', type=Path,
                        help='create a private plain-SQL file for supabase db query --linked -f')
    parser.add_argument('--login', choices=('bridge', 'billing'), default='bridge',
                        help='render the dedicated bridge or gateway billing login')
    args = parser.parse_args()
    variable = 'BILLING_PW' if args.login == 'billing' else 'BRIDGE_PW'
    value = verifier(os.environ.pop(variable, ''), variable)
    if args.sql_output is None:
        print(value)
        return
    template_path = (Path(__file__).parents[1] / 'gateway/billing-login.sql'
                     if args.login == 'billing' else Path(__file__).with_name('bridge-login.sql'))
    template = template_path.read_text()
    marker = '__BILLING_VERIFIER__' if args.login == 'billing' else '__BRIDGE_VERIFIER__'
    if template.count(marker) != 1:
        raise ValueError('expected exactly one verifier placeholder')
    # Exclusive creation avoids overwriting an existing file or following a symlink.
    fd = os.open(args.sql_output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as output:
        output.write(template.replace(marker, value))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError) as error:
        sys.exit(str(error))
