# manuellerchner.de-deploy

[![Domain health](https://github.com/ManuelLerchner/manuellerchner.de-deploy/actions/workflows/health-check-domains.yml/badge.svg)](https://github.com/ManuelLerchner/manuellerchner.de-deploy/actions/workflows/health-check-domains.yml)

Runs everything under `manuellerchner.de` on a Raspberry Pi.

```
push to an app repo → GitHub Actions builds an arm64 image → GHCR
Pi, every 5 minutes: update.sh pulls this repo and the images, restarts what changed
```

| File | Purpose |
|------|---------|
| `stacks/` | One folder per Compose project; `update.sh` starts all of them |
| `stacks/apps/` | All single-container apps and their local ports |
| `stacks/monitoring/` | Grafana, Loki, Prometheus, Alloy: logs, dashboard, alerts |
| `stacks/garmin/` | Garmin Connect data in InfluxDB, shown in Grafana |
| `stacks/panic/` | PanicAtTheConsole |
| `Caddyfile` | Domain → port |
| `secrets/*.env` | Env files, encrypted with SOPS |
| `update.sh`, `systemd/` | Applies all of the above on the Pi |
| `backup.sh` | Saves all data to Backblaze B2 every night |
| `.github/workflows/build-image.yml` | Shared image build, called by every app repo |

## Common tasks

**Add an app:** add a `Dockerfile` and a `publish-image.yml` to its repo (copy from any other app), then a service in `stacks/apps/compose.yaml`, a domain in `Caddyfile`, and an internal and a public probe in `stacks/monitoring/config.alloy`. An app with several containers gets its own folder in `stacks/` instead. New GHCR packages start private: set them to public once.

**Roll back an app:** replace `latest` in the app's `compose.yaml` with an older tag such as `sha-1a2b3c4`, and push.

**Change a secret:** `sops edit secrets/backend.env`, commit, push.

**Turn on alert emails:** `sops edit secrets/grafana.env`, fill in the `GF_SMTP_*` values and set `GF_SMTP_ENABLED=true`. `ALERT_EMAIL` is the recipient. Its domain only receives mail, so sending needs an account elsewhere.

**Get an email when the Pi is down:** Alloy requests the healthchecks.io URL in `secrets/alloy.env` every 5 minutes. Set the check's period and grace time to 10 minutes each.

**Pi-hole numbers in Grafana:** `secrets/pihole.env` holds an app password, created in Pi-hole under Settings > Web interface / API.

**Log in to Garmin again:** `docker compose --project-directory /srv/deploy/stacks/garmin run --rm fetcher` on the Pi, and enter the login when asked. The token is stored in `/srv/data/garmin`.

**Deploy now:** `sudo systemctl start deploy-update` on the Pi. Logs: `journalctl -u deploy-update`.

## Setup on the Pi

Needs Docker with the Compose plugin, Caddy, and [SOPS](https://github.com/getsops/sops/releases) (`sops_*_arm64.deb`).

Copy the age private key to `~/.config/sops/age/keys.txt` (mode 600), then:

```bash
sudo install -d -o pi -g pi /srv/deploy /srv/data /srv/data/restaurantapp /srv/data/garmin
sudo install -d -o pi -g pi -m 700 /srv/secrets
git clone https://github.com/ManuelLerchner/manuellerchner.de-deploy.git /srv/deploy

sudo ln -sf /srv/deploy/Caddyfile /etc/caddy/Caddyfile
echo 'pi ALL=(ALL) NOPASSWD: /usr/bin/caddy reload *' | sudo tee /etc/sudoers.d/caddy-reload

sudo cp /srv/deploy/systemd/* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now deploy-update.timer backup.timer
```

Only one Caddy service may run, otherwise a reload reaches just one of them: `sudo systemctl disable --now caddy-api`.

Compressed swap makes 4 GB of memory go further: install `systemd-zram-generator` and put this in `/etc/systemd/zram-generator.conf`:

```
[zram0]
zram-size = ram / 2
swap-priority = 100
```

The memory limits and the memory graph per container need `cgroup_enable=memory cgroup_memory=1` at the end of the line in `/boot/cmdline.txt` (`/boot/firmware/cmdline.txt` on newer systems) and a reboot.

### Moving from PM2

Do this once, after all images exist, and then follow the setup above:

```bash
sudo systemctl disable --now pm2-pi dyndns     # frees the ports and closes the databases
sudo install -d -o pi -g pi /srv/data /srv/data/restaurantapp
cp /srv/apps/RestaurantApp/src/main/resources/restaurantDatabase.h2.mv.db /srv/data/restaurantapp/
sudo rm -rf /srv/deploy                        # the setup clones it again
```

To go back: stop the timer, `docker compose down` in each folder of `stacks/`, `git checkout 7297e9b`, `sudo caddy reload --config /srv/deploy/Caddyfile`, `sudo systemctl enable --now pm2-pi dyndns`.

Once everything works, remove PM2 and the old checkouts:

```bash
pm2 kill && npm rm -g pm2
sudo rm /etc/systemd/system/pm2-pi.service /etc/systemd/system/dyndns.service
sudo systemctl daemon-reload
rm -rf ~/.pm2 /srv/apps    # includes the old env files and the old RestaurantApp database
```

## Backups

`backup.sh` exports every database each night at 3:00 and uploads them encrypted with [restic](https://restic.net). `secrets/backup.env` holds the bucket, its key and the backup password, so **a restore needs the age private key**. Keep a copy of it outside the Pi. Metrics, logs and Panic's AI model are not saved.

**Back up now:** `sudo systemctl start backup` on the Pi. Logs: `journalctl -u backup`.

**Restore**, from any computer with Docker, SOPS and the age key:

```bash
sops decrypt secrets/backup.env > /tmp/backup.env
docker run --rm --env-file /tmp/backup.env -v "$PWD/restore:/out" restic/restic restore latest --target /out
rm /tmp/backup.env
```

On a new Pi, copy `restaurantapp`, `garmin` and `backup` from `restore/backup/` to `/srv/data/` before the first deploy. Then, with the containers running:

```bash
cd restore/backup
docker exec -i apps-mariadb-1 sh -c 'MYSQL_PWD="$MARIADB_PASSWORD" mariadb --user="$MARIADB_USER" "$MARIADB_DATABASE"' < mariadb.sql
docker exec -i panic-at-the-console-postgres-1 psql --username=devops postgres < panic.sql

docker cp influxdb garmin-influxdb-1:/tmp/restore
docker exec --user 0 garmin-influxdb-1 chown -R influxdb /tmp/restore
docker exec garmin-influxdb-1 influx -execute 'DROP DATABASE GarminStats'
docker exec garmin-influxdb-1 influxd restore -portable /tmp/restore
```

`grafana.db` belongs in the `monitoring_grafana_data` volume and the two `pihole` files in `/etc/pihole` (`pihole-gravity.db` as `gravity.db`). Stop each program before replacing its file.

## Security

This repo is public. `secrets/` is only as safe as the age private key, and old versions stay in the git history: if the key leaks, change every secret. The credentials in `stacks/panic/` are deliberately public demo values.

`pi-controller` operates a door relay. It writes to the host's GPIO files, and anything pushed to its `main` branch runs on the Pi within minutes.

## Domain health (GitHub Actions)

Workflow [`health-check-domains.yml`](.github/workflows/health-check-domains.yml) runs on a schedule.
For each public hostname from `apps.yaml` it requests `https://<domain>/` and **requires a final HTTP 2xx**
after redirects. That catches bad gateways, origin errors, and cases where Cloudflare serves a **403**
block page to automated clients (which the old check incorrectly treated as healthy).

**Cloudflare bypass:** add repo secret **`DOMAIN_HEALTH_CHECK_SECRET`** (same value in Cloudflare),
`openssl rand -hex 32`. Each probe sends the header **`x-domain-health-check: <secret>`**.

In **Security → WAF → Custom rules** (same zone as `manuellerchner.de`), create a rule **above** other custom rules:

- **When:** match the header value:
  `(any(http.request.headers["x-domain-health-check"][*] eq "<secret>"))`
  Values must match the trimmed Actions secret — re-save the GitHub secret as **one line** if you still get 403.
- **Then:** *Skip* — enable **Super Bot Fight Mode**, **Browser Integrity Check**, **All managed rules**,
  and **Rate limiting** at minimum; add more if you still see 403.

Confirm with: `curl -sS -o /dev/null -w '%{http_code}\n' -H "x-domain-health-check: YOUR_SECRET" 'https://example.manuellerchner.de/'`
— expect **200** (or 3xx then 200 with `-L`). If curl works locally but Actions does not, the secret or WAF expression differs.

