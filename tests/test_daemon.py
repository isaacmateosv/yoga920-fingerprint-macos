"""Offline tests for yogafpd: protocol, authorization, rate limiting, crypto binding.
Uses a fake sensor that renders synthetic ridge patterns (no hardware, no biometric data) and a
throwaway Keychain service name.  Run:  python -I tests/test_daemon.py
"""
import os, sys, json, time, socket, tempfile, threading
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import numpy as np, cv2
from yogafp import core, daemon, cli, vhid

core.KC_SERVICE = 'yoga-fp-selftest-delete-me'
core.FINGER_ON, core.FINGER_OFF = 25.0, 8.0
core.MIN_KEYPOINTS = 15        # synthetic patterns yield ~20-47 keypoints; real fingers 166-300
core.THRESHOLD = 10            # synthetic genuine 10-16 vs impostor 6-8 (real-finger threshold is 15)


def pattern(seed, N=400):
    r = np.random.default_rng(seed)
    y, x = np.mgrid[0:N, 0:N].astype(np.float32)
    cx, cy = r.uniform(150, 250, 2)
    th = np.arctan2(y - cy, x - cx); rad = np.hypot(x - cx, y - cy)
    img = np.sin(rad / r.uniform(4.5, 6) + 3 * np.sin(th * r.integers(1, 3)) + 0.8 * np.sin(x / 37 + seed) * np.cos(y / 41))
    for _ in range(40):
        px, py = r.integers(0, N, 2); img[py:py + 4, px:px + 4] = r.uniform(-1, 1)
    return img * 40


class FakeSensor:
    """Each touch = N frames of a crop of `finger` pattern, separated by blank frames."""
    def __init__(self):
        self.ready = True
        self.rng = np.random.default_rng(3)
        self.base = self.rng.normal(130, 30, (112, 112)).astype(np.float32)
        self.queue = []                 # list of (pattern, dx, dy, angle)
        self.cur = None; self.frames_left = 0; self.gap = 3

    def present(self): return True
    def open(self): self.ready = True
    def ensure(self): pass
    def safe(self, fn, *a): return fn(*a)

    def touch(self, pat, dx=0, dy=0, ang=0):
        if not self.queue and self.frames_left == 0:
            self.gap = max(self.gap, 6)          # a person touches after the prompt, not mid-blank
        self.queue.append((pat, dx, dy, ang))

    def grab(self):
        noise = self.rng.normal(0, 2.0, (112, 112)).astype(np.float32)
        if self.frames_left > 0:
            self.frames_left -= 1
            return self.base + self.cur + noise
        if self.gap > 0 or not self.queue:
            self.gap -= 1
            return self.base + noise
        pat, dx, dy, ang = self.queue.pop(0)
        M = cv2.getRotationMatrix2D((200, 200), ang, 1.0); M[:, 2] += [dx, dy]
        self.cur = cv2.warpAffine(pat.astype(np.float32), M, (400, 400))[144:256, 144:256]
        self.frames_left = 8; self.gap = 6       # a person lifts for a moment between touches
        return self.base + self.cur + noise


def other_texture(seed, N=400):
    """Impostor: a smooth random ridge-like texture unrelated to pattern() (a different 'finger')."""
    r = np.random.default_rng(seed)
    f = cv2.GaussianBlur(r.normal(0, 1, (N, N)).astype(np.float32), (0, 0), 3.0)
    return 28.0 * f / (f.std() + 1e-6)          # same contrast as pattern() (std ~28)


A, B = pattern(7), other_texture(99)
C = pattern(23)              # a second finger of the same user (coverage >= 0.69, unlike A)
ENROLL_POSES = [(0, 0, 0), (15, 0, 5), (-15, 5, -5), (0, 15, 8), (5, -15, -8), (20, 20, 0),
                (-20, -10, 3), (10, -5, -3), (8, 8, 2), (-8, 8, -2)]
SMALL_REGIONS = [('center', 'c', 5), ('upper_right', 'ur', 5)]

results = []
def check(name, cond):
    results.append((name, bool(cond))); print('  %-60s %s' % (name, 'PASS' if cond else 'FAIL'))


class MockVirtualHID:
    def __init__(self, ready=True, installed=True, locked=True, secure_input=True, verified_target=True):
        self.ready = ready
        self.installed = installed
        self.locked = locked
        self.secure_input = secure_input
        self.verified_target = verified_target
        self.typed = []

    def status(self, force=False):
        return {
            'vhid_installed': self.installed,
            'vhid_ready': self.ready,
            'vhid_reason': 'ready' if self.ready else ('not_installed' if not self.installed else 'not_ready'),
        }

    def is_ready(self):
        return self.ready

    def type_secret(self, secret, press_enter=True, clear_first=False, uid=None, layout_id=None, caps=None):
        self.typed.append((secret, press_enter, clear_first))
        return True

    def is_screen_locked(self, uid=None):
        return self.locked

    def is_secure_input(self, uid=None):
        return self.secure_input

    def is_verified_secure_target(self, uid=None):
        return self.verified_target


