# OpenBin — deploy notes

How this working copy is built, run, and moved to another machine.

## Layout

```
openbin/                  <- upstream repo; work on branch `local`
├── .env                  # local settings (gitignored)
├── data/                 # SQLite DB, photos, backups, .jwt_secret (gitignored)
├── compose.yaml          # compose provider, same settings as run.sh
├── Dockerfile            # upstream build (frontend + server in one image)
└── deploy/
    ├── DEPLOY.md
    ├── run.sh            # rootless podman launcher (primary path)
    └── openbin.container # systemd quadlet, start at boot
```

`data/` is the only stateful path. Everything else can be rebuilt.

## Branches and remotes

- `origin` — your fork (`anametologin/openbin`). The only place that is pushed.
- `upstream` — `akifbayram/openbin`, read-only source of updates.
- `main` — a clean mirror of upstream. Never commit here.
- `deploy` — this branch: the deployment files below. Long-lived; rebased
  onto `main` when upstream moves.
- `feature/<x>`, `fix/<x>` — short-lived, from `main`, for actual code changes.

Updating upstream and re-basing the deploy branch:

```sh
git fetch upstream
git checkout main && git merge --ff-only upstream/main && git push origin main
git checkout deploy && git rebase main
```

## Branches

This is a local repository: upstream is fetched from `origin`, nothing is
pushed. Branches are not remote-tracking, so plain `git fetch`/`git pull`
never touches `local` behind your back.

- `main` — untouched snapshot of upstream. Never commit here.
- `local` — the checked-out branch: upstream snapshot plus local commits.

Local commits (keep them separate from upstream changes so rebases stay
clean):

- `chore: bump version to 0.2.9 for local builds`
- `chore: add self-hosted podman deployment`
- `docs: describe upstream updates and current compose status`

## Build the image

The source is `main` — upstream's newest code, ~95 commits ahead of the
latest release tag `v0.2.9`. The image therefore carries all current fixes.

```sh
cd openbin
podman build --network=host \
  --build-arg BUILD_VERSION=v0.2.9 \
  -t localhost/openbin:0.2.9 -t localhost/openbin:prod .
```

`BUILD_VERSION` is what the UI shows in `Settings → About`. Upstream reads
the version from `package.json`, which still says `0.2.2` on `main`, so the
label comes from the build argument. When upstream cuts a newer tag, pass
the new number.

**Never build onto `openbin:prod` from a work-in-progress branch.** Use
`deploy/test.sh <branch>` for that; `prod` is reserved for the image the
home instance actually runs.

Bump both package manifests and rebuild whenever you pull a new upstream
release, then update the `-t` tags and `BUILD_VERSION` accordingly.

## Data directory ownership

The image runs as `node` (uid 1000). Rootless podman maps uid 1000 to a
subuid, not to your host user, so a plain host-owned `data/` directory
fails with `EACCES: permission denied, open '/data/.jwt_secret'`.

`deploy/run.sh` passes `--user 0:0`. Inside the container that is root,
which rootless podman maps back to the invoking host user, so everything
the app writes appears in `data/` owned by you:

```
$ ls -ln data/
-rw-r--r-- 1 1000 1000  ...  openbin.db
```

That is what makes plain `rsync`/`tar` backups work. The data dir must be
created by that user — `mkdir -p "$DATA_DIR"` in `run.sh` covers it.

If you ever delete `data/` while the files are owned by the datastore uid
(`100999` on this host), remove it with `podman unshare rm -rf data`.

## Run

The home instance is managed by **systemd, not by `run.sh`**. The quadlet
`deploy/openbin.container` is installed at
`~/.config/containers/systemd/openbin.container` with the repository path
substituted for `%h/.../openbin`. Use these commands:

```sh
systemctl --user status openbin     # state + recent logs
systemctl --user restart openbin    # after rebuilding openbin:prod
systemctl --user stop openbin
journalctl --user -u openbin -f     # follow logs
```

Restarting the container by hand (`podman rm openbin` + `run.sh`) conflicts
with the unit: systemd then reports the container gone and restarts its own.
Pick one mechanism; this host uses the unit.

### Start at boot

Two things are required and both must be present:

1. `default.target` must want the unit. Check with
   `systemctl --user show default.target -p Wants | tr ' ' '\n' | grep openbin`.
   It is already satisfied after `systemctl --user daemon-reload`.
2. Lingering must be enabled for the user, otherwise the user manager does not
   exist until someone logs in:

   ```sh
   sudo loginctl enable-linger user
   loginctl show-user user -p Linger    # must print Linger=yes
   ```

   On this host this step still needs the user's password, so it was left for
   the owner to run.

`systemctl --user enable openbin` fails for quadlet units with "transient or
generated"; that is expected in podman 6 — the `[Install]` section and
`daemon-reload` are enough, do not chase that error.

## Run manually (alternative)

`run.sh` still works for hosts without systemd and for quick experiments:

```sh
OPENBIN_IMAGE=openbin:prod ./deploy/run.sh
```

