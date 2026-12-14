# Deploy — Lilypad Hopper

Name `lilypad-hopper` · repo `manu-lf/lilypad-hopper` (private) · client `leapfrog` · port 8080 · health `/healthz`
URL: `https://lilypad-hopper-leapfrog.demo.lftechnology.com/`

Every setting lives in **`lilypad.conf`** (read by `lilypad setup --conf`). `./deploy.sh` does the rest.

## Ship it

```bash
./deploy.sh              # preflight + test, commit & push if anything changed, then setup / create / redeploy, wait until live
./deploy.sh --no-push    # deploy what is already on GitHub
./deploy.sh status       # one-line state
./deploy.sh logs 200     # app logs        ./deploy.sh build-logs 200   # build logs
./deploy.sh open         # open the live URL
```

What the script checks before it touches anything:

- the Leapfrog identity mapping (all **local** to this repo; the global config is deftio and must not leak in):

  | What | Must be | Set with |
  |---|---|---|
  | `gh` active account | `manu-lf` | `gh auth switch -u manu-lf` |
  | commit author | `manu-lf <manuchatterjee@lftechnology.com>` | `git config --local user.name manu-lf` / `user.email manuchatterjee@lftechnology.com` |
  | `origin` | `git@github-lf:manu-lf/lilypad-hopper.git` | `git remote set-url origin git@github-lf:manu-lf/lilypad-hopper.git` |
  | SSH | `github-lf` alias in `~/.ssh/config` (key `~/.ssh/manu-leapfrog`) answers "Hi manu-lf!" | |

  It also refuses to push any unpushed commit authored under a different identity.
- you are logged in to `lilypad` (`lilypad whoami`), and `node render-test.cjs` passes
- no `.claude/` file is staged

Then it picks the Lilypad step from the platform's own state, not from local files:

| `lilypad status` | What runs |
|---|---|
| not found / destroyed | deploy key in `.ssh/` (made and registered read-only if missing) → `setup --conf` → wait → `create` |
| `CONFIGURED` | `setup --conf` (refresh) → `create` |
| anything else | `setup --conf` (refresh) → `redeploy` (also retries a FAILED demo) |

`setup` and `create` are both async; the script polls `status` between and after them, prints each stage, and on `FAILED` prints `lastFailure` and the build-log tail. `WAIT_MIN=20 ./deploy.sh` changes the 15-minute limit.

## By hand

```bash
GITHUB_AUTH="$PWD/.ssh/lilypad-hopper.key" lilypad setup --conf lilypad.conf
lilypad status lilypad-hopper | jq -r .message     # until "Repo readable, Dockerfile found"
lilypad create lilypad-hopper                      # or: lilypad redeploy lilypad-hopper
lilypad status lilypad-hopper | jq -r .message     # until RUNNING, Settled: yes
```

Deploy key (once; already done): `ssh-keygen -t ed25519 -N "" -f .ssh/lilypad-hopper.key -C lilypad-lilypad-hopper`, then
`gh repo deploy-key add .ssh/lilypad-hopper.key.pub -R manu-lf/lilypad-hopper --title lilypad-lilypad-hopper` (no `--allow-write`).

## Lifecycle

`lilypad metrics lilypad-hopper` · `lilypad extend lilypad-hopper` before day 30 (90 max) · `lilypad destroy lilypad-hopper` when done.

## Gotchas

- Health path is `/healthz`: if the login gate is ever switched on, `/` returns 401.
- `.dockerignore` drops `*.cjs`, `*.md`, `*.conf` but re-includes `demo-auth.cjs` and `public/assets/brand.md`; keep it that way.
- `.env` is git-ignored; `deploy.sh` force-adds it so the image uses the same settings you ran locally.
- The game ships public (`DEMO_PASS=` empty). To require a login, set `DEMO_USER`/`DEMO_PASS` in `.env`, update SHARE.md/SHARE.json, redeploy.