def run():
    tmp = tempfile.mkdtemp(prefix='yogafp-test-')
    store = core.Store(tmp, system_keychain=False, key_bytes=os.urandom(32))
    fs = FakeSensor()
    mock_vhid = MockVirtualHID(ready=True, installed=True, locked=True, secure_input=True)
    d = daemon.Daemon(store=store, sensor=fs, vhid=mock_vhid,
                      password_verifier=lambda uid, pw: uid == me and pw == 'correct-horse-battery',
                      caller_verifier=lambda c, p: True)
    d.login_time = lambda uid: time.time()          # pretend the user just logged in with their password
    core.REGIONS[:] = SMALL_REGIONS
    me = os.getuid()
    events = []
    emit = events.append
    never = lambda: False

    def call(req, caller):
        try:
            return {'ok': True, **(d.handle(req, caller, emit, never) or {})}
        except core.FPError as e:
            return {'ok': False, 'error': str(e)}

    r = call({'op': 'status'}, me)
    check('status works for a user, not enrolled', r['ok'] and r['enrolled'] is False)
    r = call({'op': 'enroll'}, me)
    check('user cannot do first enrollment without a grant', not r['ok'] and 'administrator' in r['error'])
    r = call({'op': 'grant_enroll'}, me)
    check('user cannot grant themselves', not r['ok'])
    r = call({'op': 'status', 'uid': 0}, me)
    check('user cannot query another uid', not r['ok'])

    r = call({'op': 'grant_enroll', 'uid': me}, 0)
    check('root can grant enrollment', r['ok'])
    for p in ENROLL_POSES + ENROLL_POSES: fs.touch(A, *p)      # spares, like a user retrying partial touches
    r = call({'op': 'enroll'}, me)
    check('granted user enrolls (%s)' % (r.get('samples') or r.get('error')), r['ok'] and r['samples'] == 10)
    fs.queue.clear()
    check('template file is 0600', oct(os.stat(store.path(me)).st_mode & 0o777) == '0o600')
    check('enroll emitted region prompts', any(e.get('region') == 'upper_right' for e in events))
    check('no event carries pixel data', all(len(json.dumps(e)) < 400 for e in events))

    r = call({'op': 'enroll', }, me)          # no grant left, no finger -> must not succeed
    check('grant is single-use (re-enroll needs finger confirm)', not r['ok'])
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear()

    fs.touch(A, 7, 3, 2)
    r = call({'op': 'verify'}, me)
    check('genuine verify matches (%s)' % r, r['ok'] and r['match'])
    fs.touch(B, 0, 0, 0); fs.grab(); fs.frames_left = 200       # finger resting when verify starts
    fs.touch(A, -6, 4, 3)
    import threading as _t
    tm = _t.Timer(1.0, lambda: setattr(fs, 'frames_left', 0)); tm.start()  # user lifts after 1 s
    r = call({'op': 'verify'}, me)
    check('resting finger at start is not taken as blank (%s)' % r, r['ok'] and r['match'])
    tm.cancel(); tm.join(); fs.frames_left = 0; fs.queue.clear(); fs.gap = 0
    fs.touch(B, 0, 0, 0); fs.touch(B, 10, 5, 3); fs.touch(B, -8, 12, -4)
    r = call({'op': 'verify', 'tries': 3}, me)
    check('impostor verify rejected after 3 tries (%s)' % r, r['ok'] and not r['match'] and r['reason'] == 'nomatch')

    r = call({'op': 'verify', 'uid': me}, 0)    # root (PAM) verifying for a uid: needs touches
    fs.queue.clear()
    for _ in range(2): fs.touch(B, 0, 0, 0)
    r = call({'op': 'verify', 'uid': me, 'tries': 2, 'timeout': 2}, 0)
    check('5 failures in window -> locked out', d.rate_limited(me))
    r = call({'op': 'verify', 'uid': me}, 0)
    check('locked-out uid is refused', not r['ok'] and 'too many' in r['error'])
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear(); fs.queue.clear()

    # PAM-style verify (root, service=sudo) mirrored to the user's watcher; user may cancel
    import threading as _th
    got, other_got = [], []
    stop = {'v': False}
    def watcher(caller, sink):
        try: d.handle({'op': 'watch'}, caller, sink.append, lambda: stop['v'])
        except core.FPError: pass
    w1 = _th.Thread(target=watcher, args=(me, got)); w1.start()
    w2 = _th.Thread(target=watcher, args=(me + 7, other_got)); w2.start()
    time.sleep(0.3)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 5, 5, 1)
    r = call({'op': 'verify', 'uid': me, 'service': 'sudo'}, 0)
    check('PAM verify for sudo matches (%s)' % r, r['ok'] and r['match'])
    kinds = [e.get('event') for e in got]
    check('watcher saw auth_start..matched..auth_end %s' % kinds, kinds[:2] == ['watching', 'auth_start'] and 'matched' in kinds and kinds[-1] == 'auth_end')
    auth_ids = {e.get('auth_id') for e in got if e.get('auth') == 'sudo'}
    check('all PAM watch events share a single auth_id (%s)' % auth_ids, len(auth_ids) == 1 and next(iter(auth_ids)) is not None)
    check('status reports auth_active=False after verify', not call({'op': 'status'}, me)['auth_active'])
    check('other user\'s watcher saw nothing of it', [e.get('event') for e in other_got] == ['watching'])
    # cancel: start a PAM verify with no finger, check status auth_active + late watcher, then cancel from the user
    fs.queue.clear()
    res = {}
    t = _th.Thread(target=lambda: res.update(call({'op': 'verify', 'uid': me, 'service': 'sudo', 'timeout': 8}, 0)))
    t.start(); time.sleep(1.0)
    st_live = call({'op': 'status'}, me)
    check('status reports auth_active=True with auth_id during live sudo',
          st_live['auth_active'] and st_live['auth_service'] == 'sudo' and st_live['auth_id'] is not None)
    late_got, late_stop = [], {'v': False}
    w_late = _th.Thread(target=lambda: d.handle({'op': 'watch'}, me, late_got.append, lambda: late_stop['v']))
    w_late.start(); time.sleep(0.25)
    check('late watcher joining mid-auth immediately sees auth_start',
          [e.get('event') for e in late_got[:2]] == ['watching', 'auth_start'] and late_got[1].get('auth_id') == st_live['auth_id'])
    r_other = call({'op': 'cancel_auth'}, me + 7)
    r_me = call({'op': 'cancel_auth'}, me)
    t.join(10)
    late_stop['v'] = True; w_late.join(2)
    check('another user cannot cancel', r_other['ok'] and not r_other['cancelled'])
    check('user cancel ends sudo verify -> password (%s)' % res.get('error'), not res.get('ok') and 'password' in res.get('error', ''))
    stop['v'] = True; w1.join(2); w2.join(2)
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear()

    # threshold config: root only, bounded, read live
    r = call({'op': 'set_threshold', 'threshold': 20}, me)
    check('user cannot change the threshold', not r['ok'])
    r = call({'op': 'set_threshold', 'threshold': 5}, 0)
    check('threshold below minimum is rejected', not r['ok'])
    r = call({'op': 'set_threshold', 'threshold': 22}, 0)
    st = call({'op': 'status'}, me)
    check('root sets threshold; status reports it (%s)' % st.get('threshold'), r['ok'] and st['threshold'] == 22)
    check('config.json is 0600', oct(os.stat(d.config_path()).st_mode & 0o777) == '0o600')
    r = call({'op': 'set_threshold', 'method': 'mosaic', 'threshold': 9}, 0)
    check('mosaic method accepts threshold 9 (%s)' % r, r['ok'] and call({'op': 'status'}, me)['threshold'] == 9)
    r = call({'op': 'set_threshold', 'method': 'best'}, 0)
    check('switching back to best raises threshold to its floor', r['ok'] and r['threshold'] == core.THRESHOLD_MIN['best'])
    os.remove(d.config_path())
    check('default threshold when no config', call({'op': 'status'}, me)['threshold'] == core.THRESHOLD)

    # adaptive enrollment (thresholds scaled for synthetic patterns)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; d.locked_until.clear(); d.fails.clear(); d.password_required.clear()
    s0, ne0 = store.load_full(me)
    saved = (core.ADAPT_FACTOR, core.ADAPT_NOVEL_MAX, core.ADAPT_MAX_LEARNED)
    core.ADAPT_FACTOR, core.ADAPT_NOVEL_MAX, core.ADAPT_MAX_LEARNED = 1.0, 10.0, 2
    fs.touch(A, 9, -4, 4)
    r = call({'op': 'verify'}, me)
    s1, ne1 = store.load_full(me)
    check('strong match teaches the template (%d -> %d, guided %d)' % (len(s0), len(s1), ne1),
          r['match'] and len(s1) == len(s0) + 1 and ne1 == ne0)
    fs.touch(B, 0, 0, 0); fs.touch(B, 4, 4, 0); fs.touch(B, -4, 3, 0)
    call({'op': 'verify'}, me)
    check('other finger never teaches the template', len(store.load(me)) == len(s1))
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear()
    fs.touch(A, -7, 6, -3)
    call({'op': 'test', 'tries': 1}, me)
    check('test runs never teach the template', len(store.load(me)) == len(s1))
    for p in [(3, 9, 2), (-9, -3, 5), (6, 6, -4)]:
        fs.touch(A, *p); call({'op': 'verify'}, me)
    s2, ne2 = store.load_full(me)
    check('learned samples capped, guided preserved (%d total, guided %d)' % (len(s2), ne2),
          ne2 == ne0 and len(s2) <= ne0 + core.ADAPT_MAX_LEARNED and
          all(np.array_equal(a[0], b[0]) for a, b in zip(s2[:ne0], s0[:ne0])))
    core.ADAPT_FACTOR = 100.0
    n_before = len(store.load(me)); fs.touch(A, 2, 2, 1); call({'op': 'verify'}, me)
    check('ordinary (non-certain) match does not teach', len(store.load(me)) == n_before)
    core.ADAPT_FACTOR, core.ADAPT_NOVEL_MAX, core.ADAPT_MAX_LEARNED = saved
    store.save(me, s0[:ne0], n_enrolled=ne0)
    # legacy file without n_enrolled still loads (all samples count as guided)
    import io as _io
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM as _G
    buf = _io.BytesIO(); np.savez(buf, kp0=s0[0][0], de0=s0[0][1]); n_ = os.urandom(12)
    open(store.path(other := me + 3), 'wb').write(n_ + _G(store.key()).encrypt(n_, buf.getvalue(), core.AAD + b':%d' % other))
    ls, lne = store.load_full(other)
    check('legacy template (no n_enrolled) loads', len(ls) == 1 and lne == 1)
    os.remove(store.path(other))

    # one-time match proofs for the authorization plugin (nonce)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; d.locked_until.clear(); d.fails.clear(); d.password_required.clear()
    nonce = os.urandom(16).hex()
    fs.touch(A, 6, -2, 2)
    r = call({'op': 'verify', 'nonce': nonce}, me)
    check('user verify with nonce matches (%s)' % r.get('reason'), r['ok'] and r['match'])
    r = call({'op': 'consume_match', 'nonce': nonce, 'uid': me}, me)
    check('non-root cannot consume a match proof', not r['ok'])
    r = call({'op': 'consume_match', 'nonce': nonce, 'uid': me + 1}, 0)
    check('match proof for the wrong uid is rejected', r['ok'] and not r['valid'])
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
    fs.touch(A, 6, -2, 2); n2 = os.urandom(16).hex()
    rv = call({'op': 'verify', 'nonce': n2}, me)
    r = call({'op': 'consume_match', 'nonce': n2, 'uid': me}, 0)
    check('root consumes a real match proof once (verify: %s)' % rv.get('reason'), rv.get('match') and r['ok'] and r['valid'])
    r = call({'op': 'consume_match', 'nonce': n2, 'uid': me}, 0)
    check('a match proof cannot be reused', r['ok'] and not r['valid'])
    n3 = os.urandom(16).hex(); d.record_match(n3, me); d.matches[n3] = (me, time.time() - 120)
    r = call({'op': 'consume_match', 'nonce': n3, 'uid': me}, 0)
    check('an expired match proof is rejected', r['ok'] and not r['valid'])

    # Root Credential Vault (CredStore): OpenDirectory check, AAD binding, tamper, 48h window refresh, root-only consume
    check('status starts with has_unlock_cred=False', not call({'op': 'status'}, me)['has_unlock_cred'])
    r = call({'op': 'set_cred', 'password': 'wrong-password'}, me)
    check('set_cred rejects wrong account password', not r['ok'] and 'incorrect' in r['error'])
    d.login_time = lambda uid: time.time() - 49 * 3600
    d.password_at.pop(me, None)
    d.password_required.add(me)
    r = call({'op': 'set_cred', 'password': 'correct-horse-battery'}, me)
    check('set_cred accepts valid password and saves', r['ok'] and r['saved'] and d.creds.has(me))
    check('set_cred refreshes 48h window and clears password_required', d.policy_block(me) is None)
    check('cred file is 0600', oct(os.stat(d.creds.path(me)).st_mode & 0o777) == '0o600')
    check('status reports has_unlock_cred=True', call({'op': 'status'}, me)['has_unlock_cred'])
    # CredStore AAD uid-binding & tamper rejection
    cred_other = me + 1
    os.makedirs(os.path.dirname(d.creds.path(cred_other)), exist_ok=True)
    open(d.creds.path(cred_other), 'wb').write(open(d.creds.path(me), 'rb').read())
    try:
        d.creds.load(cred_other); cred_swapped = False
    except core.FPError:
        cred_swapped = True
    check('unlock cred copied to another uid fails authentication', cred_swapped)
    raw_cred = bytearray(open(d.creds.path(me), 'rb').read())
    raw_cred[-1] ^= 0xff
    open(d.creds.path(cred_other), 'wb').write(raw_cred)
    try:
        d.creds.load(cred_other); cred_tampered = False
    except core.FPError:
        cred_tampered = True
    check('tampered unlock cred ciphertext fails authentication', cred_tampered)
    os.remove(d.creds.path(cred_other))
    d.login_time = lambda uid: time.time()
    # consume_match with include_cred=True
    n_cred = os.urandom(16).hex()
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    rv_cred = call({'op': 'verify', 'nonce': n_cred}, me)
    r_nonroot = call({'op': 'consume_match', 'nonce': n_cred, 'uid': me, 'include_cred': True}, me)
    check('non-root cannot consume_match with include_cred', not r_nonroot['ok'])
    r_root_cred = call({'op': 'consume_match', 'nonce': n_cred, 'uid': me, 'include_cred': True}, 0)
    check('root consumes match + unlock cred once',
          rv_cred.get('match') and r_root_cred['ok'] and r_root_cred['valid']
          and r_root_cred.get('password') == 'correct-horse-battery')
    r_reuse = call({'op': 'consume_match', 'nonce': n_cred, 'uid': me, 'include_cred': True}, 0)
    check('consume_match with include_cred cannot be reused', r_reuse['ok'] and not r_reuse['valid'] and 'password' not in r_reuse)
    r = call({'op': 'clear_cred'}, me)
    check('clear_cred deletes unlock credential', r['ok'] and r['cleared'] and not d.creds.has(me))

    # Virtual HID (yogafp-vhid --dry-run keymap & Caps Lock compensation + unlock_type op)
    import subprocess as _sp
    vhid_bin = os.path.join(ROOT, 'vhid', 'yogafp-vhid')
    if os.path.isfile(vhid_bin):
        all_ascii = ''.join(chr(c) for c in range(0x20, 0x7f))
        dr = _sp.run([vhid_bin, '--type', '--enter', '--caps=0', '--dry-run'],
                     input=all_ascii.encode('utf-8'), capture_output=True)
        evs = json.loads(dr.stdout.decode('utf-8')) if dr.returncode == 0 else []
        check('yogafp-vhid maps all 95 printable ASCII chars + Enter', dr.returncode == 0 and len(evs) == 96 and evs[-1] == [0, 40])
        dr_caps = _sp.run([vhid_bin, '--type', '--caps=1', '--dry-run'],
                          input=b'aA1!', capture_output=True)
        evs_caps = json.loads(dr_caps.stdout.decode('utf-8')) if dr_caps.returncode == 0 else []
        check('yogafp-vhid compensates Caps Lock for letters only',
              dr_caps.returncode == 0 and evs_caps == [[2, 4], [0, 4], [0, 30], [2, 30]])
        sec_r = _sp.run([vhid_bin, '--is-secure-input'], capture_output=True)
        check('yogafp-vhid --is-secure-input exits cleanly (0 or 1)', sec_r.returncode in (0, 1))
        vt_r = _sp.run([vhid_bin, '--verify-secure-target'], capture_output=True)
        check('yogafp-vhid --verify-secure-target exits cleanly (0 or 1)', vt_r.returncode in (0, 1))
        li_r = _sp.run([vhid_bin, '--layout-info'], capture_output=True)
        li_obj = json.loads((li_r.stdout or b'{}').decode('utf-8')) if li_r.returncode == 0 else {}
        check('yogafp-vhid --layout-info returns layout_id and caps JSON',
              li_r.returncode == 0 and isinstance(li_obj.get('layout_id'), str) and li_obj.get('caps') in (0, 1))
        la_r = _sp.run([vhid_bin, '--type', '--layout', 'com.apple.keylayout.LatinAmerican', '--kbd-type', '40', '--caps=0', '--dry-run'],
                       input='@-_ñÑ'.encode('utf-8'), capture_output=True)
        la_evs = json.loads(la_r.stdout.decode('utf-8')) if la_r.returncode == 0 else []
        check('yogafp-vhid translates Latin American layout symbols & ñ/Ñ accurately',
              la_r.returncode == 0 and la_evs == [[4, 20], [0, 56], [2, 56], [0, 51], [2, 51]])
        la_dead = _sp.run([vhid_bin, '--type', '--layout', 'Latin American', '--kbd-type', '40', '--caps=0', '--dry-run'],
                          input='á'.encode('utf-8'), capture_output=True)
        dead_evs = json.loads(la_dead.stdout.decode('utf-8')) if la_dead.returncode == 0 else []
        check('yogafp-vhid resolves localized layout names & 2-key dead-key accents (á)',
              la_dead.returncode == 0 and len(dead_evs) == 2 and dead_evs[1] == [0, 4])
        la_caps = _sp.run([vhid_bin, '--type', '--layout', 'com.apple.keylayout.LatinAmerican', '--kbd-type', '40', '--caps=1', '--dry-run'],
                          input='aAñÑ1'.encode('utf-8'), capture_output=True)
        lac_evs = json.loads(la_caps.stdout.decode('utf-8')) if la_caps.returncode == 0 else []
        check('yogafp-vhid compensates Caps Lock for layout letters/ñ while preserving digits',
              la_caps.returncode == 0 and lac_evs == [[0, 57], [0, 4], [2, 4], [0, 51], [2, 51], [0, 30], [0, 57]])
        us_r = _sp.run([vhid_bin, '--type', '--layout', 'com.apple.keylayout.US', '--kbd-type', '40', '--caps=0', '--enter', '--dry-run'],
                       input=all_ascii.encode('utf-8'), capture_output=True)
        us_evs = json.loads(us_r.stdout.decode('utf-8')) if us_r.returncode == 0 else []
        check('yogafp-vhid translates all 95 printable ASCII chars on US TIS layout + Enter',
              us_r.returncode == 0 and len(us_evs) == 96 and us_evs[-1] == [0, 40])
        srv_r = _sp.run([vhid_bin, '--serve', '--socket', os.path.join(tmp, 'missing-vhid.sock')],
                        input=b'STATUS\nQUIT\n', capture_output=True, timeout=5.0)
        srv_st = json.loads((srv_r.stdout or b'{}').decode('utf-8').splitlines()[0]) if srv_r.returncode == 0 else {}
        check('yogafp-vhid --serve reports disconnected on missing socket and exits on QUIT',
              srv_r.returncode == 0 and srv_st.get('connected') is False and srv_st.get('keyboard_ready') is False)

    # VirtualHID persistent --serve bridge (single child PID reused, crash recovery, clean close)
    mock_srv = os.path.join(tmp, 'mock-vhid-serve.py')
    mock_sock = os.path.join(tmp, 'mock-vhid.sock')
    open(mock_sock, 'wb').close()
    open(mock_srv, 'w').write(f'''#!{sys.executable}
import sys, os, json
if '--layout-info' in sys.argv:
    sys.stdout.write(json.dumps({{"layout_id": "com.apple.keylayout.US", "caps": 0}}) + "\\n")
    sys.exit(0)
pid = os.getpid()
while True:
    line = sys.stdin.buffer.readline()
    if not line:
        break
    cmd = line.decode('utf-8').strip()
    if cmd == 'STATUS':
        sys.stdout.write(json.dumps({{"connected": True, "driver_activated": True, "driver_connected": True, "version_mismatched": False, "keyboard_ready": True, "pid": pid}}) + "\\n")
        sys.stdout.flush()
    elif cmd.startswith('TYPE '):
        parts = cmd.split()
        ent, clr, caps, slen = parts[1:5]
        sec = sys.stdin.buffer.read(int(slen))
        sys.stdout.write(json.dumps({{"ok": len(sec) == int(slen), "pid": pid, "len": len(sec), "enter": int(ent), "clear": int(clr)}}) + "\\n")
        sys.stdout.flush()
    elif cmd == 'QUIT':
        break
''')
    os.chmod(mock_srv, 0o700)
    pv = vhid.VirtualHID(helper_path=mock_srv, sock_path=mock_sock, use_serve=True)
    st1 = pv.status(force=True)
    pid1 = pv._proc.pid if pv._proc else None
    st2 = pv.status(force=True)
    pid2 = pv._proc.pid if pv._proc else None
    typed_ok = pv.type_secret('abc', press_enter=True, clear_first=True)
    pid3 = pv._proc.pid if pv._proc else None
    check('VirtualHID persistent serve reuses a single process without flapping',
          st1['vhid_ready'] and st2['vhid_ready'] and typed_ok and pid1 is not None and pid1 == pid2 == pid3)
    li_lid, _, li_caps = pv.get_layout_info(uid=os.getuid(), fallback_layout='com.apple.keylayout.LatinAmerican', fallback_caps=0)
    check('get_layout_info honors GUI fallback_layout over root --layout-info',
          li_lid == 'com.apple.keylayout.LatinAmerican' and li_caps == 0)
    pv._proc.kill(); pv._proc.wait(timeout=2.0)
    st3 = pv.status(force=True)
    pid4 = pv._proc.pid if pv._proc else None
    check('VirtualHID persistent serve recovers automatically after worker exit',
          st3['vhid_ready'] and pid4 is not None and pid4 != pid1)
    proc_ref = pv._proc
    pv.close()
    check('VirtualHID close terminates persistent worker cleanly',
          pv._proc is None and proc_ref.poll() is not None)

    # unlock_type policy & VirtualHID dispatch
    mock_vhid.typed.clear()
    r = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('unlock_type refuses when no unlock cred is saved', not r['ok'] and 'no unlock credential' in r['error'])
    call({'op': 'set_cred', 'password': 'correct-horse-battery'}, me)
    mock_vhid.ready = False
    r = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('unlock_type refuses when Virtual HID is not ready', not r['ok'] and 'Virtual HID' in r['error'])
    mock_vhid.ready = True
    mock_vhid.locked = False
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
    for _ in range(3): fs.touch(B, 0, 0, 0)
    r = call({'op': 'unlock_type', 'service': 'passwords', 'tries': 3, 'timeout': 2}, me)
    check('unlock_type does not type on impostor', r['ok'] and not r['match'] and not r['typed'] and len(mock_vhid.typed) == 0)
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear(); fs.queue.clear()
    fs.touch(A, 6, -2, 2)
    r = call({'op': 'unlock_type', 'service': 'passwords', 'tries': 3, 'press_enter': True}, me)
    check('unlock_type verifies finger and emits secret via VirtualHID',
          r['ok'] and r['match'] and r['typed'] and mock_vhid.typed[-1] == ('correct-horse-battery', True, False))
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r = call({'op': 'unlock_type', 'service': 'touchfill', 'secret_override': 'vpn-secret!', 'press_enter': False}, me)
    check('unlock_type supports Touch Fill secret_override',
          r['ok'] and r['match'] and r['typed'] and mock_vhid.typed[-1] == ('vpn-secret!', False, False))

    # Lock Screen instant resting-finger capture + fail-CLOSED guards + caller verification + rate limits
    fs_ls = FakeSensor()
    fs_ls.touch(A, 5, -2, 1); fs_ls.gap = 0; fs_ls.grab(); fs_ls.frames_left = 200
    d_ls = daemon.Daemon(store=store, sensor=fs_ls, vhid=mock_vhid,
                         password_verifier=lambda uid, pw: uid == me and pw == 'correct-horse-battery',
                         caller_verifier=lambda c, p: True)
    d_ls.login_time = lambda uid: time.time()
    np.save(os.path.join(tmp, 'blank-ref.npy'), fs_ls.base.astype(np.float32))
    mock_vhid.typed.clear()
    mock_vhid.locked = False
    r_unlocked = d_ls.handle({'op': 'unlock_type', 'service': 'lockscreen', 'instant': True, 'clear_first': True}, me, emit, never)
    check('lockscreen safety guard aborts typing if already unlocked',
          r_unlocked['match'] and not r_unlocked['typed'] and r_unlocked['reason'] == 'not_locked' and len(mock_vhid.typed) == 0)
    mock_vhid.locked = None
    fs_ls.queue.clear(); fs_ls.frames_left = 0
    fs_ls.touch(A, 5, -2, 1); fs_ls.gap = 0; fs_ls.grab(); fs_ls.frames_left = 200
    r_unknown = d_ls.handle({'op': 'unlock_type', 'service': 'lockscreen', 'instant': True}, me, emit, never)
    check('lockscreen safety guard fails CLOSED if lock state is None',
          r_unknown['match'] and not r_unknown['typed'] and r_unknown['reason'] == 'not_locked' and len(mock_vhid.typed) == 0)
    mock_vhid.locked = True
    fs_ls.queue.clear(); fs_ls.frames_left = 0
    fs_ls.touch(A, 5, -2, 1); fs_ls.gap = 0; fs_ls.grab(); fs_ls.frames_left = 200
    r_locked = d_ls.handle({'op': 'unlock_type', 'service': 'lockscreen', 'instant': True, 'clear_first': True}, me, emit, never)
    check('lockscreen instant capture unlocks resting finger when locked',
          r_locked['match'] and r_locked['typed'] and mock_vhid.typed[-1] == ('correct-horse-battery', True, True))

    # Passwords fail-CLOSED Secure Input + Apple target + unlocked-screen guards & touchfill/caller verification
    mock_vhid.typed.clear()
    mock_vhid.locked = True
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r_pw_locked = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('passwords fails CLOSED while screen is locked',
          r_pw_locked['ok'] and r_pw_locked['match'] and not r_pw_locked['typed'] and r_pw_locked['reason'] == 'screen_locked' and len(mock_vhid.typed) == 0)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r_tf_locked = call({'op': 'unlock_type', 'service': 'touchfill', 'secret_override': 'vpn-secret!'}, me)
    check('touchfill fails CLOSED while screen is locked',
          r_tf_locked['ok'] and r_tf_locked['match'] and not r_tf_locked['typed'] and r_tf_locked['reason'] == 'screen_locked' and len(mock_vhid.typed) == 0)
    mock_vhid.locked = False
    mock_vhid.secure_input = False
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r_unsec = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('passwords fails CLOSED when Secure Input is inactive',
          r_unsec['ok'] and r_unsec['match'] and not r_unsec['typed'] and r_unsec['reason'] == 'not_secure_input' and len(mock_vhid.typed) == 0)
    mock_vhid.secure_input = None
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r_unsec_none = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('passwords fails CLOSED when Secure Input state is None',
          r_unsec_none['ok'] and r_unsec_none['match'] and not r_unsec_none['typed'] and len(mock_vhid.typed) == 0)
    mock_vhid.secure_input = True
    mock_vhid.verified_target = False
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r_bad_target = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('passwords fails CLOSED when frontmost Secure Input process is not Apple-signed',
          r_bad_target['ok'] and r_bad_target['match'] and not r_bad_target['typed'] and r_bad_target['reason'] == 'not_secure_target' and len(mock_vhid.typed) == 0)
    mock_vhid.verified_target = None
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r_none_target = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('passwords fails CLOSED when Apple target verification is None',
          r_none_target['ok'] and r_none_target['match'] and not r_none_target['typed'] and r_none_target['reason'] == 'not_secure_target' and len(mock_vhid.typed) == 0)
    mock_vhid.verified_target = True
    r_tf_no_ov = call({'op': 'unlock_type', 'service': 'touchfill'}, me)
    check('touchfill without secret_override cannot release root cred',
          not r_tf_no_ov['ok'] and 'secret_override' in r_tf_no_ov['error'])
    d.caller_verifier = lambda c, p: False
    r_unauth = call({'op': 'unlock_type', 'service': 'passwords'}, me)
    check('unlock_type rejects untrusted caller process',
          not r_unauth['ok'] and 'unauthorized caller' in r_unauth['error'])
    r_unauth_sc = call({'op': 'set_cred', 'password': 'correct-horse-battery'}, me)
    check('set_cred rejects untrusted caller process',
          not r_unauth_sc['ok'] and 'unauthorized caller' in r_unauth_sc['error'])
    r_unauth_cc = call({'op': 'clear_cred'}, me)
    check('clear_cred rejects untrusted caller process',
          not r_unauth_cc['ok'] and 'unauthorized caller' in r_unauth_cc['error'])
    check('cs_flags_trusted requires valid runtime/restrict and blocks debugged',
          daemon.cs_flags_trusted(daemon.CS_VALID | daemon.CS_RUNTIME)
          and not daemon.cs_flags_trusted(daemon.CS_VALID)
          and not daemon.cs_flags_trusted(daemon.CS_RUNTIME)
          and not daemon.cs_flags_trusted(daemon.CS_VALID | daemon.CS_RUNTIME | daemon.CS_DEBUGGED)
          and not daemon.cs_flags_trusted(None))
    d.caller_verifier = lambda c, p: True

    # set_cred rate limiting & strict finger name validation
    d.cred_fails.clear(); d.cred_locked_until.clear()
    for _ in range(5):
        call({'op': 'set_cred', 'password': 'wrong'}, me)
    r_cred_lock = call({'op': 'set_cred', 'password': 'correct-horse-battery'}, me)
    check('set_cred locks out after 5 wrong password attempts',
          not r_cred_lock['ok'] and 'too many' in r_cred_lock['error'])
    d.cred_fails.clear(); d.cred_locked_until.clear()
    r_bad_finger = call({'op': 'add_finger', 'finger': 'bad"quote'}, me)
    check('finger name rejects quotes and JSON control characters', not r_bad_finger['ok'])

    call({'op': 'clear_cred'}, me)
    mock_vhid.typed.clear()
    r = call({'op': 'verify', 'nonce': 'not-hex!'}, me)
    check('malformed nonce is refused', not r['ok'])
    fs.touch(B, 0, 0, 0); fs.touch(B, 4, 4, 0); fs.touch(B, -4, 3, 0); n4 = os.urandom(16).hex()
    call({'op': 'verify', 'nonce': n4}, me)
    check('no proof is recorded for a failed verify', n4 not in d.matches)
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear(); fs.queue.clear()

    # password policy, as Touch ID: 48 h without a password, or 5 failures -> password required once
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
    real_login = d.login_time
    d.login_time = lambda uid: time.time() - 49 * 3600
    d.password_at.pop(me, None)
    fs.touch(A, 6, -2, 2)
    r = call({'op': 'verify'}, me)
    check('fingerprint refused after 48 h without a password', not r['ok'] and '48 hours' in r['error'])
    r = call({'op': 'password_ok'}, me)
    check('a user cannot claim a password authentication', not r['ok'])
    r = call({'op': 'password_ok', 'uid': me}, 0)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r2 = call({'op': 'verify'}, me)
    check('a recorded password re-enables the fingerprint (%s)' % r2.get('reason', r2.get('error')), r['ok'] and r2.get('match'))
    d.login_time = real_login
    st = call({'op': 'status'}, me)
    check('status reports no password needed', st['password_needed'] is None)
    for _ in range(4):                               # fresh impostor touches per attempt until 5 failures
        if me in d.password_required:
            break
        fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
        for _ in range(3): fs.touch(B, 0, 0, 0)
        call({'op': 'verify', 'tries': 3, 'timeout': 3}, me); d.locked_until.clear()
    check('5 failed attempts require the password', me in d.password_required)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r = call({'op': 'verify'}, me)
    check('...even for the right finger, until the password is used', not r['ok'] and 'failed fingerprint' in r['error'])
    call({'op': 'password_ok', 'uid': me}, 0)
    check('password clears the requirement', me not in d.password_required)
    fs.queue.clear(); d.locked_until.clear(); d.fails.clear()

    # multiple fingers per account (named, max 3)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; d.locked_until.clear(); d.fails.clear(); d.password_required.clear()
    st = call({'op': 'status'}, me)
    check('existing enrollment is listed as one finger (%s)' % st.get('fingers'), st['fingers'] == [core.DEFAULT_FINGER])
    r = call({'op': 'add_finger'}, me)
    check('add_finger needs a name', not r['ok'])
    r = call({'op': 'add_finger', 'finger': core.DEFAULT_FINGER}, me)
    check('duplicate finger name refused', not r['ok'] and 'already' in r['error'])
    fs.touch(B, 0, 0, 0); fs.touch(B, 3, 3, 0); fs.touch(B, -3, 2, 0)
    r = call({'op': 'add_finger', 'finger': 'Left index'}, me)
    check('adding a finger without a confirming enrolled finger is refused', not r['ok'])
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear()
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
    fs.touch(A, 6, -2, 2)                                          # confirm with Finger 1 ...
    for p in ENROLL_POSES * 3: fs.touch(C, *p)                     # ... then enroll the new finger (spares)
    r = call({'op': 'add_finger', 'finger': 'Left index'}, me)
    check('second finger enrolled after confirmation (%s)' % (r.get('fingers') or r.get('error')),
          r['ok'] and r['fingers'] == [core.DEFAULT_FINGER, 'Left index'])
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
    fs.touch(C, 7, 3, 2)
    r = call({'op': 'verify'}, me)
    check('the second finger is recognized and named', r['ok'] and r['match'] and r.get('finger') == 'Left index')
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
    fs.touch(A, 6, -2, 2)
    r = call({'op': 'verify'}, me)
    check('the first finger still works and is named', r['ok'] and r['match'] and r.get('finger') == core.DEFAULT_FINGER)
    # status metadata cache avoids decrypting templates on repeated status calls
    st_a = call({'op': 'status'}, me)
    load_calls = {'n': 0}
    orig_load_meta = store.load_meta
    def counting_load_meta(u):
        load_calls['n'] += 1
        return orig_load_meta(u)
    store.load_meta = counting_load_meta
    st_b = call({'op': 'status'}, me)
    store.load_meta = orig_load_meta
    check('status caches finger metadata (0 extra decrypts)', load_calls['n'] == 0 and len(st_b.get('finger_details', [])) == 2)
    check('status exposes history entries', len(st_b.get('history', [])) > 0)
    # rename a finger (needs a confirming finger)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r = call({'op': 'rename_finger', 'finger': 'Left index', 'new_name': 'Left thumb'}, me)
    check('rename_finger updates label (%s)' % r.get('fingers'), r['ok'] and r['fingers'] == [core.DEFAULT_FINGER, 'Left thumb'])
    r = call({'op': 'rename_finger', 'finger': 'Left thumb', 'new_name': core.DEFAULT_FINGER}, me)
    check('rename_finger refuses duplicate name', not r['ok'] and 'already' in r['error'])
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r = call({'op': 'rename_finger', 'finger': 'Left thumb', 'new_name': 'Left index'}, me)
    check('rename_finger restores label', r['ok'] and r['fingers'] == [core.DEFAULT_FINGER, 'Left index'])
    saved_max = core.MAX_FINGERS; core.MAX_FINGERS = 2
    r = call({'op': 'add_finger', 'finger': 'Thumb'}, me)
    check('finger limit enforced', not r['ok'] and 'at most' in r['error'])
    core.MAX_FINGERS = saved_max
    # adaptive learning credits the finger that matched
    sa = (core.ADAPT_FACTOR, core.ADAPT_NOVEL_MAX); core.ADAPT_FACTOR, core.ADAPT_NOVEL_MAX = 1.0, 10.0
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(C, -6, 4, 3)
    call({'op': 'verify'}, me)
    _, labs, gd = store.load_meta(me)
    check('learned area attributed to the matching finger', labs[-1] == 'Left index' and gd[-1] is False)
    core.ADAPT_FACTOR, core.ADAPT_NOVEL_MAX = sa
    # remove a finger (needs a confirming finger)
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0; fs.touch(A, 6, -2, 2)
    r = call({'op': 'remove_finger', 'finger': 'Left index'}, me)
    check('remove_finger removes only that finger (%s)' % r.get('fingers'), r['ok'] and r['fingers'] == [core.DEFAULT_FINGER])
    fs.queue.clear(); fs.frames_left = 0; fs.gap = 0
    for _ in range(3): fs.touch(C, 7, 3, 2)
    r = call({'op': 'verify', 'tries': 3, 'timeout': 3}, me)
    check('the removed finger no longer matches', r['ok'] and not r['match'])
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear(); fs.queue.clear()
    r = call({'op': 'remove_finger', 'finger': 'Nope'}, me)
    check('removing an unknown finger is refused', not r['ok'])

    # cross-uid template swap and wrong-key / tampered ciphertext must fail authentication
    other = me + 1
    os.makedirs(os.path.dirname(store.path(other)), exist_ok=True)
    open(store.path(other), 'wb').write(open(store.path(me), 'rb').read())
    try:
        store.load(other); swapped = False
    except core.FPError:
        swapped = True
    check('template copied to another uid fails authentication', swapped)
    os.remove(store.path(other))
    wrong_store = core.Store(tmp, system_keychain=False, key_bytes=os.urandom(32))
    try:
        wrong_store.load(me); wrong_key_rejected = False
    except core.FPError:
        wrong_key_rejected = True
    check('template decrypted with wrong key fails authentication', wrong_key_rejected)
    raw_blob = bytearray(open(store.path(me), 'rb').read())
    raw_blob[-1] ^= 0xff
    open(store.path(other), 'wb').write(raw_blob)
    try:
        store.load(other); tamper_rejected = False
    except core.FPError:
        tamper_rejected = True
    check('tampered template ciphertext fails authentication', tamper_rejected)
    os.remove(store.path(other))

    # busy lock
    d.lock.acquire()
    r = call({'op': 'verify'}, me)
    check('concurrent sensor op is refused as busy', not r['ok'] and 'busy' in r['error'])
    d.lock.release()

    # delete requires finger confirmation for a user
    fs.touch(B, 0, 0, 0); fs.touch(B, 3, 3, 0); fs.touch(B, -3, 2, 0)
    r = call({'op': 'delete'}, me)
    check('user delete refused without matching finger (%s, enrolled=%s)' % (r, store.enrolled(me)), not r['ok'] and store.enrolled(me))
    d.locked_until.clear(); d.fails.clear(); d.password_required.clear(); fs.queue.clear()
    fs.touch(A, 4, -6, 3)
    r = call({'op': 'delete'}, me)
    check('user delete allowed after matching finger (%s)' % r, r['ok'] and not store.enrolled(me))

    # end-to-end over a real UNIX socket with kernel peer credentials
    sock = os.path.join(tmp, 's.sock')
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); srv.bind(sock); srv.listen(2)
    def loop():
        while True:
            try: c, _ = srv.accept()
            except OSError: return
            threading.Thread(target=d.serve_conn, args=(c,), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    can_connect = True
    try:
        probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        probe.connect(sock)
        probe.close()
    except PermissionError:
        can_connect = False
    if can_connect:
        cli.SOCK = sock
        res = cli.call({'op': 'status'})
        check('socket round-trip; daemon sees our real uid', res['ok'] and res['uid'] == me)
        res = cli.call({'op': 'status', 'uid': 0})
        check('socket: spoofed uid in request is rejected', not res['ok'])
    else:
        def pair_call(req):
            sc, cc = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
            threading.Thread(target=d.serve_conn, args=(sc,), daemon=True).start()
            f = cc.makefile('rwb', buffering=0)
            f.write((json.dumps(req) + '\n').encode())
            out = {}
            for line in f:
                msg = json.loads(line)
                if msg.get('done'):
                    out = msg
                    break
            f.close(); cc.close()
            return out
        res = pair_call({'op': 'status'})
        check('socketpair round-trip; daemon sees our real uid', res['ok'] and res['uid'] == me)
        res = pair_call({'op': 'status', 'uid': 0})
        check('socketpair: spoofed uid in request is rejected', not res['ok'])
    srv.close()

    # a finger that lands gradually must be captured only once fully pressed
    class Ramp(FakeSensor):
        def __init__(self):
            super().__init__(); self.seq = [0] * 6 + [0.3, 0.5, 0.7, 0.85, 0.95] + [1.0] * 10 + [0] * 5; self.k = 0
            yy, xx = np.mgrid[0:112, 0:112]; self.fp = (40 * np.sin(xx / 3.0 + yy / 7.0)).astype(np.float32)
        def grab(self):
            a = self.seq[min(self.k, len(self.seq) - 1)]; self.k += 1
            return self.base + a * self.fp + self.rng.normal(0, 2, (112, 112)).astype(np.float32)
    rs = Ramp(); cp = core.Capture(rs, lambda e: None); cp.take_blank()
    dd = cp.wait_finger(5)
    check('landing finger captured only when fully pressed', dd is not None and np.std(dd) / np.std(rs.fp) > 0.95)

    # quick tap on fast verify path must return the peak frame instead of timing out
    class QuickTap(FakeSensor):
        def __init__(self):
            super().__init__(); self.seq = [0] * 4 + [1.0] + [0] * 6; self.k = 0
            yy, xx = np.mgrid[0:112, 0:112]; self.fp = (40 * np.sin(xx / 3.0 + yy / 7.0)).astype(np.float32)
        def grab(self):
            a = self.seq[min(self.k, len(self.seq) - 1)]; self.k += 1
            return self.base + a * self.fp + self.rng.normal(0, 2, (112, 112)).astype(np.float32)
    qt = QuickTap(); cp2 = core.Capture(qt, lambda e: None); cp2.take_blank()
    dd2 = cp2.wait_finger(5, fast=True)
    check('quick tap captured on fast verify path', dd2 is not None and np.std(dd2) / np.std(qt.fp) > 0.90)

    # fast verify blank path must not emit spurious "Keep your finger off the sensor" when sensor is already clear
    ref_file = os.path.join(tmp, 'fast-ref.npy')
    fs_clear = FakeSensor()
    ev_trusted = []
    core.Capture(fs_clear, ev_trusted.append, ref_path=ref_file).take_blank(trusted=True)
    ev_fast = []
    core.Capture(fs_clear, ev_fast.append, ref_path=ref_file).take_blank(trusted=False)
    check('trusted take_blank emits lift; clear fast verify take_blank does not',
          any(e.get('event') == 'lift' for e in ev_trusted) and not any(e.get('event') == 'lift' for e in ev_fast))

    store.delete_key()
    print('\n%d/%d passed' % (sum(ok for _, ok in results), len(results)))
    return all(ok for _, ok in results)


if __name__ == '__main__':
    sys.exit(0 if run() else 1)
