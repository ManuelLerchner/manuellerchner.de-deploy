#!/bin/sh
# Bring the Pi in line with this repo. Run by deploy-update.timer; safe to run by hand.
set -eu

SECRETS_ROOT=/srv/secrets
PANIC_DIR=/srv/panic
PANIC_REPO=https://github.com/ManuelLerchner/team-panic-at-the-console.git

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

# A separate Compose project, because it ships its own compose file and databases.
panic_compose() {
  docker compose --project-name panic-at-the-console --project-directory "$PANIC_DIR" \
    --env-file "$PANIC_DIR/infra/compose/pi.env" \
    --file "$PANIC_DIR/infra/compose/docker-compose.yml" \
    --file "$PANIC_DIR/infra/compose/docker-compose.pi.yml" "$@"
}

update_panic() {
  [ -d "$PANIC_DIR/.git" ] || git clone "$PANIC_REPO" "$PANIC_DIR"
  git -C "$PANIC_DIR" pull --quiet --ff-only
  panic_compose pull --quiet
  panic_compose up --detach --remove-orphans
}

# A function, so that git pull can replace this file while it runs.
main() {
  cd "$(dirname "$0")"
  git pull --quiet --ff-only

  decrypt_secrets
  docker compose pull --quiet
  docker compose up --detach --remove-orphans
  remove_old_secrets

  caddy validate --config Caddyfile
  sudo caddy reload --config Caddyfile

  update_panic

  docker image prune --force
}

main
exit
