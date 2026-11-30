#!/bin/bash
set -euo pipefail

# Load config
set -a
source "${1:-/root/.deploy-staging/hermes-deploy.env}"   # env file path from Terraform (main.tf), root-only staging dir
set +a

echo "=== Setting up R2 backups ==="

# Install rclone if not present
if ! command -v rclone &> /dev/null; then
  echo "Installing rclone..."
  curl -s https://rclone.org/install.sh | bash
fi

# Configure rclone for R2
mkdir -p /root/.config/rclone
cat > /root/.config/rclone/rclone.conf <<EOF
[r2]
type = s3
provider = Cloudflare
access_key_id = $R2_ACCESS_KEY_ID
secret_access_key = $R2_SECRET_ACCESS_KEY
endpoint = $R2_ENDPOINT
acl = private
no_check_bucket = true
EOF

# Test connection
echo "Testing R2 connection..."
rclone lsd r2:hermes-backups 2>&1 || rclone mkdir r2:hermes-backups

# Create backup script
cat > /usr/local/bin/hermes-backup <<'BACKUPEOF'
#!/bin/bash
set -euo pipefail

BACKUP_DIR="/root/.hermes"
BUCKET="r2:hermes-backups"

# Lock shared with restore-backup.sh: skip if a backup/restore is already in
# flight rather than racing rclone against itself (past incident: cron fired
# a second sync while a manual one was still running, and a deploy's restore
# raced against a cron backup — both hitting /root/.hermes concurrently).
exec 200>/var/lock/hermes-backup.lock
if ! flock -n 200; then
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) skipped (backup/restore already in progress)" >> /var/log/hermes-backup.log
  exit 0
fi

# What stays off R2. One list (rclone --filter rules) used both to pick the
# SQLite databases to snapshot and for the main sync, so they never diverge.
#
# NOTE on `**/.local/share/uv/**`-style patterns: confirmed live that
# rclone's `**/` prefix doesn't reliably match a multi-segment literal
# path (`.local/share/uv`) the way it does a single-segment one
# (`.venv`, `__pycache__`) — that pattern silently matched nothing, so
# .local/share/uv (7472 files, a uv-managed Python distribution) kept
# reappearing in the R2 backup no matter how many times it was purged
# manually. Fixed by dropping the `**/` prefix for paths known to always
# sit at the backup root (`.local/share/uv/**`, not `**/.local/...`) —
# confirmed empirically to actually match, unlike the broken version.
# (Caches, temp files and reproducible artifacts — venvs/node_modules/build
# caches blow up the file count; ~178K files/4.5GB before these.)
FILTERS=(
  --filter "- cache/**"
  --filter "- .cache/**"
  --filter "- image_cache/**"
  --filter "- audio_cache/**"
  --filter "- logs/**"
  --filter "- *.db-shm"
  --filter "- *.db-wal"
  --filter "- lost+found/**"
  --filter "- **/.venv/**"
  --filter "- **/venv/**"
  --filter "- **/__pycache__/**"
  --filter "- **/.ruff_cache/**"
  --filter "- **/.pytest_cache/**"
  --filter "- **/.mypy_cache/**"
  --filter "- **/node_modules/**"
  --filter "- **/.cache/**"
  --filter "- .local/share/uv/**"
  --filter "- .venv*/**"
  --filter "- lsp/**"
  --filter "- cron/ticker_*"
  --filter "- google-venv/**"
  --filter "- data-berlin-jobs/**"
  --filter "- tee-for-transform/**"
  --filter "- t4t-review/**"
  # Coder (Kitt) scratch, confirmed disposable by the user 2026-11-30: a uv
  # cache, PR/branch worktrees and tmp checkouts — ~108K of the 133K files
  # the sync had to walk. Anchored to the backup root (leading /).
  --filter "- /scripts/uvcache-*/**"
  --filter "- /scripts/pr[0-9]*/**"
  --filter "- /scripts/wt-*/**"
  --filter "- /scripts/dbj_head/**"
  --filter "- /wt/**"
  --filter "- /tmp_*/**"
)

