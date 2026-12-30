#!/usr/bin/env bash
# Exercises claudehop against a throwaway config dir with fake credentials.
# No network, no real Claude account, nothing outside $TMP is touched.
#
#   ./test/test-switch.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOP="$ROOT/claudehop.py"
TMP="$(mktemp -d -t claudehop-test-XXXXXX)"
trap 'rm -rf "$TMP" "$TMP.lock"' EXIT

export CLAUDE_CONFIG_DIR="$TMP"
export CLAUDE_ACCOUNTS_DIR="$TMP/accounts"
export CLAUDE_HOP_OFFLINE=1           # never call the API from tests
export CLAUDE_HOP_BACKEND=file        # the keychain section overrides this
export NO_COLOR=1
mkdir -p "$CLAUDE_ACCOUNTS_DIR" "$TMP/bin"

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  \033[31mFAIL\033[0m %s\n     %s\n' "$1" "$2"; }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "expected '$3', got '$2'"; }
yes_() { [ -n "$2" ] && ok "$1" || bad "$1" "${3:-empty}"; }

jget() { python3 -c "import json,sys;d=json.load(open(sys.argv[1]))
for k in sys.argv[2].split('.'):
    d = d[k] if isinstance(d,dict) else d
print(d)" "$1" "$2" 2>/dev/null; }

live_token() { jget "$TMP/.credentials.json" "claudeAiOauth.accessToken"; }
saved_token() { jget "$CLAUDE_ACCOUNTS_DIR/$1.json" "claudeAiOauth.accessToken"; }

seed() {
  rm -rf "$TMP"/.credentials.json "$TMP"/.credentials.json.bak "$CLAUDE_ACCOUNTS_DIR"
  mkdir -p "$CLAUDE_ACCOUNTS_DIR"
  cat > "$TMP/.credentials.json" <<'J'
{"mcpOAuth":{"vercel|x":{"accessToken":"vca_KEEPME"}},
 "claudeAiOauth":{"accessToken":"tok-A","refreshToken":"r-A","expiresAt":99999999999999,"subscriptionType":"max"}}
J
  chmod 600 "$TMP/.credentials.json"
  python3 - <<'PY'
import json, os
d = os.environ['CLAUDE_ACCOUNTS_DIR']
for n, t, u in (('alpha', 'tok-A', 'uuid-A'), ('beta', 'tok-B', 'uuid-B')):
    json.dump({"name": n, "email": f"{n}@x.com", "plan": "max", "accountUuid": u,
               "savedAt": "2026-01-02T03:04:05+0900",
               "claudeAiOauth": {"accessToken": t, "refreshToken": "r-" + n,
                                 "expiresAt": 99999999999999}},
              open(f"{d}/{n}.json", "w"))
PY
  chmod 600 "$CLAUDE_ACCOUNTS_DIR"/*.json
  echo alpha > "$CLAUDE_ACCOUNTS_DIR/active"
}

# Edit one field of a saved account's oauth block. For whichever account is
# active, the credential store is what the tool believes - Claude Code rewrites
# it every few hours - so a fixture that only touches the saved copy is not a
# state this tool can ever be in. Mirror it into the store as well.
poke() {  # poke <name> <field> <python expression>
  CH_N="$1" CH_F="$2" CH_V="$3" python3 - <<'PY'
import json, os, time  # noqa: F401  (time is for the caller's expression)
n, f = os.environ['CH_N'], os.environ['CH_F']
v = eval(os.environ['CH_V'])
d = os.environ['CLAUDE_ACCOUNTS_DIR']
prof = f"{d}/{n}.json"
p = json.load(open(prof))
p['claudeAiOauth'][f] = v
json.dump(p, open(prof, "w"))
if os.path.exists(f"{d}/active") and open(f"{d}/active").read().strip() == n:
    c = os.environ['CLAUDE_CONFIG_DIR'] + "/.credentials.json"
    doc = json.load(open(c))
    if doc.get('claudeAiOauth'):
        doc['claudeAiOauth'][f] = v
        json.dump(doc, open(c, "w"))
PY
}

echo "claudehop test suite"

# --- 1. a plain switch --------------------------------------------------------
seed
"$HOP" use beta >/dev/null 2>&1
is "switch loads the target credentials"   "$(live_token)" "tok-B"
is "mcpOAuth block survives the swap"      "$(jget "$TMP/.credentials.json" 'mcpOAuth.vercel|x.accessToken')" "vca_KEEPME"
is "active pointer follows the switch"     "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "beta"

# --- 2. Claude Code rotates the token, then we switch away --------------------
# The regression that mattered: the live token no longer equals anything on
# disk, so the profile must be identified by the pointer, not by token value.
python3 -c "
import json,os
p=os.environ['CLAUDE_CONFIG_DIR']+'/.credentials.json'; d=json.load(open(p))
d['claudeAiOauth']['accessToken']='tok-B-refreshed'; json.dump(d,open(p,'w'))"
"$HOP" use alpha >/dev/null 2>&1
is "rotated token is synced back to its profile" "$(saved_token beta)" "tok-B-refreshed"
is "switching back restores the rotated token"   "$( "$HOP" use beta >/dev/null 2>&1; live_token)" "tok-B-refreshed"
[ -z "$(ls "$CLAUDE_ACCOUNTS_DIR"/unsaved-*.json 2>/dev/null)" ] \
  && ok "no junk unsaved-* profile created" \
  || bad "no junk unsaved-* profile created" "found $(ls "$CLAUDE_ACCOUNTS_DIR"/unsaved-*.json)"

# --- 2b. hopping to the account you are already on, after a rotation ----------
# The saved copy is stale and the live token is the newer one. Loading the saved
# block and writing it back put the spent refresh token into the live store, and
# every further run flipped them again, so one run is the sharper check.
seed
python3 -c "
import json,os
p=os.environ['CLAUDE_CONFIG_DIR']+'/.credentials.json'; d=json.load(open(p))
d['claudeAiOauth']['accessToken']='tok-A-refreshed'; d['claudeAiOauth']['refreshToken']='r-A-refreshed'
json.dump(d,open(p,'w'))"
"$HOP" use alpha >/dev/null 2>&1
is "hopping to the current account keeps the rotated token"   "$(live_token)" "tok-A-refreshed"
is "...and its refresh token"  "$(jget "$TMP/.credentials.json" claudeAiOauth.refreshToken)" "r-A-refreshed"
is "...and brings the saved copy up to date"  "$(saved_token alpha)" "tok-A-refreshed"
is "...and keeps the mcpOAuth block"  "$(jget "$TMP/.credentials.json" 'mcpOAuth.vercel|x.accessToken')" "vca_KEEPME"

# --- 3. a login we do not recognise is stashed, never overwritten -------------
seed
python3 -c "
import json,os
p=os.environ['CLAUDE_CONFIG_DIR']+'/.credentials.json'; d=json.load(open(p))
d['claudeAiOauth']['accessToken']='tok-STRANGER'; json.dump(d,open(p,'w'))"
rm "$CLAUDE_ACCOUNTS_DIR/active"
"$HOP" use beta >/dev/null 2>&1
[ -n "$(grep -l tok-STRANGER "$CLAUDE_ACCOUNTS_DIR"/*.json 2>/dev/null)" ] \
  && ok "unknown login is stashed before being replaced" \
  || bad "unknown login is stashed before being replaced" "tok-STRANGER is gone"
is "alpha was not clobbered by the stash" "$(saved_token alpha)" "tok-A"

# --- 4. ergonomics ------------------------------------------------------------
seed
is "bare name is shorthand for use"  "$( "$HOP" beta >/dev/null 2>&1; live_token)" "tok-B"
"$HOP" use beta 2>/dev/null | grep -q "already on" && ok "re-switching is a no-op" || bad "re-switching is a no-op" "expected 'already on'"
"$HOP" use nope >/dev/null 2>&1; is "unknown account exits non-zero" "$?" "1"
"$HOP" list 2>/dev/null | grep -q '^\*  beta' && ok "list marks the active account" || bad "list marks the active account" "no * on beta"
is "active prints just the name"     "$("$HOP" active 2>/dev/null)" "beta"
"$HOP" --version | grep -q '^claudehop [0-9]' && ok "--version prints a version" || bad "--version prints a version" "$("$HOP" --version)"
"$HOP" list --bogus >/dev/null 2>&1; is "unknown option exits 2" "$?" "2"
"$HOP" save 'bad/name' -y >/dev/null 2>&1; is "a name with a slash is rejected" "$?" "1"
[ ! -e "$CLAUDE_ACCOUNTS_DIR/bad" ] && ok "a rejected name writes nothing" || bad "a rejected name writes nothing" "$(ls "$CLAUDE_ACCOUNTS_DIR")"
"$HOP" list 2>/dev/null | head -1 >/dev/null 2>&1; is "list survives a closed pipe" "$?" "0"

# --- 5. table layout ----------------------------------------------------------
# Colour codes inside a cell used to be counted as width, so an expired token
# knocked every later column out of line. The coloured cell lives in --long.
seed                                    # two rows, both with the same savedAt
poke alpha expiresAt 1000
strip_ansi() { python3 -c 'import re,sys;sys.stdout.write(re.sub("\033\\[[0-9;]*m","",sys.stdin.read()))'; }
saved_cols() {  # column where the SAVED cell starts, one number per data row
  # NO_COLOR is exported for the whole suite and _use_color() checks it before
  # CLICOLOR_FORCE, so it has to come off here or there is no colour to test.
  env -u NO_COLOR CLICOLOR_FORCE=1 "$HOP" list --long 2>/dev/null \
    | strip_ansi | tail -n +2 \
    | awk '{print match($0, /20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]/)}' | sort -u | tr '\n' ' '
}
[ "$(saved_cols | wc -w)" -eq 1 ] \
  && ok "columns line up even with colour in a cell" \
  || bad "columns line up even with colour in a cell" "SAVED starts at columns: $(saved_cols)"
env -u NO_COLOR CLICOLOR_FORCE=1 "$HOP" list --long 2>/dev/null | grep -q 'expired' \
  && ok "an expired token is called out" || bad "an expired token is called out" "no 'expired' in --long"
"$HOP" list 2>/dev/null | grep -q 'expired' \
  && bad "the plain listing stays free of token bookkeeping" "'expired' leaked into the default view" \
  || ok "the plain listing stays free of token bookkeeping"

# --- 6. json output -----------------------------------------------------------
seed
"$HOP" use beta >/dev/null 2>&1
out="$("$HOP" list --json 2>/dev/null)"
is "list --json reports the active account" "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["active"])')" "beta"
printf '%s' "$out" | grep -q 'tok-' && bad "json output leaks no tokens" "found a token in the JSON" || ok "json output leaks no tokens"
is "list --json is valid json" "$(printf '%s' "$out" | python3 -c 'import json,sys;json.load(sys.stdin);print("ok")')" "ok"

# --- 7. housekeeping ----------------------------------------------------------
seed
"$HOP" rename alpha one >/dev/null 2>&1
[ -f "$CLAUDE_ACCOUNTS_DIR/one.json" ] && [ ! -e "$CLAUDE_ACCOUNTS_DIR/alpha.json" ] && [ ! -e "$CLAUDE_ACCOUNTS_DIR/alpha.json.bak" ] \
  && ok "rename leaves no stale files" || bad "rename leaves no stale files" "$(ls "$CLAUDE_ACCOUNTS_DIR")"
is "rename moves the active pointer" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "one"
"$HOP" rm one -y >/dev/null 2>&1
[ ! -e "$CLAUDE_ACCOUNTS_DIR/one.json" ] && [ ! -e "$CLAUDE_ACCOUNTS_DIR/one.json.bak" ] \
  && ok "rm removes the profile and its backup" || bad "rm removes the profile and its backup" "$(ls "$CLAUDE_ACCOUNTS_DIR")"
[ ! -e "$CLAUDE_ACCOUNTS_DIR/active" ] \
  && ok "rm clears a pointer that named it" || bad "rm clears a pointer that named it" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")"

# --- 8. permissions -----------------------------------------------------------
seed
"$HOP" use beta >/dev/null 2>&1
mode() { python3 -c "import os,sys;print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])" "$1"; }
is "accounts dir is 700"      "$(mode "$CLAUDE_ACCOUNTS_DIR")" "700"
is "profiles are 600"         "$(mode "$CLAUDE_ACCOUNTS_DIR/beta.json")" "600"
is "credentials stay 600"     "$(mode "$TMP/.credentials.json")" "600"
# `find -perm /077` is GNU-only, so ask python instead.
loose="$(python3 -c "
import os, sys
bad = []
for root, _, files in os.walk(sys.argv[1]):
    for f in files:
        if f.endswith('.bak'):
            p = os.path.join(root, f)
            if os.stat(p).st_mode & 0o077:
                bad.append(p)
print(' '.join(bad))" "$TMP")"
[ -z "$loose" ] \
  && ok "backups are not world/group readable" || bad "backups are not world/group readable" "$loose"
[ -z "$(ls "$CLAUDE_ACCOUNTS_DIR"/*.json.bak 2>/dev/null)" ] \
  && ok "no stale credential copies pile up in accounts/" || bad "no stale credential copies pile up in accounts/" "$(ls "$CLAUDE_ACCOUNTS_DIR")"

# --- 9. doctor ----------------------------------------------------------------
seed
"$HOP" doctor >/dev/null 2>&1; is "doctor is quiet on a healthy setup" "$?" "0"
echo '{"name":"broken"}' > "$CLAUDE_ACCOUNTS_DIR/broken.json"
"$HOP" doctor >/dev/null 2>&1; is "doctor exits non-zero on a real problem" "$?" "1"
out="$("$HOP" doctor 2>/dev/null)"
case "$out" in *"'broken' has no saved credentials"*) ok "doctor names the broken account" ;;
              *) bad "doctor names the broken account" "$out" ;; esac
rm -f "$CLAUDE_ACCOUNTS_DIR/broken.json"
cp "$CLAUDE_ACCOUNTS_DIR/beta.json" "$CLAUDE_ACCOUNTS_DIR/beta.json.bak"
"$HOP" doctor --fix >/dev/null 2>&1
[ ! -e "$CLAUDE_ACCOUNTS_DIR/beta.json.bak" ] \
  && ok "doctor --fix clears stale credential copies" || bad "doctor --fix clears stale credential copies" "beta.json.bak still there"
"$HOP" doctor --json 2>/dev/null | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["backend"])' | grep -q file \
  && ok "doctor --json names the backend" || bad "doctor --json names the backend" "no backend field"

# --- 10. concurrent switches do not corrupt anything --------------------------
seed
for _ in 1 2 3 4 5 6; do
  ( "$HOP" use alpha >/dev/null 2>&1 ) &
  ( "$HOP" use beta  >/dev/null 2>&1 ) &
done
wait
python3 - <<'PY' && ok "concurrent switches leave valid files" || bad "concurrent switches leave valid files" "corrupt json"
import json, os, sys
tmp = os.environ['CLAUDE_CONFIG_DIR']; acc = os.environ['CLAUDE_ACCOUNTS_DIR']
json.load(open(f"{tmp}/.credentials.json"))
for f in os.listdir(acc):
    if f.endswith('.json'):
        json.load(open(os.path.join(acc, f)))
PY
[ -z "$(ls "$CLAUDE_ACCOUNTS_DIR"/*.tmp-claudehop* 2>/dev/null)" ] \
  && ok "no temp files left behind" || bad "no temp files left behind" "$(ls "$CLAUDE_ACCOUNTS_DIR")"

# --- 11. macOS keychain backend (driven through a fake `security`) ------------
cat > "$TMP/bin/security" <<'SH'
#!/usr/bin/env bash
# Minimal stand-in for macOS `security` — enough of find/add-generic-password
# to exercise the keychain backend on any platform.
store="$KEYCHAIN_FAKE"
cmd="$1"; shift
svc=""; want_pw=0
while [ $# -gt 0 ]; do
  case "$1" in
    -s) svc="$2"; shift ;;
    -a) shift ;;
    -w) want_pw=1 ;;
    -X) printf '%s' "$2" > "$store"; shift ;;
    -U) ;;
  esac
  shift
done
case "$cmd" in
  find-generic-password)
    [ -s "$store" ] || { echo "security: SecKeychainSearchCopyNext: The specified item could not be found in the keychain." >&2; exit 44; }
    [ "$want_pw" = 1 ] && cat "$store"
    exit 0 ;;
  add-generic-password) exit 0 ;;
esac
exit 1
SH
chmod +x "$TMP/bin/security"
export KEYCHAIN_FAKE="$TMP/keychain.hex"
: > "$KEYCHAIN_FAKE"

seed
rm -f "$TMP/.credentials.json"
python3 - <<'PY'
import binascii, json, os
doc = {"mcpOAuth": {"vercel|x": {"accessToken": "vca_KEEPME"}},
       "claudeAiOauth": {"accessToken": "tok-A", "refreshToken": "r-A",
                         "expiresAt": 99999999999999}}
open(os.environ['KEYCHAIN_FAKE'], 'w').write(binascii.hexlify(json.dumps(doc).encode()).decode())
PY
kc() { PATH="$TMP/bin:$PATH" CLAUDE_HOP_BACKEND=keychain "$HOP" "$@"; }
kc_token() { python3 -c "
import binascii, json, os
raw = open(os.environ['KEYCHAIN_FAKE']).read().strip()
try: d = json.loads(raw)
except ValueError: d = json.loads(binascii.unhexlify(raw).decode())
print(d['claudeAiOauth']['accessToken'])"; }

kc use beta >/dev/null 2>&1
is "keychain backend switches the account" "$(kc_token)" "tok-B"
is "keychain backend keeps mcpOAuth" "$(python3 -c "
import binascii,json,os
d=json.loads(binascii.unhexlify(open(os.environ['KEYCHAIN_FAKE']).read().strip()).decode())
print(d['mcpOAuth']['vercel|x']['accessToken'])")" "vca_KEEPME"
[ ! -e "$TMP/.credentials.json" ] \
  && ok "keychain backend never writes the credentials file" || bad "keychain backend never writes the credentials file" "file exists"
is "keychain backend reports itself" "$(kc doctor --json 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["backend"])')" "keychain"

# --- 12. `add` never leaves you logged out, and never loses a login ----------
# `add` clears the live credentials before handing you to `claude` for /login.
# If that produces nothing — no `claude`, an immediate exit, Ctrl-C — the old
# credentials must come back. If it DOES produce a login, that login must reach
# disk even when the process is being torn down. Driven in-process: it needs a
# tty and a `claude`, and faking both with a pty hangs on some platforms.
add_with() {  # add_with <python body for the fake `claude` run> [name] [identity dict]
  HOP="$HOP" FAKE_CLAUDE="$1" ADD_NAME="${2:-gamma}" FAKE_IDENT="${3:-}" python3 - <<'PY' >/dev/null 2>&1
import importlib.machinery, importlib.util, json, os, sys

loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)

class Tty:                      # cmd_add insists on a real terminal
    def isatty(self):
        return True
sys.stdin = Tty()
ca.shutil.which = lambda cmd: "/bin/true"
ca.subprocess.call = lambda *a, **k: exec(
    os.environ["FAKE_CLAUDE"], {"ca": ca, "json": json}
)
if os.environ["FAKE_IDENT"]:
    # The suite runs offline, so identity() normally answers "not checked".
    # Some paths need it to name an account.
    ident = json.loads(os.environ["FAKE_IDENT"])
    ca.identity = lambda blk: dict(ident)
try:
    ca.cmd_add(name=os.environ["ADD_NAME"], yes=True)
except BaseException:           # incl. the simulated teardown signals
    pass
PY
}

login_new='ca.set_live_oauth({"accessToken": "tok-NEW", "expiresAt": 99999999999999})'

seed
add_with 'pass'                                  # `claude` exits, nobody logs in
is "a failed add restores the previous login" "$(live_token)" "tok-A"
[ ! -e "$CLAUDE_ACCOUNTS_DIR/gamma.json" ] \
  && ok "a failed add saves no profile" || bad "a failed add saves no profile" "gamma.json exists"

seed
add_with 'raise KeyboardInterrupt'               # torn down before logging in
is "an interrupted add restores the previous login" "$(live_token)" "tok-A"

seed
add_with "$login_new"
is "a real login is saved under the new name" "$(saved_token gamma)" "tok-NEW"
is "the new account becomes active"           "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "gamma"
is "the account we were on was saved first"   "$(saved_token alpha)" "tok-A"

# The bug this section exists for: the login had already happened, and the save
# sat outside the cleanup path, so a Ctrl-C or a closed terminal threw it away.
seed
add_with "$login_new; raise KeyboardInterrupt"
is "a login is saved even if we are interrupted after it" "$(saved_token gamma)" "tok-NEW"
is "...and the new account is still marked active" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "gamma"

seed
add_with "$login_new; raise ca._TerminalGone(1)"   # SIGHUP: terminal closed
is "a login survives the terminal closing" "$(saved_token gamma)" "tok-NEW"

# Replacing an existing profile must not damage it when the login fails, and
# must not leave the old account's email attached to a new account's token.
seed
add_with 'pass' beta
is "a failed replace leaves the old profile alone" "$(saved_token beta)" "tok-B"
seed
add_with "$login_new" beta
is "a replace stores the new token"      "$(saved_token beta)" "tok-NEW"
is "a replace drops the stale email"     "$(jget "$CLAUDE_ACCOUNTS_DIR/beta.json" email)" "None"

# A claude session that was already running can refresh the PREVIOUS account's
# token into the store while we wait. That is not a new login, and filing it
# under the new name would label alpha's live credential as 'gamma'.
seed
add_with 'ca.set_live_oauth({"accessToken": "tok-A-refreshed", "expiresAt": 99999999999999})' \
         gamma '{"accountUuid": "uuid-A", "email": "alpha@x.com", "tokenState": "ok"}'
[ ! -e "$CLAUDE_ACCOUNTS_DIR/gamma.json" ] \
  && ok "a refresh race is not saved as a new account" \
  || bad "a refresh race is not saved as a new account" "gamma.json exists"
is "a refresh race is filed under the right account" "$(saved_token alpha)" "tok-A-refreshed"
is "a refresh race leaves that account active" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "alpha"

# ...but re-adding the SAME account under its own name is legitimate.
seed
add_with 'ca.set_live_oauth({"accessToken": "tok-A-refreshed", "expiresAt": 99999999999999})' \
         alpha '{"accountUuid": "uuid-A", "email": "alpha@x.com", "tokenState": "ok"}'
is "re-adding the same account under its own name works" "$(saved_token alpha)" "tok-A-refreshed"

# --- 12b. the child must not inherit our signal handling ---------------------
# The parent stops reacting to SIGINT while `claude` runs (in Claude Code Ctrl-C
# cancels a turn, it does not quit, so unwinding on the first one is wrong). If
# that were done with SIG_IGN it would survive exec and `claude` itself would go
# deaf to Ctrl-C. Run a real child and read its actual signal mask.
if [ -r /proc/self/status ]; then
  cat > "$TMP/bin/claude" <<'FAKE'
#!/usr/bin/env python3
import json, os, re
status = open("/proc/self/status").read()
ign = int(re.search(r"^SigIgn:\s*([0-9a-f]+)", status, re.M).group(1), 16)
open(os.environ["SIGREPORT"], "w").write(str(ign))
json.dump({"claudeAiOauth": {"accessToken": "tok-NEW", "expiresAt": 99999999999999}},
          open(os.environ["CLAUDE_CONFIG_DIR"] + "/.credentials.json", "w"))
FAKE
  chmod +x "$TMP/bin/claude"
  seed
  SIGREPORT="$TMP/sigign" PATH="$TMP/bin:$PATH" HOP="$HOP" python3 - <<'PY' >/dev/null 2>&1
import importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
class Tty:
    def isatty(self):
        return True
sys.stdin = Tty()
try:
    ca.cmd_add(name="gamma", yes=True)
except SystemExit:
    pass
PY
  sigign="$(cat "$TMP/sigign" 2>/dev/null || echo missing)"
  if [ "$sigign" = missing ]; then
    bad "the child reports its signal mask" "fake claude never ran"
  else
    [ $(( sigign & 2 )) -eq 0 ] \
      && ok "the child still sees Ctrl-C (SIGINT not inherited as ignored)" \
      || bad "the child still sees Ctrl-C" "SigIgn=$sigign has SIGINT set"
    [ $(( sigign & 1 )) -eq 0 ] \
      && ok "the child still sees SIGHUP" \
      || bad "the child still sees SIGHUP" "SigIgn=$sigign has SIGHUP set"
  fi
  is "a login through a real child is saved" "$(saved_token gamma)" "tok-NEW"
  rm -f "$TMP/bin/claude"
fi

# --- 12c. `add` refuses to run alongside a live session ----------------------
# A running session rewrites the credential store on its own schedule, so the
# only reliable answer is not to start. It must refuse before clearing anything.
guarded_add() {  # guarded_add <yes>
  HOP="$HOP" ADD_YES="$1" python3 - <<'PY' >/dev/null 2>&1
import importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
class Tty:
    def isatty(self):
        return True
sys.stdin = Tty()
ca.shutil.which = lambda cmd: "/bin/true"
ca.running_claude_pids = lambda: [4242]
ca.subprocess.call = lambda *a, **k: ca.set_live_oauth(
    {"accessToken": "tok-NEW", "expiresAt": 99999999999999})
try:
    ca.cmd_add(name="gamma", yes=os.environ["ADD_YES"] == "yes")
except BaseException:
    pass
PY
}

seed
guarded_add no
is "add refuses while a claude session is running" "$(live_token)" "tok-A"
[ ! -e "$CLAUDE_ACCOUNTS_DIR/gamma.json" ] \
  && ok "a refused add writes nothing" || bad "a refused add writes nothing" "gamma.json exists"
seed
guarded_add yes
is "--yes overrides the running-session stop" "$(saved_token gamma)" "tok-NEW"

# --- 12d. bare `hop` picks an account ----------------------------------------
# The everyday path: run it with no arguments, answer the prompt.
pick_with() {  # pick_with <what the user types at the prompt>
  HOP="$HOP" ANSWER="$1" python3 - <<'PY' >/dev/null 2>&1
import builtins, importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
class Tty:                      # cmd_pick only prompts on a terminal
    def isatty(self):
        return True
    def write(self, s):
        return len(s)
    def flush(self):
        pass
sys.stdin = sys.stdout = Tty()
builtins.input = lambda prompt="": os.environ["ANSWER"]
try:
    ca.cmd_pick(yes=True)
except SystemExit:
    pass
PY
}

seed                                   # accounts sort alpha, beta; alpha active
pick_with 2
is "picking a number switches"        "$(live_token)" "tok-B"
is "picking a number moves the pointer" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "beta"

seed
pick_with ''
is "Enter at the prompt stays put"    "$(live_token)" "tok-A"

seed
pick_with bet                          # a name, or enough of one
is "picking by name prefix switches"  "$(live_token)" "tok-B"

seed
pick_with 9
is "an out-of-range pick changes nothing" "$(live_token)" "tok-A"

# Nobody is there to answer a prompt in a pipe, so it stays a listing.
seed
out="$("$HOP" 2>/dev/null)"
printf '%s' "$out" | grep -q 'NAME' \
  && ok "bare hop in a pipe still lists" || bad "bare hop in a pipe still lists" "no table: $out"
printf '%s' "$out" | grep -qi 'which' \
  && bad "bare hop in a pipe does not prompt" "prompted anyway" \
  || ok "bare hop in a pipe does not prompt"
is "bare hop in a pipe switches nothing" "$(live_token)" "tok-A"

# An open menu must not hold the lock. On 13 Oct 2026 a picker left open in a
# terminal from 15:39 held it for an hour, and every hop a script tried in that
# time waited behind it until it was killed.
pick_during() {  # pick_during <shell command run while the menu waits> <answer>
  HOP="$HOP" DURING="$1" ANSWER="$2" python3 - <<'PY' 2>/dev/null
import builtins, fcntl, importlib.machinery, importlib.util, os, subprocess, sys
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
class Tty:
    def isatty(self):
        return True
    def write(self, s):
        out.append(s)
        return len(s)
    def flush(self):
        pass
out, real = [], sys.stdout
def answer(prompt=""):
    fd = os.open(os.path.join(os.environ["CLAUDE_ACCOUNTS_DIR"], ".lock"), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(fd, fcntl.LOCK_UN)
        real.write("LOCK FREE WHILE WAITING\n")
    except OSError:
        real.write("LOCK HELD WHILE WAITING\n")
    os.close(fd)
    if os.environ["DURING"]:
        subprocess.run(os.environ["DURING"], shell=True, timeout=10, stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return os.environ["ANSWER"]
sys.stdin = sys.stdout = Tty()
builtins.input = answer
try:
    ca.cmd_pick(yes=True)
except SystemExit:
    pass
real.write("".join(out))
PY
}

seed
out="$(pick_during '' '')"
printf '%s' "$out" | grep -q 'LOCK FREE WHILE WAITING' \
  && ok "the picker does not hold the lock while it waits for an answer" \
  || bad "the picker does not hold the lock while it waits for an answer" "$out"

seed
out="$(pick_during "\"$HOP\" use beta --yes" beta)"
is "a hop made while the menu waits goes through" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "beta"
printf '%s' "$out" | grep -q 'already on' \
  && ok "...and picking that account then says it is already on it" \
  || bad "...and picking that account then says it is already on it" "$out"

seed
pick_during "\"$HOP\" use beta --yes" alpha >/dev/null
is "...picking the one it left hops back to it" "$(live_token)" "tok-A"

# A command left waiting says what it waits for.
seed
out="$(HOP="$HOP" python3 - <<'PY' 2>&1
import importlib.machinery, importlib.util, os, subprocess, sys, time
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
sys.argv = ["claudehop", "usage", "--json"]
with ca.lock():
    try:
        subprocess.run([sys.executable, os.environ["HOP"], "rm", "nobody"], capture_output=True, text=True,
                       timeout=2, stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired as e:
        print("WAITER:", e.stderr.decode() if isinstance(e.stderr, bytes) else e.stderr)
print("AFTER:", repr(open(os.path.join(os.environ["CLAUDE_ACCOUNTS_DIR"], ".lock")).read()))
PY
)"
printf '%s' "$out" | grep -q "waiting for another .* (pid [0-9]*, \`.*usage --json\`, since [0-9][0-9]:[0-9][0-9])" \
  && ok "a command waiting on the lock names who holds it" || bad "a command waiting on the lock names who holds it" "$out"
printf '%s' "$out" | grep -q "AFTER: ''" \
  && ok "...and the holder's note is cleared when the lock is let go" || bad "...and the holder's note is cleared when the lock is let go" "$out"

# --- 12e. the re-login plan ---------------------------------------------------
# Refresh windows are ~30 days from the login that issued them and do not slide,
# so with several accounts the dates drift apart. doctor should name the earliest
# and say to do them all that day, which resets every window to the same date.
seed
poke alpha refreshTokenExpiresAt "int((time.time() + 3 * 86400) * 1000)"
poke beta  refreshTokenExpiresAt "int((time.time() + 20 * 86400) * 1000)"
out="$("$HOP" doctor 2>/dev/null)"
case "$out" in *"re-login     by"*) ok "doctor prints a re-login date" ;;
              *) bad "doctor prints a re-login date" "$out" ;; esac
case "$out" in *"(alpha)"*) ok "doctor names the account that expires first" ;;
              *) bad "doctor names the account that expires first" "$out" ;; esac
case "$out" in *"collapse them to one date"*|*"collapse to one date"*)
                ok "doctor says to batch the re-logins" ;;
              *) bad "doctor says to batch the re-logins" "$out" ;; esac
case "$out" in *"alpha: refresh token expires in "*)
                ok "an account inside the notice window is warned about" ;;
              *) bad "an account inside the notice window is warned about" "$out" ;; esac
case "$out" in *"beta: refresh token expires"*)
                bad "an account 20d out is not warned about yet" "warned too early" ;;
              *) ok "an account 20d out is not warned about yet" ;; esac
is "the plan is in --json" \
   "$("$HOP" doctor --json 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["reloginPlan"]["firstAccounts"][0])')" \
   "alpha"

# One account, or dates within a day of each other, means nothing to batch.
seed
poke alpha refreshTokenExpiresAt "int((time.time() + 20 * 86400) * 1000)"
poke beta  refreshTokenExpiresAt "int((time.time() + 20 * 86400) * 1000)"
out="$("$HOP" doctor 2>/dev/null)"
case "$out" in *"collapse"*) bad "no batching advice when the dates already match" "$out" ;;
              *) ok "no batching advice when the dates already match" ;; esac

# An already-dead refresh token needs a real login, not a batching suggestion.
seed
poke alpha refreshTokenExpiresAt "int((time.time() - 86400) * 1000)"
out="$("$HOP" doctor 2>/dev/null)"
case "$out" in *"expired: alpha"*) ok "doctor calls out a dead refresh token" ;;
              *) bad "doctor calls out a dead refresh token" "$out" ;; esac

# --- 12f. the active account is judged by the live login ----------------------
# A saved profile is a snapshot from the last hop or sync. Claude Code rotates
# the live token behind it and a browser re-login replaces it outright, so for
# the active account the credential store is newer by definition. Reading the
# snapshot instead is how a working login gets reported as expired.
seed
python3 - <<'PY'
import json, os, time
d = os.environ['CLAUDE_ACCOUNTS_DIR']
p = json.load(open(f"{d}/alpha.json"))
p['claudeAiOauth']['accessToken'] = 'tok-A-old'
p['claudeAiOauth']['expiresAt'] = 1000
p['claudeAiOauth']['refreshTokenExpiresAt'] = int((time.time() - 86400) * 1000)
json.dump(p, open(f"{d}/alpha.json", "w"))
PY
out="$(env -u NO_COLOR CLICOLOR_FORCE=1 "$HOP" list --long 2>/dev/null | strip_ansi)"
case "$out" in *expired*) bad "the live login beats a stale snapshot" "$out" ;;
              *) ok "the live login beats a stale snapshot" ;; esac
out="$("$HOP" doctor 2>/dev/null)"
case "$out" in *"alpha: refresh token expired"*)
                bad "a live account is not called dead" "$out" ;;
              *) ok "a live account is not called dead" ;; esac
case "$out" in *"'alpha' saved copy is behind"*) ok "doctor spots the stale snapshot" ;;
              *) bad "doctor spots the stale snapshot" "$out" ;; esac
case "$out" in *"'beta' saved copy is behind"*)
                bad "only the active account is compared to the store" "$out" ;;
              *) ok "only the active account is compared to the store" ;; esac
"$HOP" doctor --fix >/dev/null 2>&1
is "doctor --fix syncs the stale snapshot" \
   "$(jget "$CLAUDE_ACCOUNTS_DIR/alpha.json" 'claudeAiOauth.accessToken')" "tok-A"

# --- 12g. renew ---------------------------------------------------------------
# The suite runs with CLAUDE_HOP_OFFLINE=1, so renew has to refuse rather than
# reach for the network - and refuse without touching anything.
seed
out="$("$HOP" renew 2>&1)"; rc=$?
is "renew exits non-zero when offline"      "$rc" "1"
case "$out" in *offline*) ok "renew says why it refused" ;;
              *) bad "renew says why it refused" "$out" ;; esac
is "renew leaves the credential store alone" "$(live_token)" "tok-A"
is "renew leaves the saved copy alone" \
   "$(jget "$CLAUDE_ACCOUNTS_DIR/alpha.json" 'claudeAiOauth.accessToken')" "tok-A"

# --- 13. unit checks on the tricky helpers ------------------------------------
unit() {  # unit <name> <python expression> <expected>
  local got
  got="$(HOP="$HOP" python3 - "$2" <<'PY'
import importlib.machinery, importlib.util, os, sys, time
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
spec = importlib.util.spec_from_loader("ca", loader)
ca = importlib.util.module_from_spec(spec)
loader.exec_module(ca)
print(eval(sys.argv[1], {"ca": ca, "time": time}))
PY
)"
  is "$1" "$got" "$3"
}
now=$(python3 -c 'import time;print(int(time.time()*1000))')
unit "an aged-out access token reads as stale, not invalid" \
     "ca.token_state({'expiresAt': $now - 60000, 'refreshTokenExpiresAt': $now + 9999999}, {'tokenState':'invalid'})" \
     "stale (renews)"
unit "a genuinely rejected live token still reads as invalid" \
     "ca.token_state({'expiresAt': $now + 9999999}, {'tokenState':'invalid'})" \
     "invalid"
unit "a dead refresh token is not called renewable" \
     "ca.token_state({'expiresAt': $now - 60000, 'refreshTokenExpiresAt': $now - 10}, {'tokenState':'invalid'})" \
     "invalid"
unit "an auto-name that collides with a command is disambiguated" \
     "ca.slug('list@example.com')" "list-acct"
unit "an auto-name keeps a normal address intact" \
     "ca.slug('Some.Body+tag@example.com')" "some.body-tag"
unit "column widths ignore colour escapes" \
     "ca.visible_len('\033[32mabc\033[0m')" "3"

# --- 14. the pre-1.2.0 environment variable names still work ------------------
seed
out="$(env -u CLAUDE_HOP_OFFLINE -u CLAUDE_HOP_BACKEND \
       CLAUDE_ACCT_OFFLINE=1 CLAUDE_ACCT_BACKEND=file "$HOP" doctor --json 2>/dev/null)"
is "legacy CLAUDE_ACCT_BACKEND is honoured" \
   "$(printf '%s' "$out" | python3 -c 'import json,sys;print(json.load(sys.stdin)["backend"])')" "file"

# --- 15. install.sh upgrades a claude-acct install in place -------------------
rc="$TMP/rc"
printf 'export FOO=1\n\n# Claude Code account switcher — `claude-acct`\n[ -f "$HOME/.claude/claude-acct.sh" ] && source "$HOME/.claude/claude-acct.sh"\n\nexport BAR=2\n' > "$rc"
mkdir -p "$TMP/cfg/bin"; touch "$TMP/cfg/bin/claude-acct" "$TMP/cfg/claude-acct.sh"
CLAUDE_CONFIG_DIR="$TMP/cfg" "$ROOT/install.sh" --rc "$rc" >/dev/null 2>&1
is "upgrade leaves exactly one source line" "$(grep -c 'claudehop.sh' "$rc")" "1"
[ ! -e "$TMP/cfg/bin/claude-acct" ] && [ ! -e "$TMP/cfg/claude-acct.sh" ] \
  && ok "upgrade removes the old binary and glue" || bad "upgrade removes the old binary and glue" "$(ls "$TMP/cfg/bin" "$TMP/cfg")"
grep -q 'claude-acct' "$rc" && bad "upgrade refreshes the stale comment" "$(grep claude-acct "$rc")" \
  || ok "upgrade refreshes the stale comment"
is "upgrade keeps the user's own lines" "$(grep -c 'export BAR=2' "$rc")" "1"
CLAUDE_CONFIG_DIR="$TMP/cfg" "$ROOT/install.sh" --uninstall --rc "$rc" >/dev/null 2>&1
is "uninstall removes our line"  "$(grep -c 'claudehop' "$rc")" "0"
is "uninstall keeps the rest"    "$(grep -c 'export' "$rc")" "2"

# --- 16. shell-init, and the glue it has to agree with ------------------------
init="$("$HOP" shell-init 2>/dev/null)"
printf '%s' "$init" | bash -n - && ok "shell-init emits valid bash" || bad "shell-init emits valid bash" "$init"
printf '%s' "$init" | grep -q "complete -F _claudehop_complete" \
  && ok "shell-init wires up completion" || bad "shell-init wires up completion" "$init"
printf '%s' "$init" | grep -q 'PATH' \
  && bad "shell-init leaves PATH alone" "pip already put it there" || ok "shell-init leaves PATH alone"
# The sourced glue keeps its own hand-written verb list. Drift between the two
# is invisible until someone tabs for a command that is missing from one of them.
missing="$(HOP="$HOP" ROOT="$ROOT" python3 - <<'PY'
import os, re, subprocess
init = subprocess.run([os.environ["HOP"], "shell-init"], capture_output=True, text=True).stdout
glue = open(os.path.join(os.environ["ROOT"], "shell", "claudehop.sh")).read()
emitted = set(re.search(r'compgen -W "([^"$]*)', init).group(1).split())
declared = set(re.search(r"_claudehop_verbs='([^']*)'", glue).group(1).split())
print(" ".join(sorted(emitted ^ declared)))
PY
)"
is "the sourced glue completes the same verbs" "$missing" ""

# --- 17. providers: run claude through another command, not a saved login ------
seed
OLD_PATH="$PATH"
mkdir -p "$TMP/pbin"
printf '#!/usr/bin/env bash\necho "fake-bedrock: $*"\n' > "$TMP/pbin/fake-bedrock"
printf '#!/usr/bin/env bash\necho "real-claude: $*"\n' > "$TMP/pbin/claude"
chmod +x "$TMP/pbin/fake-bedrock" "$TMP/pbin/claude"
export PATH="$TMP/pbin:$PATH"
PF="$CLAUDE_ACCOUNTS_DIR/provider"

out="$("$HOP" provider bedrock fake-bedrock 2>&1)"
printf '%s' "$out" | grep -q "registered provider bedrock" && ok "provider registers a command" || bad "provider registers a command" "$out"
is "the provider file holds only the command" "$(cat "$CLAUDE_ACCOUNTS_DIR/bedrock.provider")" "fake-bedrock"
is "the provider file is private" "$(python3 -c 'import os,sys;print(format(os.stat(sys.argv[1]).st_mode & 0o777,"o"))' "$CLAUDE_ACCOUNTS_DIR/bedrock.provider")" "600"
"$HOP" provider alpha fake-bedrock >/dev/null 2>&1 && bad "a provider cannot take an account's name" "accepted" || ok "a provider cannot take an account's name"
"$HOP" provider list fake-bedrock >/dev/null 2>&1 && bad "a provider cannot take a command's name" "accepted" || ok "a provider cannot take a command's name"
"$HOP" provider two "fake-bedrock --x" >/dev/null 2>&1 && bad "a provider command is one word" "accepted" || ok "a provider command is one word"

"$HOP" bedrock >/dev/null 2>&1
is "hop <provider> writes the pointer" "$(cat "$PF" 2>/dev/null)" "bedrock"
is "a provider leaves the live login alone" "$(live_token)" "tok-A"
is "a provider leaves the account pointer alone" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "alpha"
is "active names the provider" "$("$HOP" active)" "bedrock"
"$HOP" active --json | python3 -c 'import json,sys;d=json.load(sys.stdin);sys.exit(0 if d["provider"]=="bedrock" and d["active"]=="alpha" else 1)' \
  && ok "active --json carries the provider and the account" || bad "active --json carries the provider and the account" "$("$HOP" active --json)"
"$HOP" list --json | python3 -c 'import json,sys;d=json.load(sys.stdin);sys.exit(0 if d["provider"]=="bedrock" and d["providers"][0]["active"] and d["providers"][0]["command"]=="fake-bedrock" else 1)' \
  && ok "list --json lists the provider" || bad "list --json lists the provider" "$("$HOP" list --json)"
tbl="$("$HOP" list)"
printf '%s\n' "$tbl" | grep -qE '^\* +bedrock +runs fake-bedrock +provider' && ok "list stars the provider" || bad "list stars the provider" "$tbl"
printf '%s\n' "$tbl" | grep -qE '^\* +alpha' && bad "list unstars the account while a provider is on" "$tbl" || ok "list unstars the account while a provider is on"
is "hop use <provider> is the long spelling" "$("$HOP" use bedrock 2>&1 | grep -c 'already on')" "1"

# The shell function is what actually reroutes `claude`.
glue() { bash -c 'source "$1"; shift; "$@"' _ "$ROOT/shell/claudehop.sh" "$@"; }
is "claude runs through the provider while it is on" "$(glue claude hello 2>&1)" "fake-bedrock: hello"
glue _claudehop_names | grep -qw bedrock && ok "completion offers provider names" || bad "completion offers provider names" "$(glue _claudehop_names)"

out="$("$HOP" off 2>&1)"
printf '%s' "$out" | grep -q "left bedrock" && ok "off leaves the provider" || bad "off leaves the provider" "$out"
[ ! -e "$PF" ] && ok "off removes the pointer" || bad "off removes the pointer" "still there"
is "claude runs normally after off" "$(glue claude hello 2>&1)" "real-claude: hello"
is "off with nothing on says so" "$("$HOP" off 2>&1)" "no provider is on"

"$HOP" bedrock >/dev/null 2>&1
out="$("$HOP" alpha 2>&1)"
printf '%s' "$out" | grep -q "left bedrock" && ok "hopping to the live account leaves the provider" || bad "hopping to the live account leaves the provider" "$out"
[ ! -e "$PF" ] && ok "...and removes the pointer" || bad "...and removes the pointer" "still there"
"$HOP" bedrock >/dev/null 2>&1
"$HOP" beta >/dev/null 2>&1
[ ! -e "$PF" ] && is "hopping to another account leaves the provider and switches" "$(live_token)" "tok-B" \
  || bad "hopping to another account leaves the provider and switches" "pointer still there"

printf 'no-such-command-xyz\n' > "$CLAUDE_ACCOUNTS_DIR/ghost.provider"; chmod 600 "$CLAUDE_ACCOUNTS_DIR/ghost.provider"
"$HOP" ghost >/dev/null 2>&1 && bad "a provider whose command is missing is refused" "accepted" || ok "a provider whose command is missing is refused"
[ ! -e "$PF" ] && ok "...and no pointer is written" || bad "...and no pointer is written" "$(cat "$PF")"
echo ghost > "$PF"
err="$(glue claude hi 2>&1 >/dev/null)"
printf '%s' "$err" | grep -q "was not found" && ok "claude warns when the provider command has gone" || bad "claude warns when the provider command has gone" "$err"
is "...and still starts claude normally" "$(glue claude hi 2>/dev/null)" "real-claude: hi"
"$HOP" doctor 2>&1 | grep -q "no-such-command-xyz" && ok "doctor flags a provider whose command is missing" || bad "doctor flags a provider whose command is missing" "$("$HOP" doctor 2>&1)"
rm -f "$CLAUDE_ACCOUNTS_DIR/ghost.provider"
"$HOP" doctor >/dev/null 2>&1 && bad "doctor fails on a pointer to a missing provider" "exit 0" || ok "doctor fails on a pointer to a missing provider"
"$HOP" doctor --fix >/dev/null 2>&1
[ ! -e "$PF" ] && ok "doctor --fix clears the dangling pointer" || bad "doctor --fix clears the dangling pointer" "$(cat "$PF")"

"$HOP" bedrock >/dev/null 2>&1
"$HOP" rm bedrock -y >/dev/null 2>&1
[ ! -e "$CLAUDE_ACCOUNTS_DIR/bedrock.provider" ] && [ ! -e "$PF" ] && ok "rm deletes a provider and its pointer" || bad "rm deletes a provider and its pointer" "$(ls "$CLAUDE_ACCOUNTS_DIR")"
is "rm on a provider leaves the accounts" "$(ls "$CLAUDE_ACCOUNTS_DIR"/*.json | wc -l | tr -d ' ')" "2"
export PATH="$OLD_PATH"

# --- 18. names that would hide something are refused ---------------------------
seed
out="$("$HOP" rename beta list 2>&1)"
[ -e "$CLAUDE_ACCOUNTS_DIR/list.json" ] && bad "rename refuses a command's name" "created list.json" \
  || ok "rename refuses a command's name"
printf '%s' "$out" | grep -q "command" && ok "...and says why" || bad "...and says why" "$out"
printf '#!/bin/sh\n' > "$TMP/bin/launcher"; chmod +x "$TMP/bin/launcher"
OLD_PATH="$PATH"; export PATH="$TMP/bin:$PATH"
"$HOP" provider bedrock launcher >/dev/null 2>&1
"$HOP" rename beta bedrock >/dev/null 2>&1
[ -e "$CLAUDE_ACCOUNTS_DIR/bedrock.json" ] && bad "rename refuses a provider's name" "created bedrock.json" \
  || ok "rename refuses a provider's name"
"$HOP" save list -y >/dev/null 2>&1
[ -e "$CLAUDE_ACCOUNTS_DIR/list.json" ] && bad "save refuses a command's name" "created list.json" \
  || ok "save refuses a command's name"
export PATH="$OLD_PATH"
# an account that already has such a name keeps working (it predates the check)
cp "$CLAUDE_ACCOUNTS_DIR/beta.json" "$CLAUDE_ACCOUNTS_DIR/check.json"
"$HOP" use check >/dev/null 2>&1 && is "an existing account with a command's name can still be used" "$(live_token)" "tok-B" \
  || bad "an existing account with a command's name can still be used" "use failed"

# --- 19. doctor survives a profile it cannot parse -----------------------------
seed
printf '{"claudeAiOauth": {"acc' > "$CLAUDE_ACCOUNTS_DIR/beta.json"
chmod 600 "$CLAUDE_ACCOUNTS_DIR/beta.json"
out="$("$HOP" doctor 2>&1)"; rc=$?
printf '%s' "$out" | grep -q "beta.json is empty or not valid JSON" && ok "doctor names the profile it cannot read" \
  || bad "doctor names the profile it cannot read" "$out"
[ "$rc" -eq 1 ] && ok "...and exits non-zero" || bad "...and exits non-zero" "rc=$rc"
printf '%s' "$out" | grep -q "no problems found" && bad "...and does not call it healthy" "$out" || ok "...and does not call it healthy"
is "the live account is still found past the broken profile" "$("$HOP" active 2>/dev/null)" "alpha"

# --- 20. we keep out of Claude Code's token refresh ----------------------------
# While it refreshes, Claude Code holds two directories as locks, takes the login
# out of the store, calls the token endpoint and writes the result back. A switch
# inside that window is overwritten by the old account's refreshed token. We hold
# the same two, in its order, while we read and replace the login. Behaviour of
# Claude Code itself was checked against 2.1.284 and 2.1.322 by tracing it in a sandbox.
PRIMARY="$TMP/.oauth_refresh.lock"; LEGACY="$TMP.lock"
hold() {  # hold <seconds> <dir>...  the way Claude Code does: mkdir, wait, rmdir
  python3 -c "
import os, sys, time
for d in sys.argv[2:]: os.mkdir(d)
time.sleep(float(sys.argv[1]))
for d in reversed(sys.argv[2:]): os.rmdir(d)" "$@" &
  HOLDER=$!
  for _ in $(seq 50); do [ -d "${*: -1}" ] && break; sleep 0.1; done
}
export CLAUDE_HOP_LOCK_WAIT=1
age_by() {  # age_by <seconds> <path>...  (BSD touch has no relative -d)
  python3 -c "
import os, sys, time
t = time.time() - float(sys.argv[1])
for p in sys.argv[2:]: os.utime(p, (t, t))" "$@"
}

seed
"$HOP" use beta >/dev/null 2>&1
[ ! -e "$PRIMARY" ] && [ ! -e "$LEGACY" ] && ok "a switch leaves no lock behind" \
  || bad "a switch leaves no lock behind" "$(ls -d "$PRIMARY" "$LEGACY" 2>&1)"

seed
hold 3 "$PRIMARY"
out="$("$HOP" use beta 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && ok "a switch waits for Claude Code's refresh lock, then stops" || bad "a switch waits for Claude Code's refresh lock, then stops" "rc=0"
is "...and changes nothing"  "$(live_token)" "tok-A"
printf '%s' "$out" | grep -q "refreshing" && ok "...and says why" || bad "...and says why" "$out"
wait "$HOLDER"
"$HOP" use beta >/dev/null 2>&1
is "...and works once the lock is free"  "$(live_token)" "tok-B"

seed
hold 3 "$LEGACY"
"$HOP" use beta >/dev/null 2>&1 && bad "the legacy lock holds a switch off too" "rc=0" || ok "the legacy lock holds a switch off too"
[ ! -e "$PRIMARY" ] && ok "...and we let go of the first lock, as Claude Code does" \
  || bad "...and we let go of the first lock, as Claude Code does" "left $PRIMARY behind"
wait "$HOLDER"

seed
mkdir "$PRIMARY" "$LEGACY"; age_by 120 "$PRIMARY" "$LEGACY"
"$HOP" use beta >/dev/null 2>&1
is "a lock nobody has touched for 60s is taken over"  "$(live_token)" "tok-B"
[ ! -e "$PRIMARY" ] && [ ! -e "$LEGACY" ] && ok "...and released afterwards" || bad "...and released afterwards" "still there"

seed
hold 3 "$PRIMARY"
add_with 'pass'
is "add stops before logging you out when Claude Code holds the lock"  "$(live_token)" "tok-A"
wait "$HOLDER"

seed
mkdir "$PRIMARY"; age_by 300 "$PRIMARY"
"$HOP" doctor 2>&1 | grep -q "stale lock" && ok "doctor reports a lock nobody has touched for minutes" \
  || bad "doctor reports a lock nobody has touched for minutes" "$("$HOP" doctor 2>&1)"
"$HOP" doctor --fix >/dev/null 2>&1
[ ! -e "$PRIMARY" ] && ok "doctor --fix removes it" || bad "doctor --fix removes it" "still there"
mkdir "$PRIMARY"
"$HOP" doctor 2>&1 | grep -q "stale lock" && bad "doctor leaves a fresh lock alone" "reported it" || ok "doctor leaves a fresh lock alone"
rmdir "$PRIMARY"
unset CLAUDE_HOP_LOCK_WAIT

# --- 21. usage: where each account stands against its limits --------------------
# Driven in-process with a fake endpoint. The real one budgets requests from
# clients that are not Claude Code, so the command asks only when run, remembers
# the last good reading, and waits out a Retry-After.
usage_run() {  # usage_run <python that defines `responses`> [json] [name]
  # RENEWED=<token> makes a renewal succeed with that token; otherwise it fails.
  # PROBE=1 passes --probe. Neither ever reaches the network.
  HOP="$HOP" RESPONSES="$1" AS_JSON="${2:-}" ONLY="${3:-}" python3 - <<'PY'
import importlib.machinery, importlib.util, os, json, datetime
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
ca.OFFLINE = os.environ.get("USAGE_OFFLINE") == "1"
def at(**kw):
    return (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(**kw)).isoformat()
ns = {"at": at}
exec(os.environ["RESPONSES"], ns)
calls, renewals = [], []
def fake(tok, timeout=0):
    calls.append(tok)
    return ns["responses"][tok]
def fake_renew(blk, timeout=0):
    renewals.append(blk.get("refreshToken"))
    tok = os.environ.get("RENEWED")
    if not tok:
        return None, {}, "stub: renewal refused"
    return dict(blk, accessToken=tok, refreshToken="r-" + tok, expiresAt=99999999999999), {}, ""
ca.api_usage = fake
ca.refresh_block = fake_renew
ca.cmd_usage(name=os.environ["ONLY"] or None, as_json=bool(os.environ["AS_JSON"]),
             probe=os.environ.get("PROBE") == "1", no_cache=bool(os.environ.get("NO_CACHE")))
print("CALLS=%d" % len(calls))
print("RENEWALS=%s" % ",".join(renewals))
PY
}
calls_of() { printf '%s' "$1" | sed -n 's/^CALLS=//p'; }
UC="$CLAUDE_ACCOUNTS_DIR/.usage-cache"
two_ok='responses = {
  "tok-A": (200, {"five_hour": {"utilization": 42.0, "resets_at": at(hours=2, minutes=14, seconds=30)},
                  "seven_day": {"utilization": 18, "resets_at": at(days=3, hours=4, minutes=1)},
                  "seven_day_opus": None, "something_new": 5}, None),
  "tok-B": (200, {"five_hour": {"utilization": 7.4, "resets_at": at(hours=4)},
                  "seven_day": {"utilization": 90, "resets_at": at(days=1)}}, None)}'

seed; rm -f "$UC"
out="$(usage_run "$two_ok")"
printf '%s' "$out" | grep -E "alpha" | grep -q "42%.*resets 2h1[45]m.*18%.*resets 3d4h" \
  && ok "usage shows both windows and when each resets" || bad "usage shows both windows and when each resets" "$out"
printf '%s' "$out" | grep -E "beta" | grep -q "7%.*90%" && ok "...for every saved account" || bad "...for every saved account" "$out"
printf '%s' "$out" | grep -E "^\*" | grep -q alpha && ok "...with the live account starred" || bad "...with the live account starred" "$out"
is "...one request per account" "$(calls_of "$out")" "2"
[ "$(stat -c %a "$UC" 2>/dev/null || stat -f %Lp "$UC")" = "600" ] && ok "the cache is private" || bad "the cache is private" "$(ls -l "$UC")"
grep -qE "tok-A|tok-B" "$UC" && bad "the cache holds no tokens" "found one" || ok "the cache holds no tokens"
"$HOP" list 2>&1 | grep -qi "usage" && bad "list ignores the cache" "listed" || ok "list ignores the cache"

out="$(usage_run "$two_ok")"
is "a reading under a minute old is not asked for again" "$(calls_of "$out")" "0"
printf '%s' "$out" | grep -q "42%" && ok "...and is still shown" || bad "...and is still shown" "$out"

out="$(NO_CACHE=1 usage_run "$two_ok")"
is "--no-cache bypasses the usage cache" "$(calls_of "$out")" "2"

# a 429 is remembered, and the last good reading stays on screen
python3 -c "
import json,os
p=os.environ['CLAUDE_ACCOUNTS_DIR']+'/.usage-cache'; d=json.load(open(p))
for v in d.values(): v['fetchedAt'] -= 600
json.dump(d,open(p,'w'))"
throttled='responses = {"tok-A": (429, {}, 1500.0), "tok-B": (429, {}, 1500.0)}'
out="$(usage_run "$throttled")"
is "a 429 is asked about once per account" "$(calls_of "$out")" "2"
printf '%s' "$out" | grep -E "alpha" | grep -q "42%.*throttled.*2[45]m.*last reading 10m ago" \
  && ok "...the last good reading stays, with its age" || bad "...the last good reading stays, with its age" "$out"
out="$(usage_run "$throttled")"
is "...and nobody asks again before the Retry-After" "$(calls_of "$out")" "0"
printf '%s' "$out" | grep -q "throttled" && ok "...and the table still says why" || bad "...and the table still says why" "$out"

seed; rm -f "$UC"
out="$(usage_run "$throttled")"
printf '%s' "$out" | grep -E "alpha" | grep -q "throttled" \
  && printf '%s' "$out" | grep -E "alpha" | grep -q -- " -  .* - " \
  && ok "a throttled first run shows dashes, not an error" || bad "a throttled first run shows dashes, not an error" "$out"
seed; rm -f "$UC"
usage_run 'responses = {"tok-A": (429, {}, None), "tok-B": (429, {}, None)}' >/dev/null
is "...and a 429 without Retry-After still backs off" "$(calls_of "$(usage_run "$throttled")")" "0"

seed; rm -f "$UC"; poke beta expiresAt "1"
out="$(usage_run "$two_ok")"
is "an aged-out token is not sent" "$(calls_of "$out")" "1"
printf '%s' "$out" | grep -E "beta" | grep -q "aged out.*renewing it failed" && ok "...and the row says renewing it failed" || bad "...and the row says renewing it failed" "$out"

seed; rm -f "$UC"
out="$(usage_run 'responses = {"tok-A": (401, {}, None), "tok-B": (0, {"error": "x"}, None)}')"
printf '%s' "$out" | grep -E "alpha" | grep -q "rejected" && printf '%s' "$out" | grep -E "beta" | grep -q "could not reach" \
  && ok "a rejected token and an unreachable server read differently" || bad "a rejected token and an unreachable server read differently" "$out"

seed; rm -f "$UC"
out="$(usage_run "$two_ok" json)"
printf '%s' "$out" | sed '/^CALLS=/d; /^RENEWALS=/d' | python3 -c "
import json,sys
d=json.load(sys.stdin)['accounts']
a=[x for x in d if x['name']=='alpha'][0]
assert a['active'] is True and a['windows']['five_hour']['pct']==42.0 and a['note'] is None
assert 'seven_day_opus' not in a['windows'] and 'something_new' not in a['windows']
print('ok')" 2>/dev/null | grep -q ok && ok "--json carries the windows and skips what is not one" || bad "--json carries the windows and skips what is not one" "$out"

seed; rm -f "$UC"
out="$(usage_run "$two_ok" "" beta)"
is "naming an account asks about that one only" "$(calls_of "$out")" "1"
printf '%s' "$out" | grep -q alpha && bad "...and shows only it" "$out" || ok "...and shows only it"
"$HOP" usage nosuch >/dev/null 2>&1 && bad "an unknown account is an error" "exit 0" || ok "an unknown account is an error"

seed; rm -f "$UC"
out="$(USAGE_OFFLINE=1 usage_run "$two_ok")"
is "offline mode makes no request" "$(calls_of "$out")" "0"
printf '%s' "$out" | grep -q "offline" && ok "...and says so" || bad "...and says so" "$out"
seed

# --- 21b. usage reads idle accounts too ------------------------------------------
# An idle account's access token ages out 8 hours after its last renewal, and
# the endpoint will not take it, so usage renews it first. Never the live login
# and never one a `run` session holds: rotating a token under either signs it out.
renewals_of() {  # the renewals a usage_run made; "missing" if it never got that far
  printf '%s' "$1" | grep -q '^RENEWALS=' || { echo missing; return; }
  printf '%s' "$1" | sed -n 's/^RENEWALS=//p'
}
renewed_ok='responses = {"tok-A": (200, {"five_hour": {"utilization": 10, "resets_at": at(hours=1)}}, None),
  "tok-B2": (200, {"five_hour": {"utilization": 33, "resets_at": at(hours=3)}}, None)}'
seed; rm -f "$UC"; poke beta expiresAt "1"
out="$(RENEWED=tok-B2 usage_run "$renewed_ok")"
is "an idle account's aged-out token is renewed first" "$(renewals_of "$out")" "r-beta"
printf '%s' "$out" | grep -E "beta" | grep -q "33%" && ok "...and its usage is read with the new one" || bad "...and its usage is read with the new one" "$out"
is "...which is saved, since the old refresh token is now dead" "$(saved_token beta)" "tok-B2"
is "the live login is never renewed by usage" "$(live_token)" "tok-A"

seed; rm -f "$UC"; poke alpha expiresAt "1"
out="$(RENEWED=tok-X usage_run "$two_ok")"
is "...not even when its access token has aged out" "$(renewals_of "$out")" ""
printf '%s' "$out" | grep -E "alpha" | grep -q "Claude Code renews it" && ok "...and the row says who will" || bad "...and the row says who will" "$out"

seed; rm -f "$UC"; poke beta expiresAt "1"
mkdir -p "$CLAUDE_ACCOUNTS_DIR/.run/beta/.hop-pids"; : > "$CLAUDE_ACCOUNTS_DIR/.run/beta/.hop-pids/$$"
out="$(RENEWED=tok-X usage_run "$two_ok")"
is "an account open in a run session is not renewed" "$(renewals_of "$out")" ""
printf '%s' "$out" | grep -E "beta" | grep -q "run. session" && ok "...and the row says why" || bad "...and the row says why" "$out"
rm -rf "$CLAUDE_ACCOUNTS_DIR/.run"

# Team seats have no seven_day window; their weekly caps are rows in `limits`.
team='responses = {
  "tok-A": (200, {"five_hour": {"utilization": 100.0, "resets_at": at(hours=2)}, "seven_day": None,
                  "limits": [{"kind": "session", "group": "session", "percent": 100, "severity": "critical",
                              "resets_at": at(hours=2), "scope": None, "is_active": True},
                             {"kind": "weekly_scoped", "group": "weekly", "percent": 29, "severity": "normal",
                              "resets_at": at(days=6, hours=1), "scope": {"model": {"id": None, "display_name": "Fable"},
                              "surface": None}, "is_active": False},
                             {"kind": "odd", "percent": "n/a"}, "junk"]}, None),
  "tok-B": (200, {"five_hour": None, "seven_day": None}, None)}'
seed; rm -f "$UC"
out="$(usage_run "$team")"
printf '%s' "$out" | grep -E "alpha" | grep -q "100%.*29% Fable  resets 6d" \
  && ok "a weekly meter scoped to one model shows in the 7-day column" || bad "a weekly meter scoped to one model shows in the 7-day column" "$out"
printf '%s' "$out" | grep -E "beta" | grep -qE "^ +beta +- +-$" \
  && ok "...and a reply with no windows leaves the row empty, with no error" || bad "...and a reply with no windows leaves the row empty, with no error" "$out"
out="$(usage_run "$team" json)"
printf '%s' "$out" | sed '/^CALLS=/d; /^RENEWALS=/d' | python3 -c "
import json,sys
a=[x for x in json.load(sys.stdin)['accounts'] if x['name']=='alpha'][0]
l=a['limits']; assert [r['kind'] for r in l]==['session','weekly_scoped'], l
assert l[1]['scope']=='Fable' and l[1]['pct']==29.0 and a['source']=='usage' and a['limitsAt'], a
print('ok')" 2>/dev/null | grep -q ok && ok "--json carries the limits rows, and skips what is not one" || bad "--json carries the limits rows, and skips what is not one" "$out"

# a window whose reset time has passed is empty again
python3 -c "
import json,os
p=os.environ['CLAUDE_ACCOUNTS_DIR']+'/.usage-cache'; d=json.load(open(p))
d['alpha']['windows']['five_hour']['resetsAt']='2020-01-01T00:00:00+00:00'; d['alpha']['fetchedAt']-=600
d['alpha']['throttledUntil']=d['alpha']['fetchedAt']+10**6
json.dump(d,open(p,'w'))"
out="$(usage_run "$team")"
printf '%s' "$out" | grep -E "alpha" | grep -q "0%  reset, was 100%" \
  && ok "a window past its reset reads as empty, with what it was" || bad "a window past its reset reads as empty, with what it was" "$out"

# --- 21c. usage --probe: the figures through Claude Code itself ------------------
# The stand-in claude prints what Claude Code's stream-json prints and records
# the environment it was given.
PB="$TMP/probebin"; PO="$TMP/probe-out"; mkdir -p "$PB" "$PO"
cat > "$PB/claude" <<'STUB'
#!/usr/bin/env python3
import json, os, sys, time
out = os.environ["PROBE_OUT"]
json.dump({"argv": sys.argv[1:], "token": os.environ.get("CLAUDE_CODE_OAUTH_TOKEN"),
           "home": os.environ.get("CLAUDE_CONFIG_DIR"), "apikey": os.environ.get("ANTHROPIC_API_KEY"),
           "stdin": sys.stdin.read()}, open(os.path.join(out, "seen-" + os.environ["CLAUDE_CODE_OAUTH_TOKEN"]), "w"))
mode = os.environ.get("PROBE_MODE", "ok")
if mode == "fail":
    print(json.dumps({"type": "result", "is_error": True, "result": "Invalid API key"}))
    sys.exit(1)
now = int(time.time())
info = {"status": "allowed", "resetsAt": now + 3600, "rateLimitType": "five_hour",
        "unifiedWindows": {"five_hour": {"utilization": 0.37, "resetsAt": now + 3600}}}
if mode == "rejected":
    info = {"status": "rejected", "resetsAt": now + 7200, "rateLimitType": "five_hour", "unifiedWindows": {}}
print(json.dumps({"type": "system", "subtype": "init"}))
print(json.dumps({"type": "rate_limit_event", "rate_limit_info": info}))
print(json.dumps({"type": "result", "is_error": mode == "rejected", "result": "ok"}))
STUB
chmod +x "$PB/claude"
probe_run() {  # probe_run <command...>: with the stand-in claude first on the PATH
  ( export PATH="$PB:$PATH" PROBE_OUT="$PO" PROBE=1 ANTHROPIC_API_KEY=sk-should-not-pass; "$@" )
}
seen() { jget "$PO/seen-$1" "$2"; }

seed; rm -f "$UC" "${PO:?}"/seen-*
out="$(probe_run usage_run "$throttled")"
printf '%s' "$out" | grep -E "alpha" | grep -q "37%  resets .*read through claude" \
  && ok "--probe reads a throttled account through claude" || bad "--probe reads a throttled account through claude" "$out"
is "...as that account, from its access token" "$(seen tok-B token)" "tok-B"
is "...with no API key from this shell" "$(seen tok-A apikey)" "None"
home="$(seen tok-A home)"
{ [ -n "$home" ] && [ "$home" != "$TMP" ] && [ ! -e "$home" ]; } \
  && ok "...in a throwaway config home that is gone afterwards" || bad "...in a throwaway config home that is gone afterwards" "$home"
seen tok-A argv | grep -q "'--tools', ''" && ok "...with no tools" || bad "...with no tools" "$(seen tok-A argv)"
is "...and the endpoint is asked once each, as before" "$(calls_of "$out")" "2"
out="$(probe_run usage_run "$throttled")"
is "a probe reading counts as fresh for a minute" "$(calls_of "$out")" "0"
python3 -c "
import json,os
p=os.environ['CLAUDE_ACCOUNTS_DIR']+'/.usage-cache'; d=json.load(open(p))
assert d['alpha']['source']=='probe' and d['alpha']['throttledUntil'] and d['alpha']['windows']['five_hour']['pct']==37.0
print('ok')" 2>/dev/null | grep -q ok && ok "...and is cached as a probe reading, the throttle kept" || bad "...and is cached as a probe reading, the throttle kept" "$(cat "$UC")"

seed; rm -f "$UC"
out="$(PROBE_MODE=rejected probe_run usage_run "$throttled")"
printf '%s' "$out" | grep -E "alpha" | grep -q "100%  resets 1h5[89]m" \
  && ok "a probe the server refused marks that window full" || bad "a probe the server refused marks that window full" "$out"
seed; rm -f "$UC"
out="$(PROBE_MODE=fail probe_run usage_run "$throttled")"
printf '%s' "$out" | grep -E "alpha" | grep -q "throttled.*probe: claude gave no rate-limit figures (Invalid API key)" \
  && ok "a failed probe says what claude said" || bad "a failed probe says what claude said" "$out"
seed; rm -f "$UC" "${PO:?}"/seen-*
probe_run usage_run "$two_ok" >/dev/null
[ -z "$(ls "$PO")" ] && ok "no probe when the endpoint answers" || bad "no probe when the endpoint answers" "$(ls "$PO")"
seed; rm -f "$UC"

# --- 21d. next: hop to the login with the most room ---------------------------------
next_run() {  # next_run <python that defines `responses`> [names...]
  local resp="$1"; shift
  HOP="$HOP" RESPONSES="$resp" NAMES="$*" python3 - <<'PY' 2>&1
import importlib.machinery, importlib.util, os, datetime
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
ca.OFFLINE = False
def at(**kw):
    return (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(**kw)).isoformat()
ns = {"at": at}
exec(os.environ["RESPONSES"], ns)
asked = []
def fake(tok, timeout=0):
    asked.append(tok)
    return ns["responses"].get(tok, (429, {}, 600.0))
ca.api_usage = fake
ca.probe_usage = lambda tok: (ns.get("probes", {}).get(tok), "stub: no probe")
ca.refresh_block = lambda blk, timeout=0: (None, {}, "stub")
try:
    ca.cmd_next(names=os.environ["NAMES"].split(), yes=True)
except SystemExit as e:
    print("EXIT=%s" % e.code)
print("ASKED=%s" % ",".join(sorted(asked)))
PY
}
add_gamma() {
  python3 - <<'PY'
import json, os
d = os.environ['CLAUDE_ACCOUNTS_DIR']
json.dump({"name": "gamma", "email": "gamma@x.com", "plan": "team", "accountUuid": "uuid-G",
           "claudeAiOauth": {"accessToken": "tok-G", "refreshToken": "r-gamma", "expiresAt": 99999999999999}},
          open(f"{d}/gamma.json", "w"))
PY
  chmod 600 "$CLAUDE_ACCOUNTS_DIR/gamma.json"
}
three='responses = {
  "tok-B": (200, {"five_hour": {"utilization": 80, "resets_at": at(hours=1)}}, None),
  "tok-G": (200, {"five_hour": {"utilization": 12, "resets_at": at(hours=4)}}, None)}'

seed; rm -f "$UC"; add_gamma
out="$(next_run "$three")"
printf '%s' "$out" | grep -q "EXIT=2" && printf '%s' "$out" | grep -q "which logins it may choose from" \
  && ok "next asks for its list the first time" || bad "next asks for its list the first time" "$out"
is "...and hops nowhere" "$(live_token)" "tok-A"
out="$(next_run "$three" alpha beta gamma)"
is "next hops to the login with the most room" "$(live_token)" "tok-G"
printf '%s' "$out" | grep -qE "beta +5h 80%" && ok "...and says where the others stand" || bad "...and says where the others stand" "$out"
printf '%s' "$out" | grep -q "ASKED=tok-B,tok-G" && ok "...asking only about the others, not the live one" || bad "...asking only about the others, not the live one" "$out"
is "...and remembers the list" "$(tr '\n' ' ' < "$CLAUDE_ACCOUNTS_DIR/next")" "alpha beta gamma "
"$HOP" list 2>/dev/null | grep -qw "next" && bad "the list file is not an account" "listed" || ok "the list file is not an account"

rm -f "$UC"
out="$(next_run "$three")"
is "next with no names uses the remembered list" "$(live_token)" "tok-B"
printf '%s' "$out" | grep -q "gamma  " && bad "...leaving out the login it is on" "$out" || ok "...leaving out the login it is on"

seed; rm -f "$UC"; add_gamma
close='responses = {
  "tok-B": (200, {"five_hour": {"utilization": 46, "resets_at": at(minutes=40)}}, None),
  "tok-G": (200, {"five_hour": {"utilization": 41, "resets_at": at(hours=4)}}, None)}'
next_run "$close" alpha beta gamma >/dev/null
is "within ten points, the window that resets first goes first" "$(live_token)" "tok-B"

# An old reading is not a reading: gamma read 5% two hours ago, and nothing can read it now.
seed; rm -f "$UC"; add_gamma
python3 -c "
import json, os, time
now = time.time()
json.dump({'gamma': {'windows': {'five_hour': {'pct': 5.0, 'resetsAt': None}}, 'fetchedAt': now - 7200,
                     'throttledUntil': now + 1800}},
          open(os.environ['CLAUDE_ACCOUNTS_DIR'] + '/.usage-cache', 'w'))"
stale='responses = {"tok-B": (200, {"five_hour": {"utilization": 60, "resets_at": at(hours=1)}}, None)}'
next_run "$stale" alpha beta gamma >/dev/null
is "a reading from two hours ago is not trusted" "$(live_token)" "tok-B"

seed; rm -f "$UC"; add_gamma
full='responses = {
  "tok-B": (200, {"five_hour": {"utilization": 97, "resets_at": at(hours=1, minutes=5)}}, None),
  "tok-G": (200, {"five_hour": {"utilization": 3, "resets_at": at(hours=4)},
                  "limits": [{"kind": "weekly_all", "group": "weekly", "percent": 100, "resets_at": at(days=2)}]}, None)}'
out="$(next_run "$full" alpha beta gamma)"
printf '%s' "$out" | grep -q "EXIT=1" && printf '%s' "$out" | grep -q "beta is the first to reset, in 1h0[45]m" \
  && ok "when every login is full, next stays and says when one frees up" || bad "when every login is full, next stays and says when one frees up" "$out"
printf '%s' "$out" | grep -qE "gamma +weekly limit reached" && ok "...counting an all-model weekly limit as full" || bad "...counting an all-model weekly limit as full" "$out"
is "...and hops nowhere" "$(live_token)" "tok-A"

seed; rm -f "$UC"; add_gamma
unknown='responses = {"tok-B": (200, {"five_hour": {"utilization": 60, "resets_at": at(hours=1)}}, None)}
probes = {}'
out="$(next_run "$unknown" alpha beta gamma)"
is "a login with no current reading is not chosen blind" "$(live_token)" "tok-B"
printf '%s' "$out" | grep -qE "gamma +throttled.*probe: stub" && ok "...and the reason is shown" || bad "...and the reason is shown" "$out"
seed; rm -f "$UC"; add_gamma
probed='responses = {"tok-B": (200, {"five_hour": {"utilization": 60, "resets_at": at(hours=1)}}, None)}
probes = {"tok-G": {"five_hour": {"pct": 5.0, "resetsAt": at(hours=2)}}}'
next_run "$probed" alpha beta gamma >/dev/null
is "...but a throttled one is read through claude, and can win" "$(live_token)" "tok-G"
out="$(next_run "$three" alpha nosuch)"
printf '%s' "$out" | grep -q "EXIT=2" && printf '%s' "$out" | grep -q "not saved: nosuch" \
  && ok "next refuses a name that is not saved" || bad "next refuses a name that is not saved" "$out"
seed; rm -f "$UC" "$CLAUDE_ACCOUNTS_DIR/next" "$CLAUDE_ACCOUNTS_DIR/gamma.json"

# --- 21e. the picker shows the last 5-hour reading --------------------------------
seed; rm -f "$UC"
usage_run "$two_ok" >/dev/null
pick_out="$(HOP="$HOP" python3 - <<'PY' 2>&1
import builtins, importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
real = sys.stdout
seen = []
class Tty:
    def isatty(self):
        return True
    def write(self, s):
        seen.append(s)
        return len(s)
    def flush(self):
        pass
sys.stdin = sys.stdout = Tty()
builtins.input = lambda prompt="": ""
def no_api(*a, **k):
    raise AssertionError("the picker asked the API")
ca.api_usage = no_api
try:
    ca.cmd_pick()
finally:
    real.write("".join(seen))
PY
)"
printf '%s' "$pick_out" | grep -q "5H USED" && printf '%s' "$pick_out" | grep -E "beta" | grep -q "7%" \
  && ok "the picker shows each login's last 5-hour reading" || bad "the picker shows each login's last 5-hour reading" "$pick_out"
printf "%s" "$pick_out" | grep -q "WEEK USED" && ok "...and the weekly use beside it" || bad "...and the weekly use beside it" "$pick_out"
printf '%s' "$pick_out" | grep -q "asked the API" && bad "...from the cache, without asking" "$pick_out" || ok "...from the cache, without asking"
rm -f "$UC"

# --- 21f. renew after a run session keeps the newer login --------------------------
# A run home keeps the login its session last used. Once `renew` (or `usage`) has
# renewed the saved copy, the home's copy is older and its refresh token retired.
# 1.7.2 copied it back over the profile on the next renew, which signed it out.
seed
out="$(HOP="$HOP" python3 - <<'PY' 2>&1
import importlib.machinery, importlib.util, os, time
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
now = int(time.time() * 1000)
old = {"accessToken": "tok-B-old", "refreshToken": "r-B-old", "expiresAt": now - 16 * 3600_000,
       "refreshTokenExpiresAt": now + 20 * 86400_000}
ca.save_profile("beta", old, {})
ca.prepare_run_home("beta", old)
ca.save_profile("beta", dict(old, accessToken="tok-B-new", refreshToken="r-B-new", expiresAt=now - 1000), {})
sent = []
ca.OFFLINE = False
ca.refresh_block = lambda blk, timeout=0: (sent.append(blk["refreshToken"]), (None, {}, "stub"))[1]
try:
    ca.cmd_renew(name="beta")
except SystemExit:
    pass
print("sent:", sent)
print("kept:", ca.peek_profile("beta")["claudeAiOauth"]["refreshToken"])
PY
)"
printf '%s' "$out" | grep -q "sent: \['r-B-new'\]" && printf '%s' "$out" | grep -q "kept: r-B-new" \
  && ok "renew keeps a profile that is newer than its run home's login" || bad "renew keeps a profile that is newer than its run home's login" "$out"
rm -rf "$CLAUDE_ACCOUNTS_DIR/.run"
seed

# --- 21g. list --verify: identity cache and bypass -----------------------------
verify_run() {  # verify_run <python defining `responses`> [json] [no_cache]
  HOP="$HOP" RESPONSES="$1" AS_JSON="${2:-}" NO_CACHE="${3:-}" python3 - <<'PY'
import importlib.machinery, importlib.util, os, json
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
ca.OFFLINE = os.environ.get("VERIFY_OFFLINE") == "1"
ns = {}
exec(os.environ["RESPONSES"], ns)
calls = []
def fake(tok, timeout=0):
    calls.append(tok)
    return ns["responses"][tok]
ca.api_profile = fake
ca.cmd_list(verify=True, as_json=bool(os.environ["AS_JSON"]), no_cache=bool(os.environ["NO_CACHE"]))
print("CALLS=%d" % len(calls))
PY
}
VC="$CLAUDE_ACCOUNTS_DIR/.verify-cache"
two_idents='responses = {
  "tok-A": (200, {"account": {"email": "alpha@x.com", "uuid": "uuid-A", "has_claude_max": True}, "organization": {"name": "Org A"}}),
  "tok-B": (200, {"account": {"email": "beta@x.com", "uuid": "uuid-B", "has_claude_pro": True}, "organization": {"name": "Org B"}})}'

seed; rm -f "$VC"
out="$(verify_run "$two_idents")"
is "verify makes one request per account on first run" "$(calls_of "$out")" "2"
[ -f "$VC" ] && ok "the verify cache file is written" || bad "the verify cache file is written" "missing"
[ "$(stat -c %a "$VC" 2>/dev/null || stat -f %Lp "$VC")" = "600" ] && ok "the verify cache is private" || bad "the verify cache is private" "$(ls -l "$VC" 2>/dev/null)"
grep -qE "tok-A|tok-B" "$VC" && bad "the verify cache holds no tokens" "found one" || ok "the verify cache holds no tokens"
printf '%s' "$out" | grep -E "alpha" | grep -q "ok" && ok "verify shows token state ok" || bad "verify shows token state ok" "$out"
printf '%s' "$out" | grep -E "beta" | grep -q "ok" && ok "...for every account" || bad "...for every account" "$out"

out="$(verify_run "$two_idents")"
is "a verify reading under a minute old is not asked for again" "$(calls_of "$out")" "0"
printf '%s' "$out" | grep -E "alpha" | grep -q "ok" && ok "...and is still shown from cache" || bad "...and is still shown from cache" "$out"

out="$(verify_run "$two_idents" "" 1)"
is "--no-cache bypasses the verify cache" "$(calls_of "$out")" "2"

python3 -c "
import json,os
p=os.environ['CLAUDE_ACCOUNTS_DIR']+'/.verify-cache'; d=json.load(open(p))
for v in d.values(): v['fetchedAt'] -= 600
json.dump(d,open(p,'w'))"
out="$(verify_run "$two_idents")"
is "an aged-out verify reading is asked for again" "$(calls_of "$out")" "2"

out="$(verify_run "$two_idents" json)"
is "verify --json uses cache" "$(calls_of "$out")" "0"
printf '%s' "$out" | sed '/^CALLS=/d' | python3 -c "
import json,sys
d=json.load(sys.stdin)['accounts']
a=[x for x in d if x['name']=='alpha'][0]
assert a['tokenState'] == 'ok'
print('ok')" 2>/dev/null | grep -q ok && ok "verify --json outputs cached tokenState" || bad "verify --json outputs cached tokenState" "$out"

seed; rm -f "$VC"
out="$(VERIFY_OFFLINE=1 verify_run "$two_idents")"
is "offline mode makes no verify request" "$(calls_of "$out")" "0"

# A login that changed inside the minute is never answered from the cache: a re-login
# as someone else would otherwise show, and save, the previous login's email.
seed; rm -f "$VC"
verify_run "$two_idents" >/dev/null
poke alpha accessToken '"tok-A2"'; poke alpha expiresAt '99999999999998'
relogin='responses = {
  "tok-A2": (200, {"account": {"email": "other@x.com", "uuid": "uuid-O", "has_claude_max": True}, "organization": {}}),
  "tok-B": (200, {"account": {"email": "beta@x.com", "uuid": "uuid-B", "has_claude_pro": True}, "organization": {}})}'
out="$(verify_run "$relogin")"
is "a login that changed is asked about again" "$(calls_of "$out")" "1"
printf '%s' "$out" | grep -E "alpha" | grep -q "other@x.com" && ok "...and shows who it is now" || bad "...and shows who it is now" "$out"

# Only a definite answer is kept: an unreachable server or a 429 is asked again next time.
seed; rm -f "$VC"
verify_run 'responses = {"tok-A": (0, {"error": "x"}), "tok-B": (429, {})}' >/dev/null
out="$(verify_run "$two_idents")"
is "an unreachable or throttled answer is not cached" "$(calls_of "$out")" "2"
seed

# --- 22. run: one terminal on its own account -----------------------------------
# A hop moves every open `claude`, so two accounts at once need a config home per
# account. The stand-in `claude` records what a session sees, can renew its login
# the way Claude Code does, and exits as told. The real Claude Code was checked
# separately against a fake endpoint: three sessions, three logins, at once.
RB="$TMP/runbin"; OUT="$TMP/stub-out"; mkdir -p "$RB" "$OUT"
cat > "$RB/claude" <<'STUB'
#!/usr/bin/env python3
import json, os, sys, time
out = os.environ["STUB_OUT"]
home = os.environ.get("CLAUDE_CONFIG_DIR", "none")
open(out + "/config_dir", "w").write(home)
open(out + "/args", "w").write("|".join(sys.argv[1:]))
creds = os.path.join(home, ".credentials.json")
try:
    token = json.load(open(creds))["claudeAiOauth"]["accessToken"]
except Exception:
    token = "none"
open(out + "/token_seen", "w").write(token)
if os.environ.get("STUB_ROTATE"):
    doc = json.load(open(creds))
    doc["claudeAiOauth"].update(accessToken=os.environ["STUB_ROTATE"],
                                refreshToken="r-" + os.environ["STUB_ROTATE"], expiresAt=100000000000000)
    json.dump(doc, open(creds, "w"))
time.sleep(float(os.environ.get("STUB_SLEEP", "0")))
sys.exit(int(os.environ.get("STUB_EXIT", "0")))
STUB
chmod +x "$RB/claude"
runhop() { env PATH="$RB:$PATH" STUB_OUT="$OUT" "$@"; }   # runhop [VAR=x ...] "$HOP" run ...
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
RH="$CLAUDE_ACCOUNTS_DIR/.run"
printf '# shared\n' > "$TMP/CLAUDE.md"; echo '{}' > "$TMP/settings.json"
mkdir -p "$TMP/projects" "$TMP/skills/s"; echo sentinel > "$TMP/projects/sentinel.jsonl"; echo skill > "$TMP/skills/s/SKILL.md"
echo '{"oauthAccount": {"emailAddress": "alpha@x.com"}, "mcpServers": {"demo": {"command": "true"}}, "userID": "u1"}' > "$TMP/.claude.json"
set_run_login() {  # set_run_login <name> <token> <expiresAt>: what a session leaves in its home
  CH_N="$1" CH_T="$2" CH_E="$3" python3 -c "
import json, os
p = os.environ['CLAUDE_ACCOUNTS_DIR'] + '/.run/' + os.environ['CH_N'] + '/.credentials.json'
d = json.load(open(p)); d['claudeAiOauth'].update(accessToken=os.environ['CH_T'], expiresAt=int(os.environ['CH_E'])); json.dump(d, open(p, 'w'))"
}

seed
runhop "$HOP" run beta -p "hi there" --model x >/dev/null 2>&1
is "run starts claude under the account's own config dir"  "$(cat "$OUT/config_dir")" "$RH/beta"
is "...with every argument passed through, flags included" "$(cat "$OUT/args")" "-p|hi there|--model|x"
is "...and the account's login in that home"               "$(cat "$OUT/token_seen")" "tok-B"
is "the live login is untouched"                           "$(live_token)" "tok-A"
is "...and so is the active pointer"                       "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "alpha"
is "the run home is private"   "$(mode_of "$RH/beta")" "700"
is "...and so is its login"    "$(mode_of "$RH/beta/.credentials.json")" "600"
for e in CLAUDE.md settings.json projects skills; do
  [ "$(readlink "$RH/beta/$e")" = "$TMP/$e" ] && ok "$e is shared with your real config" \
    || bad "$e is shared with your real config" "$(readlink "$RH/beta/$e" || echo 'not a link')"
done
{ [ -f "$RH/beta/.credentials.json" ] && [ ! -L "$RH/beta/.credentials.json" ]; } \
  && ok "the login itself is never a link into your own" || bad "the login itself is never a link into your own" "linked"
python3 -c "
import json, os
d = json.load(open(os.environ['CLAUDE_ACCOUNTS_DIR'] + '/.run/beta/.claude.json'))
assert 'oauthAccount' not in d and d['mcpServers']['demo'] and d['userID'] == 'u1'" 2>/dev/null \
  && ok "the global config is copied without the signed-in account" || bad "the global config is copied without the signed-in account" "$(cat "$RH/beta/.claude.json")"
runhop "$HOP" run beta -- --resume >/dev/null 2>&1
is "-- ends our options and starts claude's" "$(cat "$OUT/args")" "--resume"
runhop STUB_EXIT=7 "$HOP" run beta >/dev/null 2>&1; is "the exit code is claude's" "$?" "7"
runhop "$HOP" run >/dev/null 2>&1; is "run without an account is a usage error" "$?" "2"
runhop "$HOP" run nosuch >/dev/null 2>&1 && bad "run on an unknown account fails" "exit 0" || ok "run on an unknown account fails"

# a login the session renewed is saved back, and the next session starts from it
seed
runhop STUB_ROTATE=tok-B2 "$HOP" run beta >/dev/null 2>&1
is "a login the session renewed is saved back to the profile" "$(saved_token beta)" "tok-B2"
is "...with the rest of the profile intact"                    "$(jget "$CLAUDE_ACCOUNTS_DIR/beta.json" email)" "beta@x.com"
is "...and the live login still untouched"                     "$(live_token)" "tok-A"
runhop "$HOP" run beta >/dev/null 2>&1
is "the next session starts from the renewed login" "$(cat "$OUT/token_seen")" "tok-B2"

# logging in again outside the session beats what the session holds
python3 -c "
import json, os
p = os.environ['CLAUDE_ACCOUNTS_DIR'] + '/beta.json'; d = json.load(open(p))
d['claudeAiOauth'].update(accessToken='tok-B3', expiresAt=100000000000009); json.dump(d, open(p, 'w'))"
runhop "$HOP" run beta >/dev/null 2>&1
is "a newer login in the profile replaces the session's" "$(cat "$OUT/token_seen")" "tok-B3"

# a session that was killed before it could save: the home holds the newest login
set_run_login beta tok-B4 100000000000020
runhop "$HOP" run beta >/dev/null 2>&1
is "a login left in the home by a killed session is kept" "$(cat "$OUT/token_seen")" "tok-B4"
is "...and the profile catches up"                        "$(saved_token beta)" "tok-B4"

# the live account is not given a second home
seed; rm -rf "$RH"
runhop "$HOP" run alpha -p x >/dev/null 2>&1
is "run on the live account is plain claude" "$(cat "$OUT/config_dir")" "$TMP"
is "...with the arguments passed through"    "$(cat "$OUT/args")" "-p|x"
[ ! -e "$RH/alpha" ] && ok "...and it makes no second home" || bad "...and it makes no second home" "$(ls "$RH")"

# while a session is open, its account is left alone
seed
runhop STUB_SLEEP=4 "$HOP" run beta >/dev/null 2>&1 &
RUNPID=$!
for _ in $(seq 80); do [ -n "$(ls "$RH/beta/.hop-pids" 2>/dev/null)" ] && break; sleep 0.1; done
out="$("$HOP" use beta 2>&1)"; rc=$?
{ [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "run\` session"; } \
  && ok "use refuses an account that is open in a run session" || bad "use refuses an account that is open in a run session" "rc=$rc $out"
is "...and changes nothing" "$(live_token)" "tok-A"
"$HOP" rm beta -y >/dev/null 2>&1 && bad "rm refuses it too" "deleted" || ok "rm refuses it too"
"$HOP" rename beta zeta >/dev/null 2>&1 && bad "rename refuses it too" "renamed" || ok "rename refuses it too"
wait "$RUNPID"
[ -z "$(ls "$RH/beta/.hop-pids" 2>/dev/null)" ] && ok "a session takes itself off the list when it ends" \
  || bad "a session takes itself off the list when it ends" "$(ls "$RH/beta/.hop-pids")"
"$HOP" rename beta zeta >/dev/null 2>&1
{ [ -d "$RH/zeta" ] && [ ! -e "$RH/beta" ]; } && ok "rename moves the run home with the account" || bad "rename moves the run home with the account" "$(ls -A "$RH")"
"$HOP" rm zeta -y >/dev/null 2>&1
[ ! -e "$RH/zeta" ] && ok "rm removes the run home and its copy of the login" || bad "rm removes the run home and its copy of the login" "still there"
{ [ -f "$TMP/projects/sentinel.jsonl" ] && [ -f "$TMP/CLAUDE.md" ] && [ -f "$TMP/skills/s/SKILL.md" ]; } \
  && ok "...and never follows a link into your own files" || bad "...and never follows a link into your own files" "something is gone"

# doctor sees a newer login in a run home, and --fix saves it
seed
runhop "$HOP" run beta >/dev/null 2>&1
set_run_login beta tok-B5 100000000000030
"$HOP" doctor 2>&1 | grep -q "behind the login in its run session" \
  && ok "doctor reports a run home that is ahead of its profile" || bad "doctor reports a run home that is ahead of its profile" "$("$HOP" doctor 2>&1)"
"$HOP" doctor --fix >/dev/null 2>&1
is "...and --fix saves it" "$(saved_token beta)" "tok-B5"

# extra names can be shared; credentials and identity never can
seed
echo notes > "$TMP/notes.md"
runhop CLAUDE_HOP_SHARE="notes.md,.credentials.json,../x,accounts" "$HOP" run beta >/dev/null 2>&1
[ "$(readlink "$RH/beta/notes.md")" = "$TMP/notes.md" ] && ok "CLAUDE_HOP_SHARE adds a name" || bad "CLAUDE_HOP_SHARE adds a name" "$(ls -A "$RH/beta")"
{ [ ! -L "$RH/beta/.credentials.json" ] && [ ! -e "$RH/beta/x" ] && [ ! -L "$RH/beta/accounts" ]; } \
  && ok "...but never a login, the accounts folder, or a path" || bad "...but never a login, the accounts folder, or a path" "$(ls -lA "$RH/beta")"

# macOS keeps the login in the keychain; a second login under another config dir is not handled
seed
out="$(kc run beta 2>&1)"; rc=$?
{ [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "credential file"; } \
  && ok "run says so on the keychain backend" || bad "run says so on the keychain backend" "rc=$rc $out"

# the two judgement calls, driven in-process: a renewal that must not happen, and a login as somebody else
run_inproc() {  # run_inproc <python body>
  HOP="$HOP" BODY="$1" python3 - <<'PY' 2>&1
import importlib.machinery, importlib.util, json, os
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
exec(os.environ["BODY"], {"ca": ca, "os": os, "json": json})
PY
}
seed
out="$(run_inproc '
ca.OFFLINE = False
calls = []
ca.refresh_block = lambda blk, timeout=0: (calls.append(1), (None, {}, "stub"))[1]
ca.active_name = lambda check_api=False: "alpha"
ca._register_pid("beta", os.getpid())
ca.cmd_renew(name="beta")
print("calls while open:", len(calls))
ca._unregister_pid("beta", os.getpid())
try:
    ca.cmd_renew(name="beta")
except SystemExit:
    pass
print("calls once closed:", len(calls))
')"
printf '%s' "$out" | grep -q "skipped - open in a run session" && printf '%s' "$out" | grep -q "calls while open: 0" \
  && ok "renew leaves an account alone while a session has it open" || bad "renew leaves an account alone while a session has it open" "$out"
printf '%s' "$out" | grep -q "calls once closed: 1" && ok "...and renews it once the session is closed" || bad "...and renews it once the session is closed" "$out"

seed
runhop "$HOP" run beta >/dev/null 2>&1
out="$(run_inproc '
ca.OFFLINE = False
p = ca.profile_path("beta"); d = json.load(open(p))
d["accountUuid"] = "u-beta"; d["claudeAiOauth"]["refreshTokenExpiresAt"] = 1000
json.dump(d, open(p, "w"))
ca._write_run_creds("beta", dict(d["claudeAiOauth"], accessToken="tok-STRANGER", refreshTokenExpiresAt=1000 + 20 * 86400 * 1000))
ca.identity = lambda blk: {"accountUuid": "u-other", "email": "other@x.com", "plan": "max", "tokenState": "ok"}
print("changed:", ca.capture_run_login("beta"))
print("beta now:", ca.peek_profile("beta")["claudeAiOauth"]["accessToken"])
print("home now:", ca.run_block("beta")["accessToken"])
print("other saved:", ca.peek_profile("other").get("claudeAiOauth", {}).get("accessToken"))
' 2>&1)"
{ printf '%s' "$out" | grep -q "beta now: tok-B$"; } \
  && ok "a /login as somebody else inside a session does not overwrite the account" || bad "a /login as somebody else inside a session does not overwrite the account" "$out"
printf '%s' "$out" | grep -q "other saved: tok-STRANGER" && ok "...it is saved under its own name instead" || bad "...it is saved under its own name instead" "$out"
printf '%s' "$out" | grep -q "home now: tok-B$" && ok "...and the home goes back to the account's login" || bad "...and the home goes back to the account's login" "$out"
seed

# --- 23. found by auditing the code for 2.1.0 -------------------------------------
# Each of these was reproduced against 2.0.0 first.

# A claudehop flag before `run` used to hold the lock around the whole session,
# and `run` then waited for the lock it already held.
seed
runhop "$HOP" -y run beta >/dev/null 2>&1 &
RUNPID=$!
for _ in $(seq 60); do kill -0 "$RUNPID" 2>/dev/null || break; sleep 0.1; done
if kill -0 "$RUNPID" 2>/dev/null; then
  kill "$RUNPID" 2>/dev/null
  bad "a claudehop flag before run does not hang it" "still waiting after 6s"
else
  ok "a claudehop flag before run does not hang it"
fi
wait "$RUNPID" 2>/dev/null
is "...and the session ran as that account" "$(cat "$OUT/token_seen" 2>/dev/null)" "tok-B"

# A login nobody had saved was stashed under its email's name, over a different
# account that already had that name, and the only copy of that login was gone.
seed
out="$(run_inproc '
ca.OFFLINE = False
ca.api_profile = lambda tok, timeout=0: (200, {"account": {"email": "alpha@elsewhere.org", "uuid": "u-OTHER", "has_claude_max": True}, "organization": {"name": "Other"}})
stranger = {"accessToken": "tok-STRANGER", "refreshToken": "r-STRANGER", "expiresAt": 99999999999999}
ca.set_live_oauth(stranger)
print("stashed as:", ca.sync_live_before_switch(stranger))
print("alpha:", ca.peek_profile("alpha")["claudeAiOauth"]["accessToken"])
print("alpha-2:", ca.peek_profile("alpha-2")["claudeAiOauth"]["accessToken"])
' 2>&1)"
printf '%s' "$out" | grep -q "^alpha: tok-A$" && ok "a stashed login never overwrites another account that has the name" || bad "a stashed login never overwrites another account that has the name" "$out"
printf '%s' "$out" | grep -q "^stashed as: alpha-2$" && printf '%s' "$out" | grep -q "^alpha-2: tok-STRANGER$" \
  && ok "...it is saved under the next free name" || bad "...it is saved under the next free name" "$out"
seed
rm "$CLAUDE_ACCOUNTS_DIR/active"          # the pointer is lost, and Claude Code has rotated alpha's login
out="$(run_inproc '
ca.OFFLINE = False
ca.api_profile = lambda tok, timeout=0: (200, {"account": {"email": "alpha@x.com", "uuid": "uuid-A", "has_claude_max": True}, "organization": {"name": "X"}})
newer = {"accessToken": "tok-A2", "refreshToken": "r-A2", "expiresAt": 99999999999999}
ca.set_live_oauth(newer)
print("stashed as:", ca.sync_live_before_switch(newer))
print("alpha:", ca.peek_profile("alpha")["claudeAiOauth"]["accessToken"])
print("copies:", sorted(n for n in ca.list_profiles() if n.startswith("alpha")))
' 2>&1)"
printf '%s' "$out" | grep -q "^alpha: tok-A2$" && printf '%s' "$out" | grep -q "^copies: \['alpha'\]$" \
  && ok "...but a newer login of the same account goes back to its own profile" || bad "...but a newer login of the same account goes back to its own profile" "$out"

# `rename` left the old name in the next list, so the login quietly dropped out
# of it, and lost the saved server refusal that told the next read to wait.
seed
"$HOP" next alpha beta >/dev/null 2>&1
python3 - <<'PY'
import json, os
d = os.environ["CLAUDE_ACCOUNTS_DIR"]
json.dump({"beta": {"windows": {"five_hour": {"pct": 10.0, "resetsAt": None}}, "fetchedAt": 1.0,
                    "throttledUntil": 9999999999.0}}, open(d + "/.usage-cache", "w"))
PY
"$HOP" rename beta bravo >/dev/null 2>&1
is "rename keeps the login in the next list" "$(tr '\n' ' ' < "$CLAUDE_ACCOUNTS_DIR/next")" "alpha bravo "
is "...and its saved server refusal with it" "$(jget "$CLAUDE_ACCOUNTS_DIR/.usage-cache" bravo.throttledUntil)" "9999999999.0"

# `rm ../outside` deleted ~/.claude/outside.json.
seed
echo '{"claudeAiOauth":{"accessToken":"tok-OUT"}}' > "$TMP/outside.json"
"$HOP" rm -y ../outside >/dev/null 2>&1
[ -e "$TMP/outside.json" ] && ok "rm will not leave the accounts folder" || bad "rm will not leave the accounts folder" "$TMP/outside.json was deleted"
"$HOP" use ../outside >/dev/null 2>&1
is "...nor will use" "$(live_token)" "tok-A"
runhop "$HOP" run ../outside >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && [ ! -e "$RH/../outside" ] && ok "...nor will run" || bad "...nor will run" "rc=$rc"
rm -f "$TMP/outside.json"

# Valid JSON of the wrong shape ended in a traceback.
seed
echo null > "$TMP/.credentials.json"
out="$("$HOP" list 2>&1)"
printf '%s' "$out" | grep -q "Traceback" && bad "a credential file holding null is refused, not a crash" "$out" || ok "a credential file holding null is refused, not a crash"
printf '%s' "$out" | grep -q "does not hold a JSON object" && ok "...and the message says what is wrong" || bad "...and the message says what is wrong" "$out"
seed
python3 - <<'PY'
import json, os
p = os.environ["CLAUDE_ACCOUNTS_DIR"] + "/beta.json"
d = json.load(open(p)); d["claudeAiOauth"] = None; json.dump(d, open(p, "w"))
PY
out="$("$HOP" doctor 2>&1)"
printf '%s' "$out" | grep -q "Traceback" && bad "doctor reports a saved login that is null" "$out" || ok "doctor reports a saved login that is null"
printf '%s' "$out" | grep -q "'beta' has no saved credentials" && ok "...and names the account" || bad "...and names the account" "$out"
seed

out="$(run_inproc '
ca.OFFLINE = False
for body in ({"account": {"email": "a@b.c", "uuid": "u", "has_claude_pro": True}, "organization": None},
             {"account": None, "organization": None}, []):
    ca._IDENT_CACHE.clear()
    ca.api_profile = lambda tok, timeout=0, b=body: (200, b)
    print("state:", ca.identity({"accessToken": "t"}).get("tokenState"))
' 2>&1)"
[ "$out" = "$(printf 'state: ok\nstate: ok\nstate: ok')" ] \
  && ok "a null account or organization in the profile reply is not a crash" || bad "a null account or organization in the profile reply is not a crash" "$out"

# Retry-After is seconds or an HTTP date; NaN once crashed the countdown.
out="$(run_inproc '
for v in ("120", "nan", "inf", "-5", "", None, "soon", "Wed, 21 Oct 2099 07:28:00 GMT"):
    r = ca.parse_retry_after(v)
    print(repr(v), "->", "none" if r is None else ("far" if r > 1e6 else round(r)))
' 2>&1)"
for want in "'120' -> 120" "'nan' -> none" "'inf' -> none" "'-5' -> 0" "'' -> none" "None -> none" "'soon' -> none" "'Wed, 21 Oct 2099 07:28:00 GMT' -> far"; do
  printf '%s\n' "$out" | grep -qxF -- "$want" && ok "Retry-After $want" || bad "Retry-After $want" "$out"
done

# `next` asked the usage endpoint again for a login whose reading it already
# counts as current (under 5 minutes), which is how a login earns a refusal.
seed
python3 - <<'PY'
import json, os, time
d = os.environ["CLAUDE_ACCOUNTS_DIR"]
json.dump({"beta": {"windows": {"five_hour": {"pct": 20.0, "resetsAt": None}}, "fetchedAt": time.time() - 120,
                    "source": "usage"}}, open(d + "/.usage-cache", "w"))
PY
out="$(next_run 'responses = {}' alpha beta)"
printf '%s' "$out" | grep -q '^ASKED=$' && ok "next does not ask again about a reading under five minutes old" \
  || bad "next does not ask again about a reading under five minutes old" "$out"
is "...and chooses on it" "$(live_token)" "tok-B"
seed
python3 - <<'PY'
import json, os, time
d = os.environ["CLAUDE_ACCOUNTS_DIR"]
json.dump({"beta": {"windows": {"five_hour": {"pct": 20.0, "resetsAt": None}}, "fetchedAt": time.time() - 400,
                    "source": "usage"}}, open(d + "/.usage-cache", "w"))
PY
out="$(next_run 'responses = {"tok-B": (200, {"five_hour": {"utilization": 10.0, "resets_at": at(hours=2)}}, None)}' alpha beta)"
printf '%s' "$out" | grep -q '^ASKED=tok-B$' && ok "...but asks about an older one" || bad "...but asks about an older one" "$out"
seed

# Leftovers from a killed pointer write are found by doctor, like the other temp files.
seed
echo alpha > "$CLAUDE_ACCOUNTS_DIR/next.tmp-claudehop.4242"
"$HOP" doctor 2>&1 | grep -q "stale file" && ok "doctor finds a temp file a crashed write left" || bad "doctor finds a temp file a crashed write left" "$("$HOP" doctor 2>&1)"
"$HOP" doctor --fix >/dev/null 2>&1
[ ! -e "$CLAUDE_ACCOUNTS_DIR/next.tmp-claudehop.4242" ] && ok "...and --fix removes it" || bad "...and --fix removes it" "still there"
"$HOP" use beta >/dev/null 2>&1; "$HOP" provider zz true >/dev/null 2>&1
left="$(find "$CLAUDE_ACCOUNTS_DIR" -maxdepth 1 -name '*tmp*')"
[ -z "$left" ] && ok "pointer and provider writes leave no temp file behind" \
  || bad "pointer and provider writes leave no temp file behind" "$left"
out="$(run_inproc '
def refuse(a, b):
    raise OSError("disk full")
ca.os.replace = refuse
try:
    ca.set_active_ptr("beta")
except OSError as e:
    print("raised:", e)
print("temp files:", len([f for f in os.listdir(ca.ACCOUNTS) if "tmp" in f]))
' 2>&1)"
printf '%s' "$out" | grep -q "^temp files: 0$" && ok "a pointer write that fails cleans up its temp file" \
  || bad "a pointer write that fails cleans up its temp file" "$out"
seed

# `add` looked the live login up on the network while it held Claude Code's
# refresh lock, which Claude Code then waits behind.
seed
out="$(HOP="$HOP" python3 - <<'PY' 2>&1
import importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
ca.OFFLINE = False
class Tty:
    def isatty(self):
        return True
sys.stdin = Tty()
ca.shutil.which = lambda cmd: "/bin/true"
ca.running_claude_pids = lambda: []
primary, _ = ca.claude_lock_dirs()
seen = []
def profile(tok, timeout=0):
    seen.append("held" if os.path.isdir(primary) else "free")
    return 200, {"account": {"email": "alpha@x.com", "uuid": "uuid-A", "has_claude_max": True}, "organization": {"name": "X"}}
ca.api_profile = profile
ca.subprocess.call = lambda *a, **k: None          # claude exits without a login
ca.set_live_oauth(dict(ca.live_oauth(), accessToken="tok-A-rotated"))   # Claude Code rotated it
try:
    ca.cmd_add(name="gamma", yes=True)
except SystemExit:
    pass
print("lookups:", ",".join(seen) or "none")
PY
)"
printf '%s' "$out" | grep -q "^lookups: free$" && ok "add makes no network call while it holds Claude Code's refresh lock" \
  || bad "add makes no network call while it holds Claude Code's refresh lock" "$out"
seed

# ---- the second batch from the same audit --------------------------------------

# Tab completion ran a command written into a saved account's file name:
# compgen -W expands what it is given.
seed; add_gamma
mkdir -p "$TMP/comp"; rm -f "$TMP/comp/PWNED"
echo '{}' > "$CLAUDE_ACCOUNTS_DIR/"'x$(>PWNED).json'
for src in 'eval "$("$1" shell-init)"' 'source "$2/shell/claudehop.sh"'; do
  rm -f "$TMP/comp/PWNED"
  got="$(cd "$TMP/comp" && bash -c "$src"'
COMP_WORDS=(hop use ""); COMP_CWORD=2; _claudehop_complete; echo "${COMPREPLY[*]}"' _ "$HOP" "$ROOT" 2>&1)"
  label="${src%% *}"
  [ ! -e "$TMP/comp/PWNED" ] && ok "completion does not run a command named in a file ($label)" \
    || bad "completion does not run a command named in a file ($label)" "the file name was run"
  is "...and still offers the real accounts ($label)" "$got" "alpha beta gamma"
done
rm -f "$CLAUDE_ACCOUNTS_DIR/"'x$(>PWNED).json'

# `rm` with nobody to ask used to take silence as yes.
seed; add_gamma
"$HOP" rm gamma </dev/null >/dev/null 2>&1
[ -e "$CLAUDE_ACCOUNTS_DIR/gamma.json" ] && ok "rm with no terminal and no --yes removes nothing" || bad "rm with no terminal and no --yes removes nothing" "gamma.json is gone"
"$HOP" rm -y gamma </dev/null >/dev/null 2>&1
[ ! -e "$CLAUDE_ACCOUNTS_DIR/gamma.json" ] && ok "...and --yes removes it" || bad "...and --yes removes it" "still there"

# A refresh of an account that is not the live one went to whichever name the
# pointer said, even when the pointer was stale and the live login was somebody else's.
seed
out="$(run_inproc '
ca.OFFLINE = False
ca.api_profile = lambda tok, timeout=0: (200, {"account": {"email": "other@elsewhere.org", "uuid": "uuid-OTHER", "has_claude_max": True}, "organization": {"name": "O"}})
ca.set_live_oauth({"accessToken": "tok-STRANGER", "refreshToken": "r-STRANGER", "expiresAt": 99999999999999})
sent = []
def fake_refresh(blk, timeout=0):
    sent.append(blk.get("refreshToken"))
    return {"accessToken": "tok-new", "refreshToken": "r-new", "expiresAt": 99999999999999 + 1, "refreshTokenExpiresAt": 99999999999999}, {}, ""
ca.refresh_block = fake_refresh
ca.cmd_renew(name="alpha", yes=True)
print("refreshed:", ",".join(sent))
print("alpha uuid:", ca.peek_profile("alpha").get("accountUuid"))
print("live:", ca.live_oauth()["accessToken"])
' 2>&1)"
printf '%s' "$out" | grep -q "^refreshed: r-alpha$" && printf '%s' "$out" | grep -q "^live: tok-STRANGER$" \
  && ok "renew leaves a login alone when the pointer no longer describes it" \
  || bad "renew leaves a login alone when the pointer no longer describes it" "$out"

# `use` after a `run` session that died without saving: the home holds the
# newer login, and the profile's copy has had its refresh token retired.
seed
out="$(run_inproc '
os.makedirs(ca.run_home("beta"), mode=0o700)
ca._write_run_creds("beta", {"accessToken": "tok-B-run", "refreshToken": "r-B-run", "expiresAt": 99999999999999 + 5000, "refreshTokenExpiresAt": 99999999999999})
ca.cmd_use(name="beta", yes=True)
print("live:", ca.live_oauth()["accessToken"])
print("beta:", ca.peek_profile("beta")["claudeAiOauth"]["accessToken"])
' 2>&1)"
printf '%s' "$out" | grep -q "^live: tok-B-run$" && printf '%s' "$out" | grep -q "^beta: tok-B-run$" \
  && ok "use picks up the newer login a crashed run session left in its home" \
  || bad "use picks up the newer login a crashed run session left in its home" "$out"

# A saved copy never overwrites a newer one of the same login.
seed
out="$(run_inproc '
ca.save_live_copy("alpha", {"accessToken": "tok-older", "refreshToken": "r-older", "expiresAt": 1000})
print("older:", ca.peek_profile("alpha")["claudeAiOauth"]["accessToken"])
ca.save_live_copy("alpha", {"accessToken": "tok-newer", "refreshToken": "r-newer", "expiresAt": 99999999999999 + 1})
print("newer:", ca.peek_profile("alpha")["claudeAiOauth"]["accessToken"])
' 2>&1)"
printf '%s' "$out" | grep -q "^older: tok-A$" && printf '%s' "$out" | grep -q "^newer: tok-newer$" \
  && ok "a saved login is only replaced by a later one" || bad "a saved login is only replaced by a later one" "$out"

# `next` and run sessions, and the ten-point rule.
seed; add_gamma; rm -f "$CLAUDE_ACCOUNTS_DIR/.usage-cache"
mkdir -p "$RH/gamma/.hop-pids"; : > "$RH/gamma/.hop-pids/$$"
out="$(next_run 'responses = {
  "tok-B": (200, {"five_hour": {"utilization": 80, "resets_at": at(hours=1)}}, None),
  "tok-G": (200, {"five_hour": {"utilization": 12, "resets_at": at(hours=4)}}, None)}' alpha beta gamma)"
is "next leaves out an account open in a run session" "$(live_token)" "tok-B"
printf '%s' "$out" | grep -q "leaving out gamma" && ok "...and says so" || bad "...and says so" "$out"
rm -rf "$RH/gamma"
seed; add_gamma; rm -f "$CLAUDE_ACCOUNTS_DIR/.usage-cache"
next_run 'responses = {
  "tok-B": (200, {"five_hour": {"utilization": 18, "resets_at": at(hours=4)}}, None),
  "tok-G": (200, {"five_hour": {"utilization": 22, "resets_at": at(hours=1)}}, None)}' alpha beta gamma >/dev/null
is "next prefers the window that resets sooner among logins within ten points" "$(live_token)" "tok-G"
seed; add_gamma; rm -f "$CLAUDE_ACCOUNTS_DIR/.usage-cache"
next_run 'responses = {
  "tok-B": (200, {"five_hour": {"utilization": 10, "resets_at": at(hours=4)}}, None),
  "tok-G": (200, {"five_hour": {"utilization": 60, "resets_at": at(hours=1)}}, None)}' alpha beta gamma >/dev/null
is "...but not at the cost of much more room" "$(live_token)" "tok-B"

# A signal during a refresh waits until the new login is on disk.
seed
SIGOUT="$TMP/sig.out"; rm -f "$SIGOUT"
HOP="$HOP" python3 - <<'PY' >"$SIGOUT" 2>&1 &
import importlib.machinery, importlib.util, os, time
loader = importlib.machinery.SourceFileLoader("ca", os.environ["HOP"])
ca = importlib.util.module_from_spec(importlib.util.spec_from_loader("ca", loader))
loader.exec_module(ca)
ca.OFFLINE = False
def slow(blk, timeout=0):
    print("refreshing", flush=True)
    time.sleep(1.0)
    return {"accessToken": "tok-B-new", "refreshToken": "r-B-new", "expiresAt": 99999999999999 + 1, "refreshTokenExpiresAt": 99999999999999}, {}, ""
ca.refresh_block = slow
ca.cmd_renew(name="beta", yes=True)
PY
SIGPID=$!
for _ in $(seq 40); do grep -q refreshing "$SIGOUT" 2>/dev/null && break; sleep 0.1; done
kill -TERM "$SIGPID" 2>/dev/null; wait "$SIGPID" 2>/dev/null
is "a signal in the middle of a refresh does not lose the new login" "$(jget "$CLAUDE_ACCOUNTS_DIR/beta.json" claudeAiOauth.accessToken)" "tok-B-new"

# A run home that is a link to a real folder is unlinked, not emptied.
seed
mkdir -p "$TMP/real-home/sub"; echo keep > "$TMP/real-home/sub/file"; echo keep > "$TMP/real-home/top"
mkdir -p "$RH"; ln -s "$TMP/real-home" "$RH/beta"
run_inproc 'ca.remove_run_home("beta")' >/dev/null
{ [ ! -e "$RH/beta" ] && [ -f "$TMP/real-home/sub/file" ] && [ -f "$TMP/real-home/top" ]; } \
  && ok "removing a run home that is a link leaves what it points at" \
  || bad "removing a run home that is a link leaves what it points at" "$(ls -R "$TMP/real-home" 2>&1)"
rm -rf "$TMP/real-home"

# A profile that will not parse is set aside, and the copy keeps the private mode.
seed
echo '{"claudeAiOauth": {"accessToken": "tok-broken' > "$CLAUDE_ACCOUNTS_DIR/gamma.json"; chmod 644 "$CLAUDE_ACCOUNTS_DIR/gamma.json"
run_inproc 'ca.save_profile("gamma", {"accessToken": "tok-G", "refreshToken": "r-G", "expiresAt": 99999999999999}, {})' >/dev/null
is "a profile that will not parse is kept aside as .bak" "$(grep -c 'tok-broken' "$CLAUDE_ACCOUNTS_DIR/gamma.json.bak")" "1"
is "...in private mode" "$(stat -c %a "$CLAUDE_ACCOUNTS_DIR/gamma.json.bak" 2>/dev/null || stat -f %Lp "$CLAUDE_ACCOUNTS_DIR/gamma.json.bak")" "600"
seed

# --- 22. a login the server has refused is not hopped into -------------------------
# On 2-4 Dec 2026 two saved logins had refresh tokens the server no longer knew.
# `use` asked for a renewal, was refused, said "using the saved token" and swapped
# into a login that could not work; autohop then probed, failed and swapped back,
# every three minutes, moving every open session each time. A refusal is now
# remembered against that refresh token, and such a login is not hopped into.
seed; poke beta expiresAt "1"
out="$(run_inproc '
ca.OFFLINE = False
ca.active_name = lambda check_api=False: "alpha"
ca.refresh_block = lambda blk, timeout=0: (None, {}, ca.Rejected("Refresh token not found or invalid"))
try:
    ca.cmd_use(name="beta")
except SystemExit as e:
    print("EXIT=%s" % e.code)
')"
printf '%s' "$out" | grep -q "EXIT=1" && printf '%s' "$out" | grep -q " add beta" \
  && ok "use refuses a login whose renewal the server refused" || bad "use refuses a login whose renewal the server refused" "$out"
is "...and swaps nothing" "$(live_token)" "tok-A"
is "...and stays on the account it was on" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "alpha"
grep -q '"dead"' "$CLAUDE_ACCOUNTS_DIR/beta.json" && ok "...and remembers the refusal" || bad "...and remembers the refusal" "$(cat "$CLAUDE_ACCOUNTS_DIR/beta.json")"

seed
run_inproc 'ca.mark_dead("beta", ca.peek_profile("beta")["claudeAiOauth"], "Refresh token not found or invalid")' >/dev/null
out="$(run_inproc '
ca.OFFLINE = False
calls = []
ca.active_name = lambda check_api=False: "alpha"
ca.refresh_block = lambda blk, timeout=0: (calls.append(1), (None, {}, "stub"))[1]
try:
    ca.cmd_use(name="beta")
except SystemExit as e:
    print("EXIT=%s" % e.code)
print("calls:", len(calls))
')"
printf '%s' "$out" | grep -q "EXIT=1" && printf '%s' "$out" | grep -q "calls: 0" \
  && ok "a remembered refusal stops the hop before any request, even with a fresh access token" \
  || bad "a remembered refusal stops the hop before any request, even with a fresh access token" "$out"
is "...and swaps nothing (remembered)" "$(live_token)" "tok-A"

seed; poke beta expiresAt "1"
out="$(run_inproc '
ca.OFFLINE = False
ca.active_name = lambda check_api=False: "alpha"
ca.refresh_block = lambda blk, timeout=0: (None, {}, "timed out")
ca.cmd_use(name="beta")
')"
is "a renewal that merely failed (no refusal) still hops, as before" "$(live_token)" "tok-B"
grep -q '"dead"' "$CLAUDE_ACCOUNTS_DIR/beta.json" && bad "...and is not remembered as dead" "marked" || ok "...and is not remembered as dead"

seed
run_inproc 'ca.mark_dead("beta", ca.peek_profile("beta")["claudeAiOauth"], "Refresh token not found or invalid")' >/dev/null
out="$(run_inproc '
b = ca.peek_profile("beta")["claudeAiOauth"]
ca.save_profile("beta", dict(b, accessToken="tok-B-new", refreshToken="r-B-new"), {})
print("reason:", ca.dead_reason(ca.peek_profile("beta")))
ca.active_name = lambda check_api=False: "alpha"
ca.cmd_use(name="beta")
')"
printf '%s' "$out" | grep -q "reason: None" && ok "a new login clears the remembered refusal" || bad "a new login clears the remembered refusal" "$out"
is "...and the account can be hopped to again" "$(live_token)" "tok-B-new"

seed
run_inproc 'ca.mark_dead("beta", ca.peek_profile("beta")["claudeAiOauth"], "Refresh token not found or invalid")' >/dev/null
out="$("$HOP" list --long --no-color 2>&1)"
printf '%s' "$out" | grep -E "^ +beta" | grep -q "login dead" \
  && ok "list --long calls the login dead, not auto-renewing" || bad "list --long calls the login dead, not auto-renewing" "$out"
printf '%s' "$out" | grep -q "note: beta: .*add beta" \
  && ok "list says what to do about it, without --long" || bad "list says what to do about it, without --long" "$out"
"$HOP" list --no-color 2>&1 | grep -q "note: beta: .*add beta" \
  && ok "...in the short listing too" || bad "...in the short listing too" "$("$HOP" list --no-color 2>&1)"
is "list --json marks it" "$("$HOP" list --json | python3 -c 'import json,sys; print({a["name"]: a["loginDead"] for a in json.load(sys.stdin)["accounts"]})')" "{'alpha': False, 'beta': True}"

out="$("$HOP" doctor --no-color 2>&1)"; rc=$?
printf '%s' "$out" | grep -q "error  'beta': the server no longer accepts its saved login" && is "doctor exits non-zero for it" "$rc" "1" \
  || bad "doctor reports a dead login as an error" "rc=$rc $out"

seed; add_gamma
run_inproc 'ca.mark_dead("beta", ca.peek_profile("beta")["claudeAiOauth"], "Refresh token not found or invalid")' >/dev/null
out="$(run_inproc '
ca.OFFLINE = False
asked = []
def fake(tok, timeout=0):
    asked.append(tok)
    return (200, {"five_hour": {"utilization": 12, "resets_at": "2099-01-01T00:00:00+00:00"}}, None)
ca.api_usage = fake
ca.probe_usage = lambda tok: (None, "stub: no probe")
ca.refresh_block = lambda blk, timeout=0: (None, {}, "stub")
ca.cmd_next(names=["alpha", "beta", "gamma"], yes=True)
print("ASKED=%s" % ",".join(sorted(asked)))
')"
is "next hops past a dead login" "$(live_token)" "tok-G"
printf '%s' "$out" | grep -q "ASKED=tok-G$" && ok "...without asking the server about it" || bad "...without asking the server about it" "$out"
printf '%s' "$out" | grep -q "leaving out beta" && ok "...and says why it left it out" || bad "...and says why it left it out" "$out"

seed
out="$(run_inproc '
ca.OFFLINE = False
ca.active_name = lambda check_api=False: "alpha"
ca.refresh_block = lambda blk, timeout=0: (None, {}, ca.Rejected("Refresh token not found or invalid"))
try:
    ca.cmd_renew(name="beta")
except SystemExit:
    pass
')"
printf '%s' "$out" | grep -q " add beta" && grep -q '"dead"' "$CLAUDE_ACCOUNTS_DIR/beta.json" \
  && ok "renew remembers a refusal and says to log in again" || bad "renew remembers a refusal and says to log in again" "$out"
run_inproc '
ca.OFFLINE = False
ca.active_name = lambda check_api=False: "alpha"
ca.refresh_block = lambda blk, timeout=0: (None, {}, ca.Rejected("Refresh token not found or invalid"))
try:
    ca.cmd_renew(name="alpha", yes=True)
except SystemExit:
    pass
' >/dev/null
grep -q '"dead"' "$CLAUDE_ACCOUNTS_DIR/alpha.json" && bad "renew does not mark the live login dead" "marked" || ok "renew does not mark the live login dead"

seed; poke beta expiresAt "1"
out="$(run_inproc '
ca.OFFLINE = False
ca.refresh_block = lambda blk, timeout=0: (None, {}, ca.Rejected("Refresh token not found or invalid"))
blk, note = ca.renew_idle("beta", ca.peek_profile("beta")["claudeAiOauth"], "alpha")
print("NOTE=%s" % note)
')"
printf '%s' "$out" | grep -q "NOTE=.* add beta" && grep -q '"dead"' "$CLAUDE_ACCOUNTS_DIR/beta.json" \
  && ok "usage remembers a refusal too" || bad "usage remembers a refusal too" "$out"
seed

# --- 23. a name keeps its account ----------------------------------------------------
# On 4 Dec 2026 `hop add esotericones` was run to renew that login while the browser
# was signed in to another account of the same team. The other account's login was
# saved as esotericones, with --yes or without, and nothing said so: the usage meter
# then showed one account under the other's name. A name that already has an account
# is not given a different one; the login that did arrive is kept under its own name.
seed; add_gamma
add_with "$login_new" beta '{"email": "gamma@x.com", "accountUuid": "uuid-G", "plan": "team"}'
is "add does not put another account under an existing name" "$(saved_token beta)" "tok-B"
is "...and keeps that name's own account" "$(jget "$CLAUDE_ACCOUNTS_DIR/beta.json" accountUuid)" "uuid-B"
is "...the login that arrived goes to the account it belongs to" "$(saved_token gamma)" "tok-NEW"
is "...which becomes the active one, as the live login is" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "gamma"
is "...and stays live" "$(live_token)" "tok-NEW"

seed
add_with "$login_new" beta '{"email": "zed@x.com", "accountUuid": "uuid-Z", "plan": "team"}'
is "an account saved nowhere is not put under an existing name either" "$(saved_token beta)" "tok-B"
is "...it is saved under a name of its own" "$(saved_token zed)" "tok-NEW"
is "...and is the active one" "$(cat "$CLAUDE_ACCOUNTS_DIR/active")" "zed"

seed
add_with "$login_new" beta '{"email": "beta@x.com", "accountUuid": "uuid-B", "plan": "max"}'
is "re-adding a name with its own account still replaces the login" "$(saved_token beta)" "tok-NEW"

seed
python3 - <<'PY'
import json, os
p = os.environ['CLAUDE_ACCOUNTS_DIR'] + "/beta.json"; d = json.load(open(p)); d.pop("accountUuid"); json.dump(d, open(p, "w"))
PY
add_with "$login_new" beta '{"email": "zed@x.com", "accountUuid": "uuid-Z", "plan": "team"}'
is "a name with no account on record takes the login, as before" "$(saved_token beta)" "tok-NEW"

seed
out="$(run_inproc '
ca.identity = lambda blk: {"email": "zed@x.com", "accountUuid": "uuid-Z", "plan": "team", "tokenState": "ok"}
try:
    ca.cmd_save(name="beta", yes=True)
except SystemExit as e:
    print("EXIT=%s" % e.code)
')"
printf '%s' "$out" | grep -q "EXIT=1" && printf '%s' "$out" | grep -q "beta@x.com" && printf '%s' "$out" | grep -q "zed@x.com" \
  && ok "save refuses to put another account under an existing name, and names both" || bad "save refuses to put another account under an existing name, and names both" "$out"
is "...and leaves the profile alone" "$(saved_token beta)" "tok-B"
out="$(run_inproc '
ca.identity = lambda blk: {"email": "alpha@x.com", "accountUuid": "uuid-A", "plan": "max", "tokenState": "ok"}
ca.cmd_save(name="alpha", yes=True)
')"
printf '%s' "$out" | grep -q "saved alpha" && ok "save over a name with its own account still works" || bad "save over a name with its own account still works" "$out"
seed

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