It reads `.env`, mounts `data/`, publishes `HOST_PORT`, recreates the
container. Equivalent:

```sh
podman run -d --name openbin --restart unless-stopped \
  --env-file .env --user 0:0 -p 1453:1453 \
  -v "$PWD/data:/data" \
  -e DATABASE_PATH=/data/openbin.db \
  -e PHOTO_STORAGE_PATH=/data/photos \
  -e BACKUP_PATH=/data/backups \
  openbin:prod
```

## Testing a branch without touching the running instance

`deploy/test.sh <branch>` builds a uniquely tagged image
(`openbin:test-<branch>-<sha>`) and starts it on port 1454 with a throwaway
data directory under `/tmp/opencode`. The `openbin:prod` image and the
`openbin` container are never touched, and test data cannot reach the real
database.

The version label is `pkg-version-branch-sha` on purpose: upstream's
release workflow treats a pushed `v*` tag as a release, so branch builds
must not look like one.

Compose is not available on this host (`docker compose` needs a Docker
socket, `podman-compose` is not installed); `compose.yaml` is for hosts
that have one. Both paths use the same `--user 0:0`.

Note: `.env` currently points `OPENBIN_DATA` at the absolute path of this
host. Set an absolute path for the target machine, or drop the line so
`run.sh` uses `./data`.

## Moving to the server

The image is built on this host, so send this host's architecture (x86_64).
The N100 is x86_64 too — same image, no rebuild.

```sh
podman stop openbin
podman save --format docker-archive \
  openbin:prod -o ../openbin-0.2.9.tar
tar czf ../openbin-deploy-0.2.9.tar.gz \
  ../openbin-0.2.9.tar .env .env.example.selfhost compose.yaml deploy data
```

Result: `./openbin-deploy-0.2.9.tar.gz`, about 100 MB (the image is ~295 MB
unpacked, compressible to a third).

On the server (keeping the directory name `openbin/`):

```sh
podman load -i openbin-0.2.9.tar   # restores the openbin:prod tag
./deploy/run.sh
```

`data/` travels inside the archive; stop the container before packing so
SQLite is not mid-write, or copy it separately with `rsync -a`.

## Sessions after moving

`data/.jwt_secret` holds the signing key. If it is present, existing
sessions keep working after the move. If it is missing, a new one is
generated and users simply sign in again.

## Admin account

On first boot with an empty data directory the app seeds an initial admin.
Without `ADMIN_EMAIL` it falls back to `admin@openbin.local`; without
`ADMIN_PASSWORD` it generates a password, prints it once to the container log
and never shows it again. The live instance was seeded from a shell whose
OS user is `user`, so its admin is **not** the fallback address:

- email `user@openbin.local` (renamed by the owner on 2026-12-11)
- password: chosen by the owner on 2026-12-11 and not recorded here or
  anywhere else in the repo. Ask the owner; never guess or silently reset it.

To recover a forgotten password, the one-off reset below still applies; it
targets whichever account holds `is_admin = TRUE`.

`ADMIN_PASSWORD_RESET` always targets the first row with `is_admin = TRUE`,
whatever its address — check `SELECT email FROM users WHERE is_admin = TRUE`
before relying on which account is reset.

Change it in `Settings → Account → Password`, or rotate it the same way. A
seeded admin always shows an empty display name field in Settings even though
the list shows `Admin`.

For a fresh server, set `ADMIN_EMAIL` and `ADMIN_PASSWORD` before the first
start so the password is known from the beginning, then remove
`ADMIN_PASSWORD` from the environment.

## Registration mode

`.env` is created from `.env.example.selfhost`. `.env.example.selfhost`
ships `REGISTRATION_MODE=invite`; the live `.env` uses `open`, so the first
account can be created without an invite code. After creating your own
account set it to `closed` and restart.

## Password recovery without email

Upstream sends reset mail only through Resend. Without it, recover a locked
account with a one-off restart:

```sh
podman stop openbin && podman rm openbin
podman run --rm --env-file .env --user 0:0 \
  -e ADMIN_PASSWORD_RESET=true -e ADMIN_PASSWORD='new-password' \
  -v "$PWD/data:/data" -e DATABASE_PATH=/data/openbin.db \
  -p 1453:1453 openbin:prod
# after it starts once, stop it and run ./deploy/run.sh again
```

## Updating from upstream

```sh
git fetch origin                               # pull upstream into refs/remotes/origin/*
git branch -f main origin/main                 # adopt the new upstream state
git branch -f main-local backup/local          # optional snapshot before rebasing
git log --oneline local..main                  # what is new
git rebase main                                # replay the local commits
```

The local commits touch only `package.json`, `server/package.json` and new
deployment files, so rebases are normally clean. Then, if upstream cut a
new tag:

```sh
# bump both package.json versions to the new tag's number, commit
podman build --network=host --build-arg BUILD_VERSION=vX.Y.Z \
  -t openbin:X.Y.Z -t openbin:prod .
podman stop openbin && podman rm openbin
./deploy/run.sh
```

Back up `data/` first: the database migrates itself on start.
