#!/bin/sh
# Bring the Pi in line with this repo. Run by deploy-update.timer; safe to run by hand.
set -eu

SECRETS_ROOT=/srv/secrets
LAST_FULL_PULL=/srv/data/last-full-pull

# Each version of secrets/ gets its own directory: a changed mount path is what
# makes Compose recreate the containers that use it.
decrypt_secrets() {
  SECRETS_DIR="$SECRETS_ROOT/$(git rev-parse HEAD:secrets)"
  export SECRETS_DIR
  [ -d "$SECRETS_DIR" ] && return

  rm -rf "$SECRETS_ROOT"/.tmp.*
  tmp="$(mktemp -d "$SECRETS_ROOT/.tmp.XXXXXX")"
  for file in secrets/*.env; do
    sops decrypt "$file" > "$tmp/$(basename "$file")"
  done
  mv "$tmp" "$SECRETS_DIR"
}

remove_old_secrets() {
  for dir in "$SECRETS_ROOT"/*/; do
    [ "$dir" = "$SECRETS_DIR/" ] || rm -rf "$dir"
  done
}

# Pulling an unchanged image still writes to the SD card, so ask the registry first.
pull_if_changed() {
  remote="$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "$1")" || return
  docker image inspect --format '{{.RepoDigests}}' "$1" 2>/dev/null | grep -qF "$remote" ||
    docker pull --quiet "$1"
}

# Our images change at any time. The others only get security fixes, and Docker Hub
# limits how often we may ask, so they are pulled once a day.
pull_images() {
  if [ -z "$(find "$LAST_FULL_PULL" -mtime -1 2>/dev/null)" ]; then
    docker compose --project-directory "$1" pull --quiet
    return
  fi
  images="$(docker compose --project-directory "$1" config --images)" || return
  for image in $(printf '%s\n' "$images" | sort -u); do
    case "$image" in ghcr.io/manuellerchner/*) pull_if_changed "$image" || return ;; esac
  done
}

update_stack() {
  # Compose does not notice changes inside mounted files, only a changed label.
  # Grafana reloads dashboards by itself, so they need no restart.
  CONFIG_VERSION="$(git ls-tree -r HEAD "$1" | grep -v '/grafana/dashboards/' | git hash-object --stdin)"
  export CONFIG_VERSION
  pull_images "$1" &&
    docker compose --project-directory "$1" up --detach --remove-orphans
}

# Alloy reads this file, Grafana shows the age and commit of each image. The commit
# is a separate metric: as a label on the date, every update would start a new
# series and the "Image updated" alert would never see a change.
write_image_metrics() {
  dir=/srv/data/metrics
  mkdir -p "$dir"
  docker ps --quiet | xargs docker inspect --format '{{.Config.Image}}' | sort -u |
    xargs docker image inspect --format '{{if .RepoTags}}{{index .RepoTags 0}}{{else}}{{index .RepoDigests 0}}{{end}} {{.Created}} {{with .Config.Labels}}{{index . "org.opencontainers.image.revision"}} {{index . "org.opencontainers.image.source"}}{{end}}' |
    while read -r image created commit repo; do
      [ -n "$created" ] || continue
      image="${image%@*}" # an image pinned by digest has no tag here
      echo "image_created_timestamp_seconds{image=\"$image\"} $(date -d "$created" +%s)"
      case "$image" in ghcr.io/manuellerchner/*) ;; *) continue ;; esac
      [ -n "$repo" ] || continue
      echo "image_commit_info{image=\"$image\",commit=\"$(printf %.7s "$commit")\",url=\"$repo/commit/$commit\"} 1"
    done > "$dir/images.tmp"
  mv "$dir/images.tmp" "$dir/images.prom"
}

# A function, so that git pull can replace this file while it runs.
main() {
  cd "$(dirname "$0")"
  git pull --quiet --ff-only
  decrypt_secrets

  failed=""
  for stack in stacks/*/; do
    update_stack "$stack" || failed="$failed $stack"
  done

  write_image_metrics || echo "Could not write the image metrics" >&2

  caddy validate --config Caddyfile
  sudo caddy reload --config Caddyfile

  # A failed stack may still run containers that mount the previous secrets.
  if [ -n "$failed" ]; then
    echo "Failed:$failed" >&2
    exit 1
  fi
  [ -n "$(find "$LAST_FULL_PULL" -mtime -1 2>/dev/null)" ] || touch "$LAST_FULL_PULL"
  remove_old_secrets
  docker image prune --force
}

main
exit
