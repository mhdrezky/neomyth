#!/usr/bin/env bash
# Deploys one commit of the Neomyth web app (web/, static) on tybozen-server. Run as the deploy
# user from the clone at /opt/tybozen/neomyth. GitHub Actions calls it over SSH with a forced
# command (.github/workflows/deploy.yml). By hand:
#
#   bash scripts/deploy.sh <full commit sha>
#
# Steps: lock, check out the commit (web/docker-compose.yml), pull the image built for that commit
# from GHCR, start it (compose project "neomyth"), check health through the shared edge. On
# failure it starts the previous version again. On success it deletes old images (KEEP_IMAGES
# newest, default 2). The server never builds the image: it comes from GHCR only.
#
# Under an SSH forced command the sha arrives in SSH_ORIGINAL_COMMAND.
#
# Inputs on stdin (the workflow sends them; by hand stdin is the terminal and nothing is read),
# one NAME=value per line, no other names accepted:
#   GHCR_USER, GHCR_TOKEN   log in to GHCR for the pull only (the job's GITHUB_TOKEN), in a
#                           temporary docker config that is deleted at exit
# The site has no runtime settings and no secrets: there is no .env.
#
# This script always runs the version of itself from the commit being deployed: after git fetch it
# starts that version (DEPLOY_REEXEC) when it differs from the file on disk.
#
# Everything runs inside main(): bash reads the whole function before running it, so the
# `git checkout` below can change this file without breaking the run in progress.

