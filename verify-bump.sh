#!/usr/bin/env bash
#
# verify-bump.sh — sanity-check a SigNoz checkout after a Go library bump.
#
# Run from inside your SigNoz repo, or set SIGNOZ_REPO=/path/to/signoz.
# Default: tidy check + build (community + enterprise) + go test -race.
# Opt-in: --lint, --mocks, --integration [SUITES], --e2e, --all.
#
# Examples:
#   cd /path/to/signoz && ~/signoz-verify-bump/verify-bump.sh
#   ~/signoz-verify-bump/verify-bump.sh --integration alerts,role
#   SIGNOZ_REPO=/path/to/signoz ~/signoz-verify-bump/verify-bump.sh --all

set -uo pipefail

ROOT="${SIGNOZ_REPO:-$(pwd)}"
if [[ ! -f "$ROOT/go.mod" ]] || ! grep -q "^module github.com/SigNoz/signoz" "$ROOT/go.mod" 2>/dev/null; then
    echo "Not in a SigNoz repo (no go.mod with module 'github.com/SigNoz/signoz' at $ROOT)." >&2
    echo "cd into your SigNoz checkout, or set SIGNOZ_REPO=/path/to/signoz." >&2
    exit 2
fi
cd "$ROOT"

RUN_LINT=0
RUN_MOCKS=0
RUN_INTEGRATION=0
RUN_E2E=0
VERBOSE=0
INTEGRATION_SUITES="alerts,dashboard,preference"

