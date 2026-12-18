set shell := ["bash", "-euo", "pipefail", "-c"]

stack := "rustrak-umami"
homelab := env_var_or_default("RUSTRAK_HOMELAB", home_directory() / "homelab")
scripts := homelab / "_tools/scripts"

[private]
_default:
    @just --list --unsorted --list-heading '' --list-prefix='- '

# sync fork with upstream, then rebase local changes
pull:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "→ syncing fork with upstream"
    gh repo sync xi-guan/rustrak --source rustrak/rustrak
    echo "→ pulling from origin with rebase"
    git pull --rebase --autostash origin main
    echo "✓ pull complete"

# install node dependencies
setup:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "→ installing node dependencies"
    pnpm install --frozen-lockfile
    echo "✓ setup complete"

# build the dashboard and a local amd64 image with no telemetry key, then prove telemetry is off
build:
    #!/usr/bin/env bash
    set -euo pipefail
    log=$(mktemp); trap 'rm -f "$log"' EXIT
    run_quiet() {
        local label="$1"; shift
        echo "→ $label"
        "$@" >"$log" 2>&1 || { local rc=$?; echo "✗ $label failed:" >&2; cat "$log" >&2; exit $rc; }
    }
    rm -rf apps/dashboard/dist
    run_quiet "building dashboard" env VITE_RUSTRAK_VERSION_CHECK_ENABLED=false pnpm turbo run build --filter=@rustrak/dashboard
    guard='function ([A-Za-z_$][A-Za-z0-9_$]*)\(\)\{return!1\}async function [A-Za-z_$][A-Za-z0-9_$]*\([a-z],[a-z]\)\{if\(!\1\(\)\)return\{state:`disabled`\}'
    if grep -rq "rustrak.dev/versions.json" apps/dashboard/dist && ! grep -rqE "$guard" apps/dashboard/dist; then
        echo "✗ cannot prove the dashboard's update check to rustrak.dev is off" >&2
        exit 1
    fi
    echo "✓ dashboard update check off"
    run_quiet "copying dashboard into apps/server/static" bash scripts/bundle-dashboard.sh
    [ -f apps/server/static/index.html ] || { echo "✗ no dashboard in apps/server/static" >&2; exit 1; }
    tag="rustrak:check"
    run_quiet "building $tag (amd64, release profile, takes a while)" \
        docker buildx build --platform linux/amd64 --load \
        -f apps/server/Dockerfile -t "$tag" apps/server
    just _check-telemetry "$tag"
    echo "✓ built $tag"

# build, then push the amd64 image to gitea (:latest and :<commit>); pushed is not live yet
release:
    #!/usr/bin/env bash
    set -euo pipefail
    just build
    cd apps/server
    "{{ scripts }}/push-image.sh" {{ stack }}

# pull :latest on the MBP and restart the stack, this is what puts it live
[no-exit-message]
deploy:
    @"{{ scripts }}/deploy.sh" {{ stack }}

[private]
_check-telemetry ref:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "→ starting {{ ref }} to read its telemetry status"
    cid=$(docker run -d --platform linux/amd64 --pull never \
        -e SESSION_SECRET_KEY="$(openssl rand -hex 32)" "{{ ref }}")
    trap 'docker rm -f "$cid" >/dev/null' EXIT
    line=""
    for _ in $(seq 60); do
        line=$(docker logs "$cid" 2>&1 | grep -m1 -E "Telemetry is off|Anonymous telemetry is on" || true)
        [ -n "$line" ] && break
        sleep 1
    done
    case "$line" in
        *"no telemetry key was compiled into this binary"*) echo "✓ telemetry off: no key compiled in" ;;
        *)
            echo "✗ telemetry status is not \"no key compiled in\": ${line:-no status line within 60s}" >&2
            docker logs "$cid" 2>&1 | tail -20 >&2
            exit 1
            ;;
    esac
