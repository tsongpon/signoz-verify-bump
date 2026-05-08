# signoz-verify-bump

Standalone tooling to sanity-check a [SigNoz](https://github.com/SigNoz/signoz)
checkout after a Go library bump. Lives outside the SigNoz repo so it works
against any version — pull SigNoz, bump a library, run verify.

## Layout

```
~/signoz-verify-bump/
├── verify-bump.sh   # the runner
└── README.md
```

The directory is self-contained — copy or clone it anywhere on disk.

## Workflow

```bash
# Get the SigNoz repo and pin a release if you want.
git clone https://github.com/SigNoz/signoz.git
cd signoz

# Bump a library.
go get github.com/some/lib@v1.2.3
go mod tidy

# Verify.
~/signoz-verify-bump/verify-bump.sh
```

The script uses `$(pwd)` as the SigNoz repo by default. Override by exporting
`SIGNOZ_REPO=/path/to/signoz` if you'd rather run from elsewhere.

```bash
~/signoz-verify-bump/verify-bump.sh --integration alerts,role
~/signoz-verify-bump/verify-bump.sh --all
SIGNOZ_REPO=/path/to/signoz ~/signoz-verify-bump/verify-bump.sh --all
```

## Platform support

| Platform | Status |
|---|---|
| macOS (Intel / Apple Silicon) | ✓ tested |
| Linux (Debian/Ubuntu, Fedora/RHEL, Arch, Alpine) | ✓ — install hints auto-detect `apt` / `dnf` / `pacman` / `apk` |
| Windows native | ✗ (no bash) |
| Windows + WSL2 | ✓ (treat as Linux) |

The script detects your package manager and tailors "missing tool" hints
(`brew install ...`, `sudo apt install ...`, `go install ...`, etc.).

## What runs

### Default (always)

| Step | Notes |
|---|---|
| `go mod tidy` drift | Warns if `go.mod` or `go.sum` was modified |
| Build community (amd64 + arm64) | `make go-build-community` |
| Build enterprise (amd64 + arm64) | `make go-build-enterprise` |
| `go test -race ./...` | Full Go unit-test suite |

### Opt-in

| Flag | Step | Notes |
|---|---|---|
| `--lint` | `golangci-lint run ./...` | Compares issue count; treats as warning, not failure (the repo has baseline noise) |
| `--mocks` | `make gen-mocks` + drift check | Auto-reverts regenerated files if the only delta is mockery version skew |
| `--integration [SUITES]` | Boots ClickHouse + Postgres + SigNoz containers, runs per-suite | Default suites: `alerts,dashboard,preference`. Pass comma-separated names matching `tests/integration/tests/<name>/` |
| `--e2e` | Frontend build + Playwright with `--with-web` SigNoz image | Slowest layer; suite is small today |
| `--all` | All of the above | ~60–90 min |
| `-v`, `--verbose` | Stream per-test output to console as it runs | Output is still also captured to `.verify-bump-logs/`. Switches `go test` to `-v`, drops pytest's `-q` during setup, uses Playwright's `list` reporter |

## Built-in fixes for known gotchas

1. **Newer Go breaks `bytedance/sonic v1.14.x`** → forces `GOTOOLCHAIN=go1.25.7` so Go auto-downloads the pinned toolchain
2. **psycopg2 needs libpq + openssl on macOS** → auto-detects brew installs and exports `LDFLAGS` / `CPPFLAGS`
3. **`make py-test` skips all 502 tests** → runs each integration suite individually like CI does (workaround for a global pytest skip hook in the SigNoz repo)
4. **Stray webhook-receiver wiremocks block teardown** → forcibly removes them and prunes the network
5. **Stale `--reuse` cache from prior runs** → wipes `tests/.pytest_cache` and `tests/tmp` before setup
6. **Mockery version skew** → detects mock-file drift, reverts files, warns instead of failing
7. **Missing tools** → bails with the exact `brew install` / `apt install` / etc. command for your platform
8. **Lint version mismatch** → distinguishes "linter could not run" from "linter found 0 issues" so version-skew failures don't masquerade as a clean pass
9. **OrbStack / Colima / rootless Docker** → the Python `docker` SDK used by testcontainers ignores `docker context` and falls back to `/var/run/docker.sock`, which doesn't exist on these setups. If `$DOCKER_HOST` is unset, the script copies the active context's endpoint into `DOCKER_HOST` before running integration / e2e tests so pytest hits the same daemon as your `docker` CLI
10. **Expired registry credential helpers (gcloud, ECR, etc.)** → the Python `docker` SDK enumerates *every* `credHelpers` entry in `~/.docker/config.json` on each build, so a single stale helper (e.g. an expired gcloud token for a GCP Artifact Registry you don't even use here) fails the whole image build with `Credentials store error`. The script sidesteps this by pointing `DOCKER_CONFIG` at a temp dir with empty auths during integration / e2e — SigNoz's tests pull anonymously from Docker Hub, so no real creds are needed. Honors a user-set `DOCKER_CONFIG`

## Output

- Step-by-step progress on stdout: `==> step name` / `ok` / `WARN` / `FAIL`
- With `--verbose`, the underlying test output streams indented under each step
  in real time (test names, build progress, lint diagnostics) — useful for long
  runs like `--all` so you can see what the script is doing
- Per-step logs in `<signoz-repo>/.verify-bump-logs/<step>.log`
- Summary table at the end
- Exit `0` if no failures, `1` otherwise (warnings don't fail)

Add `.verify-bump-logs/` to your global gitignore so it doesn't show up
in every SigNoz checkout's `git status`:

```bash
git config --global core.excludesfile ~/.gitignore_global
echo '.verify-bump-logs/' >> ~/.gitignore_global
```

Example summary:

```
=== Summary ===
  ok    go-mod-tidy
  ok    build-community
  ok    build-enterprise
  ok    go-test
  ok    int-setup
  ok    int-tests
  ok    frontend-build
  ok    e2e-deps
  ok    e2e-browsers
  ok    e2e-setup
  ok    e2e-tests
  warn  lint
  warn  mocks

Verification passed. Warnings above are baseline noise — compare against main.
```

## Caveats

- **Lint baseline is noisy.** SigNoz has ~10 pre-existing lint issues that
  don't fail CI. The script counts and warns; compare your bump's count
  against `main`, don't aim for zero.
- **e2e suite is tiny.** At time of writing only one Playwright spec exists.
  Layer 4 mostly verifies "the UI loads"; deep coverage isn't there yet.
- **SigNoz Go version pin is hardcoded** in `verify-bump.sh` as
  `GOTOOLCHAIN=go1.25.7`. If SigNoz upgrades to a newer Go in `go.mod`, edit
  the script (or set it to `auto` if your host Go is compatible).

## Scaling effort to risk

| Bump type | Recommended flags |
|---|---|
| Patch of a leaf util (`v1.2.3 → v1.2.4`) | defaults |
| Minor of a widely-used lib | defaults + `--lint` |
| Major version, or anything in the data path (ClickHouse driver, otel-collector, gin) | `--all` |
| Anything with a `replace` directive (e.g. the `expr` fork in SigNoz) | `--all` |
| Toolchain bump (`go 1.25.x → 1.26.x`) | `--all`, plus update `GOTOOLCHAIN` in the script |

For most bumps, the defaults catch ~80% of issues in 15–25 min. Layer 3 is
worth it for libs touching the data/API path. Layer 4 is rarely the layer
that catches anything yet.

## Troubleshooting

**"Not in a SigNoz repo"** — `cd` into your SigNoz checkout, or set
`SIGNOZ_REPO=/path/to/signoz`.

**"missing tool: X"** — script tells you the exact install command for your
platform's package manager.

**`go mod tidy` drift warning** — your bump pulled in transitive changes the
repo hadn't tidied. Inspect with `git diff go.mod go.sum`. Usually safe to
commit; if surprising, look at the new deps' changelogs.

**`mocks` warning with files listed** — your installed mockery version differs
from CI's. The script auto-reverts; safe to ignore unless your bump actually
changed an interface that's mocked.

**Integration tests all SKIPPED in 0.5s** — you ran `make py-test` directly
instead of using this script. The Makefile target loads a global skip hook;
this script bypasses it by running per-suite.

**Lint reports "linter could not run"** — your `golangci-lint` binary was
built with an older Go than the project requires. Reinstall a newer version
(brew's current package, or `go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest`).

**`int-setup` / `e2e-setup` fails immediately with `DockerException: Error
while fetching server API version: ... FileNotFoundError`** — the Python
`docker` SDK couldn't reach the daemon. The script auto-resolves this from
the active `docker context` for OrbStack / Colima / rootless Docker, but if
your context endpoint is non-standard (e.g. a remote daemon, a custom socket
path, or a Docker Desktop install where `docker context inspect` doesn't
return a usable endpoint), export `DOCKER_HOST` yourself before running:

```bash
export DOCKER_HOST="$(docker context inspect --format '{{.Endpoints.docker.Host}}')"
~/signoz-verify-bump/verify-bump.sh --all
```

Docker Desktop normally creates `/var/run/docker.sock`, so this only bites
alternative runtimes.

**`int-setup` / `e2e-setup` fails with `DockerException: Credentials store
error`** — one of the entries in `~/.docker/config.json`'s `credsStore` /
`credHelpers` is broken (commonly: expired `gcloud` auth for a GCP Artifact
Registry, or a removed `docker-credential-*` binary still listed in the
config). The Python `docker` SDK calls every helper on each build, so any
broken one fails the whole step. The script auto-isolates by pointing
`DOCKER_CONFIG` at a temp dir with empty auths, but if you've explicitly set
`DOCKER_CONFIG`, the script honors it — clear that env var, refresh the
helper (`gcloud auth login`), or remove the offending entry from
`~/.docker/config.json`.

## Updating

Just edit `verify-bump.sh` in place — there's no build step.

## Uninstall

```bash
rm -rf ~/signoz-verify-bump
```
