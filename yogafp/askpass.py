"""yogafp-askpass — Fingerprint-gated macOS Login Keychain helper for SSH_ASKPASS / SUDO_ASKPASS / CLI.

Convenience CLI secrets live in your per-user macOS Login Keychain (service: com.yogafp.vault),
separate from the root-only Lock Screen / Passwords Unlock Vault (/Library/Application Support/yoga-fp/creds).
Retrieval through yogafp-askpass requires a live fingerprint match verified by the root yogafpd daemon.

Usage:
  yogafp-askpass set <label>      Store a secret in your Login Keychain (prompted securely)
  yogafp-askpass get <label>      Verify fingerprint, then print the secret to stdout
  yogafp-askpass list             List saved secret labels (names only)
  yogafp-askpass delete <label>   Remove a saved secret from your Login Keychain

For SSH / Git / sudo -A:
  export SSH_ASKPASS=/usr/local/bin/yogafp-askpass
  export SSH_ASKPASS_REQUIRE=force
  export YOGAFP_SECRET="SSH Key"
"""
import os, sys, json, re, getpass, subprocess
from yogafp import cli

VAULT_SERVICE = 'com.yogafp.vault'


def _valid_label(label):
    return (bool(label) and 1 <= len(label) <= 64 and label.isprintable()
            and not any(c in label for c in '\n\r\0"\\'))


def _kc_set(label, secret):
    if not _valid_label(label) or any(c in secret for c in '\n\r\0'):
        sys.exit('invalid characters for Keychain entry')
    # Pass secret via security -i stdin so it never appears in process argv.
    safe_label = label.replace('\\', '\\\\').replace('"', '\\"')
    safe_secret = secret.replace('\\', '\\\\').replace('"', '\\"')
    cmd = 'add-generic-password -U -a "%s" -s "%s" -l "YogaFP Vault: %s" -w "%s"\n' % (
        safe_label, VAULT_SERVICE, safe_label, safe_secret)
    r = subprocess.run(['/usr/bin/security', '-i'], input=cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit('keychain error: %s' % (r.stderr.strip() or 'failed'))


def _kc_get(label):
    r = subprocess.run(
        ['/usr/bin/security', 'find-generic-password', '-a', label, '-s', VAULT_SERVICE, '-w'],
        capture_output=True, text=True)
    if r.returncode != 0:
        return None
    return r.stdout.rstrip('\n')


def _kc_delete(label):
    r = subprocess.run(
        ['/usr/bin/security', 'delete-generic-password', '-a', label, '-s', VAULT_SERVICE],
        capture_output=True, text=True)
    return r.returncode == 0


def _kc_list():
    r = subprocess.run(['/usr/bin/security', 'dump-keychain'], capture_output=True, text=True)
    if r.returncode != 0:
        return []
    labels = []
    cur_acct = None
    in_vault = False
    for line in r.stdout.splitlines():
        if line.startswith('keychain:'):
            if in_vault and cur_acct:
                labels.append(cur_acct)
            cur_acct = None
            in_vault = False
        elif '"acct"<blob>=' in line:
            m = re.search(r'"acct"<blob>="([^"]+)"', line)
            if m:
                cur_acct = m.group(1)
        elif '"svce"<blob>="' + VAULT_SERVICE + '"' in line:
            in_vault = True
    if in_vault and cur_acct:
        labels.append(cur_acct)
    return sorted(set(labels))


def _verify_finger():
    res = cli.call({'op': 'verify', 'tries': 3})
    return bool(res.get('ok') and res.get('match'))


def main(argv=None):
    args = list(argv if argv is not None else sys.argv[1:])
    if not args or args[0] in ('-h', '--help'):
        # When invoked directly as SSH_ASKPASS / SUDO_ASKPASS with YOGAFP_SECRET set:
        env_label = os.environ.get('YOGAFP_SECRET', '').strip()
        if env_label and (not args or args[0] not in ('-h', '--help')):
            args = ['get', env_label]
        else:
            print(__doc__)
            return 0

    cmd = args[0]
    if cmd == 'list':
        items = _kc_list()
        print('\n'.join(items) if items else 'no secrets stored')
        return 0
    if cmd == 'set':
        if len(args) < 2 or not _valid_label(args[1]):
            sys.exit('usage: yogafp-askpass set <label>')
        secret = getpass.getpass('Secret for %r (stored in macOS Login Keychain): ' % args[1])
        if not secret:
            sys.exit('empty secret; aborted')
        _kc_set(args[1], secret)
        print('Saved %r in your user Login Keychain (%s; separate from root-only Unlock Vault).' % (args[1], VAULT_SERVICE))
        return 0
    if cmd == 'delete':
        if len(args) < 2:
            sys.exit('usage: yogafp-askpass delete <label>')
        if _kc_delete(args[1]):
            print('Deleted %r.' % args[1])
            return 0
        sys.exit('no secret named %r' % args[1])
    if cmd == 'get':
        if len(args) < 2:
            sys.exit('usage: yogafp-askpass get <label>')
        label = args[1]
        if not _verify_finger():
            sys.exit('fingerprint not recognized')
        val = _kc_get(label)
        if val is None:
            sys.exit('no secret named %r in Login Keychain' % label)
        sys.stdout.write(val + '\n')
        return 0

    # Invoked as SSH_ASKPASS / SUDO_ASKPASS with prompt text in argv[1]:
    env_label = os.environ.get('YOGAFP_SECRET', '').strip()
    if env_label:
        if not _verify_finger():
            return 1
        val = _kc_get(env_label)
        if val is None:
            return 1
        sys.stdout.write(val + '\n')
        return 0

    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main())