main() {
  set -euo pipefail

  local sha="${1:-${SSH_ORIGINAL_COMMAND:-}}"
  local repo="${DEPLOY_REPO:-}"
  if [[ -z "$repo" ]]; then
    repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  fi

  log() { printf '[deploy %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
  die() { log "ERROR: $*"; exit 1; }

  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "expected a full 40-character commit sha, got '${sha}'"

  # Read stdin once, before a possible re-exec, and pass the values on in the environment.
  if [[ -z "${DEPLOY_REEXEC:-}" ]]; then
    local line in_name in_value
    if [[ ! -t 0 ]]; then
      while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        in_name="${line%%=*}"
        in_value="${line#*=}"
        case "$in_name" in
          GHCR_USER | GHCR_TOKEN) export "DEPLOY_IN_${in_name}=${in_value}" ;;
          *) die "unexpected input '${in_name}'" ;;
        esac
      done
    fi
    git -C "$repo" fetch --quiet origin
    git -C "$repo" cat-file -e "${sha}^{commit}" 2>/dev/null \
      || die "commit ${sha} not found after git fetch"
    local next
    next="$(mktemp "${TMPDIR:-/tmp}/neomyth-web-next.XXXXXX")"
    git -C "$repo" show "${sha}:scripts/deploy.sh" >"$next"
    if ! cmp -s "$next" "${repo}/scripts/deploy.sh"; then
      log "running scripts/deploy.sh from ${sha:0:12}"
      DEPLOY_REEXEC=1 DEPLOY_REPO="$repo" exec bash "$next" "$sha" </dev/null
    fi
    rm -f -- "$next"
  else
    # Started by the older version above from a temporary copy; that copy is no longer needed.
    case "${BASH_SOURCE[0]}" in */neomyth-web-next.*) rm -f -- "${BASH_SOURCE[0]}" ;; esac
  fi

  local keep_images="${KEEP_IMAGES:-2}"
  local image=ghcr.io/mhdrezky/neomyth-web
  local domain="${NEOMYTH_DOMAIN:-neomyth.tybozen.com}"
  [[ "$keep_images" =~ ^[1-9][0-9]*$ ]] || die "KEEP_IMAGES must be 1 or more"

  cd "$repo"

  # One deploy at a time, also when someone runs it by hand during an Actions run.
  exec 9>"${TMPDIR:-/tmp}/neomyth-web-deploy.lock"
  flock -n 9 || die "another deploy is running"

  # GHCR login only for this run's pull (the token is the job's GITHUB_TOKEN), in a docker config
  # folder of its own that is deleted at exit. The deploy user's ~/.docker is shared with the
  # gateway deploy (repo saas-gateway): a login or logout there could break its pull.
  local auth=()
  if [[ -n "${DEPLOY_IN_GHCR_TOKEN:-}" ]]; then
    DEPLOY_DOCKER_CONFIG="$(mktemp -d "${TMPDIR:-/tmp}/neomyth-web-docker.XXXXXX")"
    trap 'rm -rf -- "$DEPLOY_DOCKER_CONFIG"' EXIT
    auth=(env "DOCKER_CONFIG=${DEPLOY_DOCKER_CONFIG}")
    printf '%s' "$DEPLOY_IN_GHCR_TOKEN" |
      "${auth[@]}" docker login ghcr.io -u "${DEPLOY_IN_GHCR_USER:-github-actions}" \
        --password-stdin >/dev/null
  fi

  # -p neomyth: the project name (and the container neomyth-web-1) does not depend on the folder.
  local dc=(docker compose -p neomyth -f web/docker-compose.yml)
  # web/docker-compose.yml requires IMAGE_TAG for every command.
  export IMAGE_TAG="$sha"

  # The version running now, read from the web container. Empty on the first deploy.
  local previous=""
  previous="$(docker inspect neomyth-web-1 --format '{{.Config.Image}}' 2>/dev/null || true)"
  previous="${previous##*:}"
  [[ "$previous" =~ ^[0-9a-f]{40}$ ]] || previous=""
  [[ "$previous" == "$sha" ]] && log "commit ${sha} is already running, deploying it again"

  # Each step ends with || return 1: set -e does not apply inside an if condition.
  start() {
    local tag="$1"
    git checkout --quiet --detach "$tag" || return 1
    export IMAGE_TAG="$tag"
    docker network inspect tybozen-edge >/dev/null 2>&1 \
      || docker network create tybozen-edge >/dev/null || return 1
    # --no-build: the server never builds. A missing image is an error, not a local build.
    # --wait: until the image's HEALTHCHECK (web/Dockerfile) passes.
    "${dc[@]}" up -d --no-build --wait --wait-timeout 120 --remove-orphans || return 1
  }

  # The site through the shared edge on this machine (Caddy of repo saas-gateway), up to 30 s.
  healthy() {
    local url="https://${domain}/"
    for _ in {1..10}; do
      curl -fsS -o /dev/null --max-time 5 --resolve "${domain}:443:127.0.0.1" "$url" && return 0
      sleep 3
    done
    log "health check failed: ${url}"
    return 1
  }

  log "deploying ${sha}${previous:+ (running now: ${previous})}"

  # docker pull, not compose pull: the compose file on disk may still be the old commit's.
  log "pulling image ${image}:${sha}"
  "${auth[@]}" docker pull --quiet "${image}:${sha}" >/dev/null

  if start "$sha" && healthy; then
    log "deployed ${sha}"
  else
    log "new version failed its checks"
    if [[ -n "$previous" && "$previous" != "$sha" ]]; then
      log "rolling back to ${previous}"
      if start "$previous" && healthy; then
        log "rolled back to ${previous}"
      else
        log "rollback failed too"
      fi
    else
      log "no previous version to roll back to (first deploy)"
    fi
    die "deploy of ${sha} failed"
  fi

  # Old images of the site, newest KEEP_IMAGES tags kept. A tag still used by a container is
  # never deleted, because docker refuses to remove it.
  local tag
  docker image ls "$image" --format '{{.CreatedAt}}\t{{.Tag}}' |
    sort -r | cut -f 2 | tail -n "+$((keep_images + 1))" |
    while read -r tag; do
      [[ "$tag" == "$sha" || "$tag" == "<none>" ]] && continue
      log "deleting old image ${image}:${tag}"
      docker image rm "${image}:${tag}" >/dev/null || true
    done
  docker image prune -f >/dev/null

  log "done"
}

main "$@"; exit
