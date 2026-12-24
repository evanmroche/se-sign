#!/bin/sh
# Tests agent-sign-git-setup with a real git and a real ssh-agent in the place of the relay.
# Everything is in a temporary HOME. SH names the shell that runs the script (default sh).
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
for t in git ssh-agent ssh-add ssh-keygen; do
  command -v "$t" >/dev/null 2>&1 || { echo "SKIP: no $t here"; exit 0; }
done
T=$(mktemp -d /tmp/agent-sign.XXXXXX)   # a short path: a socket path has a limit
trap 'kill "${SSH_AGENT_PID:-}" 2>/dev/null; rm -rf "$T"' EXIT
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1
unset GIT_CONFIG_GLOBAL XDG_CONFIG_HOME SSH_AUTH_SOCK SSH_AGENT_PID GIT_CONFIG_COUNT
mkdir -p "$HOME"
printf '#!/bin/sh\nexit 0\n' >"$T/agent-sign-git"; chmod 0755 "$T/agent-sign-git"
eval "$(ssh-agent -a "$T/agent.sock")" >/dev/null
unset SSH_AUTH_SOCK
export AGENT_SIGN_SOCK="$T/agent.sock" AGENT_SIGN_GIT="$T/agent-sign-git"
ssh-keygen -q -t ecdsa -N '' -C iphone-agent-sign-git -f "$T/git"
ssh-keygen -q -t ecdsa -N '' -C yubikey-yk-git -f "$T/yk"
agent() { SSH_AUTH_SOCK=$AGENT_SIGN_SOCK ssh-add -q "$@" 2>/dev/null; }

fails=0
eq() { if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1"; printf 'got:\n%s\nwant:\n%s\n' "$2" "$3" | sed 's/^/    /'; fails=$((fails + 1)); fi; }
has() { case "$2" in *"$3"*) echo "ok: $1" ;; *) echo "FAIL: $1"; printf '%s\n' "$2" | sed 's/^/    /'; fails=$((fails + 1)) ;; esac; }
setup() { "${SH:-sh}" "$here/agent-sign-git-setup" "$@" 2>&1; }
config() { [ ! -e "$HOME/.gitconfig" ] || git config --global --list | LC_ALL=C sort; }
fresh() { rm -rf "$HOME"; mkdir -p "$HOME"; }
gpg_user() {
  git config --global gpg.format openpgp
  git config --global user.signingkey 0xDEADBEEF
  git config --global gpg.ssh.program '/opt/op ssh/sign'
}

echo "== arguments"
gpg_user; before=$(config)
for a in --help -h; do has "$a prints the usage" "$(setup $a)" "agent-sign-git-setup --undo"; done
for a in --udno env ""; do setup "$a" >/dev/null; eq "'$a': exit status" "$?" 2; done
setup --undo --env >/dev/null; eq "two arguments: exit status" "$?" 2
eq "none of them changes the config" "$(config)" "$before"

echo "== clear errors"
out=$(setup); eq "no key: exit status" "$?" 1
has "no key" "$out" "Pair the phone first"
out=$(AGENT_SIGN_SOCK=$T/none setup)
has "no socket" "$out" "No relay socket"
if [ "$(id -u)" != 0 ]; then
  chmod 0 "$T/agent.sock"; out=$(setup); chmod 0600 "$T/agent.sock"
  has "no access to the socket" "$out" "No access"
  mkdir "$T/closed"; chmod 0 "$T/closed"; out=$(AGENT_SIGN_SOCK=$T/closed/agent.sock setup); chmod 0700 "$T/closed"
  has "no access to its folder" "$out" "No access"
fi
eq "the config is as before" "$(config)" "$before"

