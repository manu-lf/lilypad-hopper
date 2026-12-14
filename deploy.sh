#!/usr/bin/env bash
# Lilypad Hopper: push to GitHub and deploy on Lilypad. Idempotent; safe to rerun at any step.
#
#   ./deploy.sh            test, commit + push (if anything changed), then setup/create/redeploy
#   ./deploy.sh --no-push  deploy what is already on GitHub
#   ./deploy.sh status     one-line status        ./deploy.sh logs [n]   app logs
#   ./deploy.sh build-logs [n]                    ./deploy.sh open       open the URL
#
# Settings live in lilypad.conf (read by `lilypad setup --conf`). The read-only deploy key lives in
# this folder's .ssh/ (git- and docker-ignored). Everything GitHub-side runs as manu-lf.
set -euo pipefail
cd "$(dirname "$0")"

conf() { sed -n "s/^$1=//p" lilypad.conf | tr -d '"' | head -1; }
NAME=$(conf NAME); CLIENT=$(conf CLIENT); REPO=$(conf REPO); BRANCH=$(conf BRANCH)
OWNER=$(basename "$(dirname "$REPO")"); KEY=".ssh/$NAME.key"
URL="https://$NAME${CLIENT:+-$CLIENT}.demo.lftechnology.com"
# Leapfrog entity mapping: GitHub account manu-lf, commits as manu-lf <manuchatterjee@lftechnology.com>,
# pushes over the `github-lf` SSH alias (~/.ssh/config, key ~/.ssh/manu-leapfrog) so the key never depends
# on what the ssh-agent happens to hold. All set with `git config --local`, never the global config.
GIT_NAME="manu-lf"; GIT_EMAIL="manuchatterjee@lftechnology.com"; SSH_HOST="github-lf"
ORIGIN="git@$SSH_HOST:${REPO#https://github.com/}.git"
WAIT_MIN=${WAIT_MIN:-15}

if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; D=$'\e[2m'; X=$'\e[0m'; else B='' G='' Y='' R='' D='' X=''; fi
step() { printf '%s▸ %s%s\n' "$B" "$*" "$X"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$X" "$*"; }
warn() { printf '  %s!%s %s\n' "$Y" "$X" "$*"; }
die()  { printf '%s✗ %s%s\n' "$R" "$*" "$X" >&2; exit 1; }

lp_json()   { lilypad status "$NAME" 2>/dev/null || true; }
lp_field()  { jq -r "$1 // empty" <<<"$(lp_json)"; }

# ------------------------------------------------------------------ small subcommands
case "${1:-}" in
  status)     lilypad status "$NAME" | jq -r .message; exit ;;
  logs)       lilypad logs "$NAME" "${2:-100}" | jq -r '.message // .'; exit ;;
  build-logs) lilypad build-logs "$NAME" "${2:-100}" | jq -r '.message // .'; exit ;;
  open)       open "$URL/"; exit ;;
  --no-push|"") ;;
  *) sed -n '2,10p' "$0"; exit 1 ;;
esac
PUSH=1; [ "${1:-}" = "--no-push" ] && PUSH=0

# ------------------------------------------------------------------ preflight
step "Preflight"
for t in git gh lilypad jq ssh-keygen node; do command -v "$t" >/dev/null || die "missing tool: $t"; done
[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,22}[a-z0-9]$ ]] || die "name '$NAME' must be 3-24 chars, a-z 0-9 -, start with a letter"
gh auth status --active 2>&1 | grep -q "account $OWNER" || die "gh is not on $OWNER. Run: gh auth switch -u $OWNER"
ok "gh account $OWNER"
lilypad whoami >/dev/null 2>&1 || die "not logged in to lilypad. Run: lilypad auth you@lftechnology.com, then lilypad login <key>"
ok "lilypad $(lilypad whoami | jq -r '.data.email // .message' | head -1)"
node render-test.cjs >/dev/null || die "render-test failed (node render-test.cjs)"
ok "render test"

# ------------------------------------------------------------------ stage 1: GitHub
if [ "$PUSH" = 1 ]; then
  step "GitHub  $OWNER/$NAME"
  if [ ! -d .git ]; then
    git init -q -b "$BRANCH"
    git config --local user.name "$GIT_NAME"; git config --local user.email "$GIT_EMAIL"
    gh repo create "$OWNER/$NAME" --private
    git remote add origin "$ORIGIN"
  fi
  # identity: the LOCAL config must say manu-lf; a global fallback (deftio) is exactly the bug to stop
  LNAME=$(git config --local user.name || true); LEMAIL=$(git config --local user.email || true)
  [ "$LNAME" = "$GIT_NAME" ] && [ "$LEMAIL" = "$GIT_EMAIL" ] || die "this repo's local git identity is '${LNAME:-unset} <${LEMAIL:-unset}>' (effective: $(git config user.name) <$(git config user.email)>). Fix:
    git config --local user.name  '$GIT_NAME'
    git config --local user.email '$GIT_EMAIL'"
  [ "$(git remote get-url origin)" = "$ORIGIN" ] || die "origin is $(git remote get-url origin), expected $ORIGIN. Fix:
    git remote set-url origin $ORIGIN"
  SSH_HELLO=$(ssh -T -o BatchMode=yes "git@$SSH_HOST" 2>&1 || true)     # GitHub always exits 1 here
  [[ "$SSH_HELLO" == *"Hi $OWNER!"* ]] || die "ssh git@$SSH_HOST does not authenticate as $OWNER (check ~/.ssh/config)"
  ok "identity $GIT_NAME <$GIT_EMAIL>, push via $SSH_HOST as $OWNER"
  # no commit about to be pushed may carry another identity (e.g. deftio from before the local config was set)
  BAD=$(git log --format='%h %an <%ae>' "origin/$BRANCH..HEAD" 2>/dev/null | grep -v " $GIT_NAME <$GIT_EMAIL>\$" || true)
  [ -z "$BAD" ] || die "unpushed commits under another identity:
