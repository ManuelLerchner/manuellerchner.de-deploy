#!/bin/sh
# Save all data to encrypted off-site storage. Run by backup.timer as root, because
# the Grafana and Pi-hole databases are only readable by root.
set -eu

RESTIC_IMAGE=restic/restic:0.20.0
METRICS=/srv/data/metrics # Alloy reads this folder

cd "$(dirname "$0")"
SECRETS_DIR="${SECRETS_DIR:-/srv/secrets/$(git -c safe.directory="$PWD" rev-parse HEAD:secrets)}"

work="$(mktemp -d)"
# Written to a temporary file first, so Alloy never reads half a file.
write_metrics() {
  cat > "$METRICS/$1.tmp"
  mv "$METRICS/$1.tmp" "$METRICS/$1.prom"
}

cleanup() {
  echo "backup_exit_code $?" | write_metrics backup_status
  docker rm --force backup-restic > /dev/null 2>&1 || true
  docker exec garmin-influxdb-1 rm -rf /tmp/backup || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM # sh skips the EXIT trap when a signal ends it

# Copying the file of a running SQLite database can produce a broken copy.
copy_sqlite() {
  python3 -c 'import sqlite3, sys; sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True).backup(sqlite3.connect(sys.argv[2]))' "$1" "$2"
}

restic() {
  docker run --rm --name backup-restic --hostname raspberry --env-file "$SECRETS_DIR/backup.env" \
    -v restic_cache:/root/.cache/restic -v "$work:/backup:ro" "$RESTIC_IMAGE" "$@"
}

volume_path() {
  docker volume inspect --format '{{.Mountpoint}}' "$1"
}

# A running database can delete a file while du reads the folder. That must not stop the backup.
database_size() {
  size="$(du -sb "$2" 2> /dev/null | cut -f1)" || true
  [ -z "$size" ] || echo "database_size_bytes{database=\"$1\"} $size"
}

{
  database_size "Garmin" "$(volume_path garmin_influxdb_data)"
  database_size "Apps (MariaDB)" "$(volume_path apps_mariadb_data)"
  database_size "Panic (PostgreSQL)" "$(volume_path panic-at-the-console_postgres_data)"
  database_size "Grafana" "$(volume_path monitoring_grafana_data)"
  database_size "Metrics (Prometheus)" "$(volume_path monitoring_prometheus_data)"
  database_size "Logs (Loki)" "$(volume_path monitoring_loki_data)"
  database_size "Pi-hole" /etc/pihole
  database_size "RestaurantApp" /srv/data/restaurantapp
} | write_metrics databases

# The variables belong to the containers.
# shellcheck disable=SC2016
docker exec apps-mariadb-1 sh -c 'MYSQL_PWD="$MARIADB_PASSWORD" mariadb-dump --user="$MARIADB_USER" --single-transaction --no-tablespaces "$MARIADB_DATABASE"' > "$work/mariadb.sql"
# shellcheck disable=SC2016
docker exec panic-at-the-console-postgres-1 sh -c 'pg_dumpall --username="$POSTGRES_USER"' > "$work/panic.sql"

docker exec garmin-influxdb-1 rm -rf /tmp/backup
docker exec garmin-influxdb-1 influxd backup -portable -db GarminStats /tmp/backup > /dev/null 2>&1
docker cp --quiet garmin-influxdb-1:/tmp/backup "$work/influxdb"

copy_sqlite "$(volume_path monitoring_grafana_data)/grafana.db" "$work/grafana.db"
copy_sqlite /etc/pihole/gravity.db "$work/pihole-gravity.db"
cp /etc/pihole/pihole.toml "$work/"
# Keeps the owners: OpenVPN reads crl.pem after it has dropped its root rights.
cp -a /etc/openvpn "$work/"
cp /etc/iptables/rules.v4 "$work/iptables.rules.v4"
cp -R /srv/data/restaurantapp /srv/data/garmin /srv/data/air-quality /srv/data/backup "$work/"

# Exit code 10: the repository does not exist yet.
code=0
restic cat config > /dev/null 2>&1 || code=$?
[ "$code" -ne 10 ] || restic init

restic backup --quiet /backup
restic forget --quiet --group-by host --keep-daily 7 --keep-weekly 4 --keep-monthly 12 --prune
restic check --quiet

stats="$(restic stats --mode raw-data --json)"
write_metrics backup << METRICS
backup_last_success_timestamp_seconds $(date +%s)
backup_data_bytes $(du -sb "$work" | cut -f1)
backup_stored_bytes $(echo "$stats" | jq .total_size)
backup_snapshots $(echo "$stats" | jq .snapshots_count)
METRICS