# SQLite databases go up as compressed, consistent snapshots in latest-db/
# (<relpath>.db.gz), never as live files. The session DBs (state.db: 1.6GB
# for Claudiano alone, ~2.2GB in total) change on every message, and R2
# can't patch an object, so syncing them raw re-uploaded all of it on every
# run. Worse, a bot writing mid-upload made rclone flag "source changed"
# and retry the WHOLE sync: ~6GB read and ~1h per backup (2026-11-30).
# `.backup` is SQLite's online backup API — a consistent copy, WAL included,
# while the gateway keeps writing. A DB is re-snapshotted only when it (or
# its WAL) changed since its last snapshot.
DB_STAGE=/var/backups/hermes-db
install -d -m 700 "$DB_STAGE"
db_total=0; db_fresh=0; db_failed=0
while IFS= read -r rel; do
  db="$BACKUP_DIR/$rel"; out="$DB_STAGE/$rel.gz"
  db_total=$((db_total + 1))
  changed=$(stat -c %Y "$db" 2>/dev/null || echo 0)
  wal=$(stat -c %Y "$db-wal" 2>/dev/null || echo 0)
  [ "$wal" -gt "$changed" ] && changed=$wal
  if [ -f "$out" ] && [ "$(stat -c %Y "$out")" -gt "$changed" ]; then
    continue
  fi
  mkdir -p "$(dirname "$out")"
  tmp="$DB_STAGE/.snapshot.tmp"
  rm -f "$tmp"
  if sqlite3 -cmd ".timeout 30000" "$db" ".backup '$tmp'" \
     && gzip -n -6 -c "$tmp" > "$out.part" && mv "$out.part" "$out"; then
    db_fresh=$((db_fresh + 1))
  elif gzip -n -6 -c "$db" > "$out.part" && mv "$out.part" "$out"; then
    # Not SQLite (or locked past the timeout): a raw copy beats dropping it,
    # since *.db is excluded from the main sync.
    db_failed=$((db_failed + 1))
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) WARNING: sqlite .backup failed for $rel, stored a raw copy" >> /var/log/hermes-backup.log
  else
    db_failed=$((db_failed + 1))
    rm -f "$out.part"
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) WARNING: no snapshot for $rel" >> /var/log/hermes-backup.log
  fi
  rm -f "$tmp"
done < <(rclone lsf -R --files-only "${FILTERS[@]}" --filter "+ *.db" --filter "- *" "$BACKUP_DIR")
# Drop snapshots of databases that no longer exist.
find "$DB_STAGE" -name "*.db.gz" -type f | while IFS= read -r gz; do
  rel=${gz#"$DB_STAGE"/}
  [ -f "$BACKUP_DIR/${rel%.gz}" ] || rm -f "$gz"
done

# Snapshots first: the main sync below excludes *.db with --delete-excluded,
# which removes the raw .db copies from latest/ — that must only happen once
# their snapshots are safely in latest-db/ (set -e stops here otherwise).
rclone sync "$DB_STAGE" "$BUCKET/latest-db/" --filter "+ *.db.gz" --filter "- *" \
  --transfers 4 --fast-list --quiet

# --update --use-server-modtime: compare against the upload time R2 returns
# in the listing instead of the mtime rclone stores as object metadata,
# which costs one HEAD request per object. With ~133K files that walk alone
# took 20+ min; this way a full comparison is ~50s (measured 2026-11-30).
rclone sync "$BACKUP_DIR" "$BUCKET/latest/" \
  "${FILTERS[@]}" \
  --filter "- *.db" \
  --update --use-server-modtime \
  --delete-excluded \
  --transfers 4 \
  --fast-list \
  --quiet
# cron/ticker_* (Hermes v0.21+): scheduler heartbeat files rewritten every
# few seconds — uploading one mid-write fails its MD5 check, and one failed
# file makes rclone retry the WHOLE sync, doubling R2 Class A operations
# (the billed kind). Useless to restore anyway.
#
# The three excludes above are coder-profile project directories confirmed
# to be regularly pushed to GitHub (2026-07-10) — R2 backup is redundant
# for them, git remote is the real safety net. No structural convention
# catches these automatically (they sit at the backup root alongside real
# Hermes state, not under a dedicated projects/ dir) — if the coder profile
# starts a new large project that should stay off R2, it needs its own
# exclude line added here.

# Weekly snapshot (keeps last 4 weeks of recovery points)
DOW=$(date -u +%u)
HOUR=$(date -u +%H)
if [ "$DOW" = "7" ] && [ "$HOUR" = "03" ]; then
  WEEK=$(date -u +%Y-W%V)
  rclone copy "$BUCKET/latest/" "$BUCKET/weekly/$WEEK/" --transfers 4 --fast-list --quiet
  rclone copy "$BUCKET/latest-db/" "$BUCKET/weekly/$WEEK/.db-snapshots/" --transfers 4 --fast-list --quiet

  # Prune snapshots older than 4 weeks
  rclone lsd "$BUCKET/weekly/" 2>/dev/null | awk '{print $NF}' | sort | head -n -4 | while read -r old; do
    rclone purge "$BUCKET/weekly/$old/" 2>/dev/null || true
  done
fi

echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) backup complete (db snapshots: $db_fresh new of $db_total, $db_failed failed)" >> /var/log/hermes-backup.log

# Status file visible to Hermes profiles (BACKUP_DIR is bind-mounted into
# containers at /opt/data) — lets Claudiano/etc check backup health without
# needing host/Docker access.
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) backup complete" > "$BACKUP_DIR/.backup-status"
BACKUPEOF
chmod +x /usr/local/bin/hermes-backup

# Run initial backup (allow failure — transient R2 errors shouldn't block deploy)
echo "Running initial backup..."
/usr/local/bin/hermes-backup || echo "Initial backup had errors (will retry on next cron run)"

# Set up daily cron
CRON_LINE="0 3 * * * /usr/local/bin/hermes-backup"
(crontab -l 2>/dev/null | grep -v hermes-backup; echo "$CRON_LINE") | crontab -

echo "=== Backups configured (daily at 03:00 UTC to R2) ==="