echo "== setup and undo"
agent "$T/git"
setup --undo >/dev/null; eq "undo with no setup changes nothing" "$(config)" "$before"
setup >/dev/null; eq "setup: exit status" "$?" 0
eq "the program" "$(git config --global gpg.ssh.program)" "$T/agent-sign-git"
agent "$T/yk"
setup >/dev/null
eq "a second setup" "$(git config --global agent-sign.prefer)" yk-git,git
eq "undo" "$(setup --undo)" removed
eq "the old settings are back" "$(config)" "$before"
fresh
setup >/dev/null; setup --undo >/dev/null
eq "no settings before, none after" "$(config)" ""

echo "== undo after a change by hand"
gpg_user; setup >/dev/null
git config --global user.signingkey 0xNEW; git config --global gpg.format openpgp
setup --undo >/dev/null
eq "the new key stays" "$(git config --global user.signingkey)" 0xNEW
eq "the new format stays" "$(git config --global gpg.format)" openpgp
eq "the old program is back" "$(git config --global gpg.ssh.program)" '/opt/op ssh/sign'

echo "== a change by hand, a second setup, and undo"
changed() {   # changed NAME KEY VALUE: only KEY differs from the old settings after the undo
  fresh; gpg_user; git config --global agent-sign.prefer mine
  setup >/dev/null; git config --global "$2" "$3"; setup >/dev/null; setup >/dev/null
  setup --undo >/dev/null; got=$(config)
  fresh; gpg_user; git config --global agent-sign.prefer mine; git config --global "$2" "$3"
  eq "$1" "$got" "$(config)"
}
changed "a new key" user.signingkey 0xB
changed "a new format" gpg.format x509
changed "a new program" gpg.ssh.program /opt/new
fresh; gpg_user
setup >/dev/null; rm "$HOME/.local/state/agent-sign/git-setup.saved"
git config --global user.signingkey 0xB; setup >/dev/null; setup --undo >/dev/null
eq "an older version's setup: our program is not put back" "$(git config --global gpg.ssh.program)" ""
eq "an older version's setup: the new key stays" "$(git config --global user.signingkey)" 0xB

echo "== undo of a setup by an older version, which saved nothing"
fresh
git config --global user.name me
setup >/dev/null; rm -f "$HOME/.local/state/agent-sign/git-setup.saved"
setup >/dev/null; setup --undo >/dev/null
eq "only the Agent Sign settings go" "$(config)" "user.name=me"

echo "== undo with only agent-sign-mac on"
mkdir -p "$HOME/.local/state/agent-sign"; : >"$HOME/.local/state/agent-sign/route.on"
git config --global gpg.ssh.program "$T/agent-sign-git"
setup --undo >/dev/null
eq "the route keeps its program" "$(git config --global gpg.ssh.program)" "$T/agent-sign-git"

echo "== a failure is reported"
fresh
setup >/dev/null
git config --global --add user.signingkey "$(git config --global user.signingkey)"
out=$(setup --undo); eq "exit status" "$?" 1
has "names the setting" "$out" "could not put back user.signingkey"

echo "== --env"
fresh
# shellcheck disable=SC2016  # the inner shell expands it
eq "sets the relay for one process tree" "$(setup --env >"$T/env"; sh -c '. "$1"; echo "$SSH_AUTH_SOCK $(git config gpg.ssh.program)"' sh "$T/env")" "$T/agent.sock $T/agent-sign-git"
eq "leaves the global config alone" "$(config)" ""

echo "== a key comment with shell code"
SSH_AUTH_SOCK=$AGENT_SIGN_SOCK ssh-add -q -D 2>/dev/null
ssh-keygen -q -t ecdsa -N '' -C "x'; touch $T/PWNED; : ' iphone-agent-sign-git" -f "$T/evil"
agent "$T/evil"
out=$(setup --env); eq "only that key: exit status" "$?" 1
has "only that key: the reason" "$out" "Pair the phone first"
agent "$T/git"
setup --env >"$T/env"
sh -c '. "$1"' sh "$T/env"
eq "nothing in the comment runs" "$([ ! -e "$T/PWNED" ] || echo ran)" ""
has "the good key is still found" "$(cat "$T/env")" "'key::$(cat "$T/git.pub")'"

[ "$fails" = 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo PASS
