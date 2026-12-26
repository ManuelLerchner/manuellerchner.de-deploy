#!/bin/sh
# Bring the Pi in line with this repo. Run by deploy-update.timer; safe to run by hand.
set -eu

SECRETS_ROOT=/srv/secrets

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

update_stack() {
  # Compose does not notice changes inside mounted files, only a changed label.
  CONFIG_VERSION="$(git rev-parse "HEAD:${1%/}")"
  export CONFIG_VERSION
  docker compose --project-directory "$1" pull --quiet &&
    docker compose --project-directory "$1" up --detach --remove-orphans
}

# Alloy reads this file, Grafana shows the age and commit of each image. The commit
# is a separate metric: as a label on the date, every update would start a new
# series and the "Image updated" alert would never see a change.
write_image_metrics() {
  dir=/srv/data/metrics
  mkdir -p "$dir"
  docker ps --format '{{.Image}}' | sort -u |
    xargs docker image inspect --format '{{if .RepoTags}}{{index .RepoTags 0}} {{.Created}} {{with .Config.Labels}}{{index . "org.opencontainers.image.revision"}} {{index . "org.opencontainers.image.source"}}{{end}}{{end}}' |
    while read -r image created commit repo; do
      [ -n "$created" ] || continue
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
  remove_old_secrets
  docker image prune --force
}

main
exit
