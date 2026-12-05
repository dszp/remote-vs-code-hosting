#!/usr/bin/env bash
# Git SSH signing on the VM. Idempotent. Two signers:
#
#   opgate (default): opgate's `git-sign` item holds the key sealed on the VM, and each tag
#     is one passkey approval on the opgate page, from any device. `opgate-git-sign` is a
#     symlink to the opgate client, which acts as ssh-keygen for git. Set up the item first
#     (agent-gate README, "Git tag signing"): add it to items.toml, then
#     `opgate-admin ssh-new git-sign`, and pass the public key it prints as SIGNING_PUBKEY.
#
#   1p (SIGNER_BACKEND=1p): the key stays in 1Password on the Mac, as before.
#
# The 1p wrapper is written either way, so switching back is one rerun.
#
# For the 1p signer: the Mac's always-on carrier (mac/forward-agent-setup.sh, `ssh -N __VM_NAME__-fwd`) forwards
# the Mac's signing filter (mac/1p-sign-filter-setup.sh — exposes only the signing key from
# the 1Password agent) to ~/.ssh/mac-1p-agent.sock. Git signs through it with
# `ssh-keygen -Y sign`, so each signature is a TouchID prompt on the Mac and the private key
# never leaves 1Password. With the Mac offline, signing fails with a clear message instead
# of falling back to anything else.
#
# EXTRA_ALLOWED_PUBKEYS: older signing keys to keep trusting for verification, separated
# by ';' (e.g. the 1Password key after switching to opgate, so old tags still verify).
#
# Sets, in the dev user's GLOBAL git config: gpg.format=ssh, user.signingkey (the public
# key, inline), gpg.ssh.program (the wrapper below), gpg.ssh.allowedSignersFile (so
# `git tag -v` / `git log --show-signature` verify locally), and tag.gpgsign=true.
# commit.gpgsign is left alone: Claude commits often, and a TouchID per commit (or a
# failed commit whenever the Mac is asleep) isn't wanted by default — opt in per repo with
# `git config commit.gpgsign true`.
#
# RUN ON: the VM (as root via run-remote, or directly as the dev user).
#   ./deploy/run-remote.sh __VM_NAME__ deploy/88-git-ssh-signing.sh DEV_USER=__DEV_USER__ \
#       SIGNING_PUBKEY="ssh-ed25519 AAAA…" [EXTRA_ALLOWED_PUBKEYS="ssh-ed25519 AAAA…"] [SIGNER_BACKEND=1p]
# SIGNING_PUBKEY is the PUBLIC half of the signing key (not a secret).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

DEV_USER="${DEV_USER:-__DEV_USER__}"
HOME_DIR="/home/$DEV_USER"
SIGNER_BACKEND="${SIGNER_BACKEND:-opgate}"
EXTRA_ALLOWED_PUBKEYS="${EXTRA_ALLOWED_PUBKEYS:-}"
require_env SIGNING_PUBKEY
pubkey_ok() { [[ "$1" =~ ^(ssh-ed25519|ecdsa-sha2-nistp[0-9]+|ssh-rsa)\ [A-Za-z0-9+/=]+$ ]]; }
pubkey_ok "$SIGNING_PUBKEY" || die "SIGNING_PUBKEY must be '<type> <base64>' (no comment, no private key)"
IFS=';' read -r -a EXTRA_KEYS <<<"$EXTRA_ALLOWED_PUBKEYS"
for k in "${EXTRA_KEYS[@]}"; do
  k="$(echo "$k" | xargs)"; [ -z "$k" ] || pubkey_ok "$k" || die "EXTRA_ALLOWED_PUBKEYS entry is not '<type> <base64>': $k"
done
case "$SIGNER_BACKEND" in opgate|1p) ;; *) die "SIGNER_BACKEND must be opgate or 1p" ;; esac

as_user() { if [ "$(id -un)" = "$DEV_USER" ]; then "$@"; else sudo -u "$DEV_USER" -H "$@"; fi; }
need ssh-keygen; need git

SIGNER_1P="$HOME_DIR/.local/bin/git-ssh-sign-1p"
log "writing $SIGNER_1P"
as_user install -d -m 700 "$HOME_DIR/.local/bin" "$HOME_DIR/.config/git"
as_user tee "$SIGNER_1P" >/dev/null <<'WRAP'
#!/usr/bin/env bash
# gpg.ssh.program for git: ssh-keygen against the 1Password agent forwarded from the Mac
# (deploy/88-git-ssh-signing.sh). Verification needs no agent; signing does.
sock="$HOME/.ssh/mac-1p-agent.sock"
case " $* " in
  *" -Y sign "*)
    SSH_AUTH_SOCK="$sock" timeout 5 ssh-add -l >/dev/null 2>&1
    if [ $? -ge 2 ]; then   # 0 = keys listed, 1 = agent up but empty; 2+ = no agent
      echo "git-ssh-sign-1p: no live 1Password agent at $sock." >&2
      echo "  Is the Mac online, with __VM_NAME__-fwd forwarding the agent? (mac/forward-agent-setup.sh)" >&2
      exit 1
    fi ;;
esac
export SSH_AUTH_SOCK="$sock"
exec ssh-keygen "$@"
WRAP
as_user chmod 755 "$SIGNER_1P"

if [ "$SIGNER_BACKEND" = opgate ]; then
  [ -x /usr/local/bin/opgate ] || die "no /usr/local/bin/opgate; install opgate first"
  SIGNER="$HOME_DIR/.local/bin/opgate-git-sign"
  log "linking $SIGNER -> /usr/local/bin/opgate"
  as_user ln -sfn /usr/local/bin/opgate "$SIGNER"
else
  SIGNER="$SIGNER_1P"
fi

EMAIL="$(as_user git config --global user.email || true)"
[ -n "$EMAIL" ] || die "set the dev user's global git user.email first"
SIGNERS="$HOME_DIR/.config/git/allowed_signers"
log "writing $SIGNERS"
{
  printf '%s namespaces="git" %s\n' "$EMAIL" "$SIGNING_PUBKEY"
  for k in "${EXTRA_KEYS[@]}"; do
    k="$(echo "$k" | xargs)"; [ -z "$k" ] || printf '%s namespaces="git" %s\n' "$EMAIL" "$k"
  done
} | as_user tee "$SIGNERS" >/dev/null

log "configuring global git signing for $DEV_USER"
as_user git config --global gpg.format ssh
as_user git config --global user.signingkey "key::$SIGNING_PUBKEY"
as_user git config --global gpg.ssh.program "$SIGNER"
as_user git config --global gpg.ssh.allowedSignersFile "$SIGNERS"
as_user git config --global tag.gpgsign true

if [ "$SIGNER_BACKEND" = opgate ]; then
  ok "signing through opgate: each signed tag waits for approval on the opgate page"
elif [ -S "$HOME_DIR/.ssh/mac-1p-agent.sock" ]; then
  ok "agent socket present — test: echo test | ssh-keygen -Y sign -n file -f <(echo \"$SIGNING_PUBKEY\") (TouchID on the Mac)"
else
  warn "no ~/.ssh/mac-1p-agent.sock yet — add the agent RemoteForward from mac/forward-agent-setup.sh on the Mac"
fi
ok "git SSH signing configured (tags sign by default; commits opt-in per repo)"