$BAD"
  git add -A && git add -f .env
  git diff --cached --name-only | grep -q '^\.claude/' && die ".claude/ is staged; it must never be committed"
  if git diff --cached --quiet; then ok "nothing to commit"
  else git commit -q -m "deploy $NAME $(date +%F)"; ok "committed $(git rev-parse --short HEAD) as $GIT_NAME <$GIT_EMAIL>"; fi
  git push -q -u origin "$BRANCH"; ok "pushed $BRANCH"
fi

# ------------------------------------------------------------------ stage 2: Lilypad
# Independent of stage 1: Manu may have paused between the two. Branch on the platform's own state.
wait_for() {   # wait_for <jq condition> <label>: poll status, print each new message, fail fast on FAILED
  local cond=$1 label=$2 end=$((SECONDS + WAIT_MIN * 60)) last="" j s msg
  while :; do
    j=$(lp_json); s=$(jq -r '.data.status // "?"' <<<"$j")
    msg=$(jq -r '(.data.stage // .data.status // "?") | tostring' <<<"$j")
    [ "$msg" != "$last" ] && { printf '  %s… %s%s\n' "$D" "$msg" "$X"; last=$msg; }
    jq -e "$cond" <<<"$j" >/dev/null 2>&1 && return 0
    if [ "$s" = FAILED ]; then
      printf '%s✗ %s failed: %s%s\n' "$R" "$label" "$(jq -r '.data.lastFailure' <<<"$j")" "$X" >&2
      lilypad build-logs "$NAME" 40 | jq -r '.message // .' | sed 's/^/    /' >&2; exit 1
    fi
    [ $SECONDS -ge $end ] && die "$label: still '$s' after ${WAIT_MIN}m. Check: ./deploy.sh build-logs"
    sleep 5
  done
}

# Rerunning setup replaces the whole config, so it always comes from lilypad.conf. The stored key is
# kept when GITHUB_AUTH is blank; pass the in-repo key when we have it so nothing ever prompts.
setup_conf() { GITHUB_AUTH="$( [ -f "$KEY" ] && echo "$PWD/$KEY" )" lilypad setup --conf lilypad.conf </dev/null >/dev/null; }

step "Lilypad  $NAME"
STATUS=$(lp_field .data.status)
case "${STATUS:-NONE}" in
  NONE|DESTROYED)
    mkdir -p .ssh && chmod 700 .ssh
    [ -f "$KEY" ] || { ssh-keygen -q -t ed25519 -N "" -f "./$KEY" -C "lilypad-$NAME"; ok "made deploy key $KEY"; }
    git check-ignore -q "./$KEY" || die "$KEY is not git-ignored"
    gh repo deploy-key list -R "$OWNER/$NAME" | grep -q "lilypad-$NAME" || \
      { gh repo deploy-key add "./$KEY.pub" -R "$OWNER/$NAME" --title "lilypad-$NAME"; ok "deploy key added (read-only)"; }
    GIT_SSH_COMMAND="ssh -i ./$KEY -o IdentitiesOnly=yes" git ls-remote -q "git@github.com:$OWNER/$NAME.git" >/dev/null \
      || die "deploy key cannot read $OWNER/$NAME"
    ok "deploy key reads the repo"
    setup_conf
    wait_for '.ok == true' "setup"                     # setup is async: the name must exist before create
    ok "$(lp_field .data.lastMessage | head -1)"
    lilypad create "$NAME" >/dev/null; ok "create started (5-10 min)" ;;
  CONFIGURED)
    setup_conf
    wait_for '.ok == true' "setup"
    lilypad create "$NAME" >/dev/null; ok "create started (5-10 min)" ;;
  *)
    setup_conf
    lilypad redeploy "$NAME" >/dev/null; ok "redeploy started (was $STATUS)"
    sleep 5 ;;
esac
wait_for '.data.status == "RUNNING" and .data.settled == true' "deploy"

if curl -fsS -o /dev/null "$URL/healthz"; then ok "healthz 200"; else warn "healthz not answering yet"; fi
printf '\n%s%s🐸 live:%s %s/\n   %s(public, no login; see SHARE.md)%s\n' "$B" "$G" "$X" "$URL" "$D" "$X"