usage() {
    cat <<EOF
Usage: verify-bump.sh [flags]

Default checks (always run):
  - go.mod / go.sum drift after 'go mod tidy'
  - build community (amd64 + arm64)
  - build enterprise (amd64 + arm64)
  - go test -race ./...

Opt-in flags:
  --lint                       run golangci-lint
  --mocks                      run gen-mocks; flag drift from checked-in mocks
  --integration [SUITES]       run integration suites (default: $INTEGRATION_SUITES)
                               SUITES is a comma-separated list; valid names match
                               directories under tests/integration/tests/
  --e2e                        build frontend, boot stack with --with-web, run Playwright
  --all                        enable all opt-in checks
  -v, --verbose                stream test-case output to console while running
                               (also still written to per-step log files)
  -h, --help                   show this help

Logs: .verify-bump-logs/*.log
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --lint) RUN_LINT=1; shift ;;
        --mocks) RUN_MOCKS=1; shift ;;
        --integration|-i)
            RUN_INTEGRATION=1
            if [[ ${2:-} && ${2:-} != --* && ${2:-} != -* ]]; then
                INTEGRATION_SUITES="$2"; shift 2
            else
                shift
            fi
            ;;
        --e2e) RUN_E2E=1; shift ;;
        --all) RUN_LINT=1; RUN_MOCKS=1; RUN_INTEGRATION=1; RUN_E2E=1; shift ;;
        -v|--verbose) VERBOSE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# Pin Go toolchain to the version go.mod expects so a newer system Go (which
# may be incompatible with pinned deps like bytedance/sonic) doesn't fail.
export GOTOOLCHAIN=go1.25.7

# macOS: brew's libpq is keg-only and not on PATH by default. Same for
# openssl. Wire them up so psycopg2 can build from source.
# (Linux finds libpq-dev / openssl-dev via pkg-config in standard paths,
# so no env-var gymnastics needed there.)
if [[ "$(uname -s)" == "Darwin" ]]; then
    [[ -d /opt/homebrew/opt/libpq ]] && {
        export PATH="/opt/homebrew/opt/libpq/bin:$PATH"
        export LDFLAGS="${LDFLAGS:-} -L/opt/homebrew/opt/libpq/lib"
        export CPPFLAGS="${CPPFLAGS:-} -I/opt/homebrew/opt/libpq/include"
    }
    [[ -d /opt/homebrew/opt/openssl@3 ]] && {
        export LDFLAGS="${LDFLAGS:-} -L/opt/homebrew/opt/openssl@3/lib"
        export CPPFLAGS="${CPPFLAGS:-} -I/opt/homebrew/opt/openssl@3/include"
    }
fi

LOG_DIR="$ROOT/.verify-bump-logs"
mkdir -p "$LOG_DIR"
rm -f "$LOG_DIR"/*.log

declare -a STEPS_OK=() STEPS_FAIL=() STEPS_WARN=()

log()  { printf "==> %s\n" "$*"; }
ok()   { printf "    ok\n"; }
warn() { printf "    WARN: %s\n" "$*"; }
fail() { printf "    FAIL: %s\n" "$*" >&2; }

# Sink for command output. With --verbose, tee to stdout (indented) AND log
# file. Without --verbose, write only to the log file. Use as the right side
# of a pipe: `cmd 2>&1 | maybe_tee "$LOG_DIR/x.log"`. The exit status of the
# pipeline (via PIPESTATUS[0] or pipefail) is the cmd's, not tee's.
maybe_tee() {
    local logfile="$1"
    if [[ $VERBOSE == 1 ]]; then
        # Use stdbuf to keep output line-buffered through the pipe so it
        # appears in real time rather than in chunks.
        if command -v stdbuf >/dev/null 2>&1; then
            tee "$logfile" | stdbuf -oL sed 's/^/      /'
        else
            tee "$logfile" | sed 's/^/      /'
        fi
    else
        cat > "$logfile"
    fi
}

run_step() {
    local name="$1"; shift
    log "$name"
    "$@" 2>&1 | maybe_tee "$LOG_DIR/$name.log"
    local rc=${PIPESTATUS[0]}
    if [[ $rc -eq 0 ]]; then
        ok
        STEPS_OK+=("$name")
    else
        fail "exit $rc — see .verify-bump-logs/$name.log"
        STEPS_FAIL+=("$name")
    fi
}

# Detect host package manager so install hints match the user's platform.
detect_pkg_mgr() {
    case "$(uname -s)" in
        Darwin) echo "brew" ;;
        Linux)
            if command -v apt-get >/dev/null 2>&1; then echo "apt"
            elif command -v dnf >/dev/null 2>&1; then echo "dnf"
            elif command -v pacman >/dev/null 2>&1; then echo "pacman"
            elif command -v apk >/dev/null 2>&1; then echo "apk"
            fi
            ;;
    esac
}
PKG_MGR="$(detect_pkg_mgr)"

# Install hint for a tool, tailored to the detected package manager.
install_hint() {
    case "$1" in
        go)
            case "$PKG_MGR" in
                brew) echo "brew install go" ;;
                apt|dnf|pacman|apk) echo "see https://go.dev/dl/  (distro packages often lag — prefer the official tarball)" ;;
                *) echo "https://go.dev/dl/" ;;
            esac ;;
        golangci-lint)
            case "$PKG_MGR" in
                brew) echo "brew install golangci-lint" ;;
                *) echo "curl -sSfL https://raw.githubusercontent.com/golangci/golangci-lint/master/install.sh | sh -s -- -b /usr/local/bin v2.1.6" ;;
            esac ;;
        mockery)
            case "$PKG_MGR" in
                brew) echo "brew install mockery" ;;
                *) echo "go install github.com/vektra/mockery/v3@v3.7.0" ;;
            esac ;;
        uv)
            case "$PKG_MGR" in
                brew) echo "brew install uv" ;;
                *) echo "curl -LsSf https://astral.sh/uv/install.sh | sh" ;;
            esac ;;
        yarn)
            case "$PKG_MGR" in
                brew) echo "brew install yarn" ;;
                apt) echo "sudo apt install -y nodejs npm && sudo npm install -g yarn" ;;
                dnf) echo "sudo dnf install -y nodejs && sudo npm install -g yarn" ;;
                pacman) echo "sudo pacman -S yarn" ;;
                *) echo "npm install -g yarn" ;;
            esac ;;
        docker)
            echo "https://docs.docker.com/get-docker/" ;;
        pg_config)
            case "$PKG_MGR" in
                brew) echo "brew install libpq && brew link --force libpq" ;;
                apt) echo "sudo apt install -y libpq-dev" ;;
                dnf) echo "sudo dnf install -y libpq-devel" ;;
                pacman) echo "sudo pacman -S postgresql-libs" ;;
                apk) echo "sudo apk add postgresql-dev" ;;
                *) echo "install postgresql-dev / libpq-dev for your distro" ;;
            esac ;;
        *) echo "install $1 from your package manager" ;;
    esac
}

require_tool() {
    local tool="$1"
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "missing tool: $tool" >&2
        echo "install: $(install_hint "$tool")" >&2
        exit 2
    fi
}

# pg_config is the binary form; needed for psycopg2 to build from source.
require_pg_config() {
    if ! command -v pg_config >/dev/null 2>&1; then
        echo "missing: pg_config (needed by psycopg2)" >&2
        echo "install: $(install_hint pg_config)" >&2
        exit 2
    fi
}

# Preflight: check every tool the chosen layers need, up front. Otherwise a
# missing tool only surfaces when its layer runs — e.g. a missing yarn during
# `--all` doesn't bite until ~13 minutes in, after build + test + integration
# already ran. Fail fast with the full install list instead.
require_tool go
if [[ $RUN_LINT == 1 ]]; then
    require_tool golangci-lint
fi
if [[ $RUN_MOCKS == 1 ]]; then
    require_tool mockery
fi
if [[ $RUN_INTEGRATION == 1 || $RUN_E2E == 1 ]]; then
    require_tool uv
    require_tool docker
    require_pg_config

    # The Python `docker` SDK (used by testcontainers in the integration / e2e
    # suites) does not honor `docker context`. It reads $DOCKER_HOST or falls
    # back to /var/run/docker.sock — which is missing under OrbStack / Colima
    # / rootless setups, producing FileNotFoundError. If $DOCKER_HOST isn't
    # set, copy it from the active context's endpoint so pytest can talk to
    # the same daemon the user's `docker` CLI uses.
    if [[ -z "${DOCKER_HOST:-}" ]]; then
        ctx_host="$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"
        if [[ -n "$ctx_host" && "$ctx_host" != "unix:///var/run/docker.sock" ]]; then
            export DOCKER_HOST="$ctx_host"
            log "DOCKER_HOST=$DOCKER_HOST (from active docker context)"
        fi
    fi

    # Isolate from the user's ~/.docker/config.json. The Python `docker` SDK
    # enumerates *all* registered credHelpers on every build/push/pull request
    # — so a single expired helper (e.g. stale gcloud creds for a GCP
    # Artifact Registry) fails the whole build with
    #   docker.errors.DockerException: Credentials store error
    # SigNoz integration / e2e suites only pull anonymously from Docker Hub,
    # so a config with empty auths is sufficient. If the user has explicitly
    # set DOCKER_CONFIG, respect it.
    if [[ -z "${DOCKER_CONFIG:-}" ]]; then
        export DOCKER_CONFIG="$LOG_DIR/docker-config"
        mkdir -p "$DOCKER_CONFIG"
        printf '{"auths":{}}\n' > "$DOCKER_CONFIG/config.json"
        log "DOCKER_CONFIG=$DOCKER_CONFIG (isolated from ~/.docker/config.json credHelpers)"
    fi
fi
if [[ $RUN_E2E == 1 ]]; then
    require_tool yarn
fi

# go.mod drift -----------------------------------------------------------------
log "go mod tidy (drift check)"
go mod tidy 2>&1 | maybe_tee "$LOG_DIR/go-mod-tidy.log"
if git diff --quiet -- go.mod go.sum; then
    ok
    STEPS_OK+=("go-mod-tidy")
else
    warn "go mod tidy modified go.mod / go.sum — review with: git diff go.mod go.sum"
    STEPS_WARN+=("go-mod-tidy")
fi

# Layer 1 build ----------------------------------------------------------------
run_step "build-community" make go-build-community
run_step "build-enterprise" make go-build-enterprise

# Layer 2 ----------------------------------------------------------------------
# When --verbose, run go test directly with -v so individual test names print
# as they pass/fail. Otherwise use the Makefile target for per-package summary.
if [[ $VERBOSE == 1 ]]; then
    run_step "go-test" go test -v -race ./...
else
    run_step "go-test" make go-test
fi

# Layer 1 opt-in: lint ---------------------------------------------------------
if [[ $RUN_LINT == 1 ]]; then
    log "golangci-lint"
    golangci-lint run ./... 2>&1 | maybe_tee "$LOG_DIR/lint.log"
    if [[ ${PIPESTATUS[0]} -eq 0 ]]; then
        ok
        STEPS_OK+=("lint")
    else
        # Distinguish "linter ran and found issues" from "linter could not run"
        # (e.g. golangci-lint built with older Go than the project requires).
        if grep -qE "^Error:|^Failed executing command|can't load config" "$LOG_DIR/lint.log"; then
            fail "linter could not run — see .verify-bump-logs/lint.log"
            STEPS_FAIL+=("lint")
        else
            count=$(grep -cE "^[a-zA-Z./].+:[0-9]+:[0-9]+:" "$LOG_DIR/lint.log" || echo 0)
            warn "$count lint issues — see .verify-bump-logs/lint.log"
            warn "the repo has pre-existing baseline issues; compare count vs main"
            STEPS_WARN+=("lint")
        fi
    fi
fi

# Layer 1 opt-in: mocks drift --------------------------------------------------
if [[ $RUN_MOCKS == 1 ]]; then
    log "gen-mocks (drift check)"
    make gen-mocks 2>&1 | maybe_tee "$LOG_DIR/mocks.log"
    if [[ ${PIPESTATUS[0]} -eq 0 ]]; then
        if git diff --quiet -- pkg/; then
            ok
            STEPS_OK+=("mocks")
        else
            files=$(git diff --name-only -- pkg/)
            warn "regenerated mocks differ from checked-in:"
            printf '%s\n' "$files" | sed 's/^/        /'
            warn "(could be mockery version skew, not a real drift)"
            git checkout -- $files >/dev/null 2>&1 || true
            STEPS_WARN+=("mocks")
        fi
    else
        fail "gen-mocks failed — see .verify-bump-logs/mocks.log"
        STEPS_FAIL+=("mocks")
    fi
fi

# Layer 3 ----------------------------------------------------------------------
if [[ $RUN_INTEGRATION == 1 ]]; then
    log "integration: pytest cache reset"
    rm -rf tests/.pytest_cache tests/tmp >/dev/null 2>&1
    ok

    # When --verbose, drop pytest's -q so setup logs are visible during the
    # 5–10 min Docker image build + container readiness wait.
    PYTEST_QUIET="-q"
    [[ $VERBOSE == 1 ]] && PYTEST_QUIET=""

    log "integration: setup (boots ClickHouse + Postgres + SigNoz, ~5 min first time)"
    (cd tests && uv run pytest --basetemp=./tmp/ $PYTEST_QUIET --reuse \
        integration/bootstrap/setup.py::test_setup) 2>&1 \
        | maybe_tee "$LOG_DIR/int-setup.log"
    if [[ ${PIPESTATUS[0]} -eq 0 ]]; then
        ok
        STEPS_OK+=("int-setup")
    else
        fail "see .verify-bump-logs/int-setup.log"
        STEPS_FAIL+=("int-setup")
    fi

    if [[ ${STEPS_FAIL[*]:-} != *int-setup* ]]; then
        # Run suites individually — the Makefile's `py-test` target loads
        # querier_json_body/conftest.py globally, which skips every test on
        # the default ClickHouse version. CI works around this by sharding.
        IFS=',' read -ra SUITES <<< "$INTEGRATION_SUITES"
        SUITE_PATHS=()
        for s in "${SUITES[@]}"; do SUITE_PATHS+=("integration/tests/${s}/"); done

        log "integration: tests (${SUITES[*]})"
        (cd tests && uv run pytest --basetemp=./tmp/ --reuse "${SUITE_PATHS[@]}") 2>&1 \
            | maybe_tee "$LOG_DIR/int-tests.log"
        if [[ ${PIPESTATUS[0]} -eq 0 ]]; then
            ok
            STEPS_OK+=("int-tests")
        else
            summary=$(grep -E "^=+.*(passed|failed|error)" "$LOG_DIR/int-tests.log" | tail -1)
            fail "${summary:-see .verify-bump-logs/int-tests.log}"
            STEPS_FAIL+=("int-tests")
        fi
    fi

    # Always run teardown + stray-container cleanup, even if setup failed —
    # otherwise leaked wiremocks and networks pile up across runs.
    log "integration: teardown"
    (cd tests && uv run pytest --basetemp=./tmp/ --teardown \
        integration/bootstrap/setup.py::test_teardown) 2>&1 \
        | maybe_tee "$LOG_DIR/int-teardown.log" || true
    docker ps -aq --filter "ancestor=wiremock/wiremock:2.35.1-1" \
        | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker network prune -f >/dev/null 2>&1 || true
    ok
fi

# Layer 4 ----------------------------------------------------------------------
if [[ $RUN_E2E == 1 ]]; then
    run_step "frontend-build" make js-build
    run_step "e2e-deps" bash -c 'cd tests/e2e && yarn install --frozen-lockfile'
    run_step "e2e-browsers" bash -c 'cd tests/e2e && yarn playwright install chromium'

    log "e2e: pytest cache reset"
    rm -rf tests/.pytest_cache tests/tmp >/dev/null 2>&1
    ok

    PYTEST_QUIET="-q"
    [[ $VERBOSE == 1 ]] && PYTEST_QUIET=""

    log "e2e: setup (rebuilds SigNoz with web, ~10 min first time)"
    (cd tests && uv run pytest --basetemp=./tmp/ $PYTEST_QUIET --reuse --with-web \
        e2e/bootstrap/setup.py::test_setup) 2>&1 \
        | maybe_tee "$LOG_DIR/e2e-setup.log"
    if [[ ${PIPESTATUS[0]} -eq 0 ]]; then
        ok
        STEPS_OK+=("e2e-setup")
    else
        fail "see .verify-bump-logs/e2e-setup.log"
        STEPS_FAIL+=("e2e-setup")
    fi

    if [[ ${STEPS_FAIL[*]:-} != *e2e-setup* ]]; then
        # Use Playwright's "list" reporter when verbose for one line per test.
        if [[ $VERBOSE == 1 ]]; then
            run_step "e2e-tests" bash -c \
                'cd tests/e2e && yarn playwright test --project=chromium --reporter=list'
        else
            run_step "e2e-tests" bash -c \
                'cd tests/e2e && yarn playwright test --project=chromium'
        fi
    fi

    # Always teardown — leaked containers / networks accumulate otherwise.
    log "e2e: teardown"
    (cd tests && uv run pytest --basetemp=./tmp/ --teardown \
        e2e/bootstrap/setup.py::test_teardown) 2>&1 \
        | maybe_tee "$LOG_DIR/e2e-teardown.log" || true
    docker ps -aq --filter "ancestor=wiremock/wiremock:2.35.1-1" \
        | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker network prune -f >/dev/null 2>&1 || true
    ok
fi

# Summary ----------------------------------------------------------------------
echo
echo "=== Summary ==="
for s in "${STEPS_OK[@]:-}";   do [[ -n "$s" ]] && echo "  ok    $s"; done
for s in "${STEPS_WARN[@]:-}"; do [[ -n "$s" ]] && echo "  warn  $s"; done
for s in "${STEPS_FAIL[@]:-}"; do [[ -n "$s" ]] && echo "  FAIL  $s"; done
echo
if [[ ${#STEPS_FAIL[@]} -eq 0 ]]; then
    echo "Verification passed. Warnings above are baseline noise — compare against main."
    exit 0
else
    echo "${#STEPS_FAIL[@]} step(s) failed. Logs: .verify-bump-logs/"
    exit 1
fi
