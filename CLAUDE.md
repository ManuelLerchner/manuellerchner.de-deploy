# manuellerchner.de-deploy

Runs all apps under `manuellerchner.de` on a Raspberry Pi with Docker Compose. See `README.md` for layout and tasks.

- Pushing to `main` deploys: the Pi runs `update.sh` every 5 minutes.
- Images are built in the app repos, never on the Pi. Only `air-quality-exporter/` lives in this repo. All call `.github/workflows/build-image.yml`, so a change there affects every app.
- `secrets/*.env` must be encrypted with SOPS. Never commit plaintext; the repo is public.
- `stacks/*` are independent Compose projects, all started by `update.sh`.
- A new app needs entries in `stacks/apps/compose.yaml`, `Caddyfile` and `stacks/monitoring/config.alloy`.
- `pi-controller` opens a real door. Do not trigger its relay when testing.

Validate:

```bash
for f in secrets/*.env; do touch "/tmp/$(basename "$f")"; done; for s in stacks/*/; do SECRETS_DIR=/tmp docker compose --project-directory "$s" config --quiet; done
shellcheck update.sh
actionlint
```
