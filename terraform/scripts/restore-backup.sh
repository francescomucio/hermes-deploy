#!/bin/bash
set -euo pipefail

# Load config
set -a
source "${1:-/root/.deploy-staging/hermes-deploy.env}"   # env file path from Terraform (main.tf), root-only staging dir
set +a

echo "=== Restoring from R2 backup ==="

# The R2 restore (rclone copy of the whole /root/.hermes tree — sessions,
# logs, profile data) is the single biggest cost of every deploy, often
# 5+ minutes on its own, dominated by per-object API overhead across
# thousands of small files rather than actual data volume. It's only
# genuinely needed once: populating a brand-new server. On an
# already-provisioned server, the live filesystem IS the current state —
# restoring FROM the backup INTO it on every routine apply (a token
# swap, a config tweak, a script fix) doesn't accomplish anything except
# cost several minutes, since cron backs up the live state daily
# regardless. Skipped by default once a server looks provisioned;
# force it back on for a genuine one-off (disaster recovery, suspected
# local corruption) with `terraform apply -var="force_restore=true"` —
# deliberately not something to leave set in tfvars, or every future
# apply would pay this cost again for no reason.
if [ -f /root/.hermes/config.yaml ] && [ "${FORCE_RESTORE:-false}" != "true" ]; then
  echo "Server already provisioned and force_restore not set — skipping R2 restore."
  echo "(pass -var=\"force_restore=true\" to terraform apply to force one anyway)"
else
  # Lock shared with hermes-backup: wait for any in-flight backup upload to
  # finish (and block new ones) before touching /root/.hermes, so restore
  # and backup never race against each other.
  exec 200>/var/lock/hermes-backup.lock
  if ! flock -w 300 200; then
    echo "Could not acquire backup lock within 5 minutes — a backup/restore is stuck. Aborting."
    exit 1
  fi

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

  # Check if backup exists
  BACKUP_SIZE=$(rclone size r2:hermes-backups/latest/ 2>/dev/null | grep "Total size" || echo "")
  if [ -z "$BACKUP_SIZE" ]; then
    echo "No backup found in r2:hermes-backups/latest/"
    echo "Skipping restore — starting fresh."
  else
    echo "Found backup: $BACKUP_SIZE"

    # Stop containers before restore
    cd /opt/hermes && docker compose stop gateway 2>/dev/null || true

    # Restore from R2 to the volume
    echo "Restoring data..."
    rclone copy r2:hermes-backups/latest/ /root/.hermes/ \
      --transfers 4

    # SQLite databases are backed up as gzipped snapshots in latest-db/
    # (<relpath>.db.gz, see hermes-backup), not in latest/. Older backups
    # kept raw .db files in latest/ and have no latest-db/: nothing to do.
    DB_RESTORE=$(mktemp -d)
    rclone copy r2:hermes-backups/latest-db/ "$DB_RESTORE" --transfers 4 2>/dev/null || true
    (cd "$DB_RESTORE" && find . -name "*.db.gz" -type f) | while IFS= read -r gz; do
      rel=${gz#./}; target="/root/.hermes/${rel%.gz}"
      mkdir -p "$(dirname "$target")"
      rm -f "$target-wal" "$target-shm"
      gunzip -c "$DB_RESTORE/$rel" > "$target.part" && mv "$target.part" "$target"
      echo "  Restored database: ${rel%.gz}"
    done
    rm -rf "$DB_RESTORE"

    # Fix ownership
    chown -R 10000:10000 /root/.hermes/

    echo "Restored: $BACKUP_SIZE"
  fi
fi

# Gateway may be stopped (restore path above) or already running (fresh
# install) — bring it up and wait until docker exec works before touching
# config.yaml. `up -d` is a safe no-op if it's already running.
cd /opt/hermes && docker compose up -d gateway
until docker exec hermes echo ready 2>/dev/null; do
  echo "Waiting for hermes container..."
  sleep 3
done

# Config corrections that must survive a restore — these run here (not in
# setup-hermes.sh) because this script's rclone copy above overwrites
# config.yaml from the R2 backup, which would silently revert any edits
# made earlier in the deploy. Idempotent, safe to run every time.
docker exec hermes sed -i \
  "s|default: anthropic/claude-opus-4.6|default: $OLLAMA_MODEL|; s|base_url: https://openrouter.ai/api/v1|base_url: https://ollama.com/v1|; s|auto_thread: true|auto_thread: false|; s|max_turns: 90|max_turns: 100|" \
  /opt/data/config.yaml
# No toolset patch here any more. Since v0.23 the Camofox tools
# (browser_navigate/browser_click/...) are the `camofox` plugin's toolset, and
# core's `browser` toolset is browser_exec. Hermes installs the plugin and
# converts `browser` -> `camofox` on its own, once, because CAMOFOX_URL is set.
# Re-adding `browser` here would turn browser_exec back on next to Camofox.
# Fixed Camofox identity so browser_navigate reuses the persisted Reddit
# login (see reddit-login.py) instead of a fresh random session each task.
docker exec hermes sed -i "s|user_id: ''|user_id: hermes-reddit|" /opt/data/config.yaml

# A Hermes profile can carry its own FULL config.yaml that shadows the root
# one entirely for that profile's behavior — not merged key-by-key.
# researcher's does (a ~600-line standalone copy, not a small override),
# which is how Barbero silently ended up on a different model/max_turns/
# auto_thread AND an unauthenticated Camofox identity despite every
# correction above landing correctly in the root file. Propagate the same
# corrected values to every profile config.yaml that defines them — first
# occurrence only, so unrelated nested keys with the same name (e.g.
# goals.max_turns) aren't touched — so this class of drift can't recur for
# any profile, present or future, without a manual patch each time.
ROOT_MODEL=$(docker exec hermes sed -n '0,/^  default: /{s/^  default: //p}' /opt/data/config.yaml)
ROOT_MAX_TURNS=$(docker exec hermes sed -n '0,/^  max_turns: /{s/^  max_turns: //p}' /opt/data/config.yaml)
ROOT_AUTO_THREAD=$(docker exec hermes sed -n '0,/^  auto_thread: /{s/^  auto_thread: //p}' /opt/data/config.yaml)
#
# The model is the exception: some profiles deliberately run a different one
# (Bruno deepseek-v4-pro, KITT glm-5.3-flash, Calvino glm-5.3). Copying the root model
# over them silently flattened every bot onto the default's model on each
# deploy (found 2026-09-25). Each profile's model comes from its config.yaml
# in this repo — the source of truth — falling back to the root model only
# for a profile the repo doesn't define one for.
for pc in $(docker exec hermes sh -c 'ls /opt/data/profiles/*/config.yaml 2>/dev/null' || true); do
  profile=$(basename "$(dirname "$pc")")
  want_model=$(sed -n '0,/^  default: /{s/^  default: //p}' "/opt/hermes-deploy/profiles/$profile/config.yaml" 2>/dev/null || true)
  docker exec hermes sed -i "0,/^  default: /{s|^  default: .*|  default: ${want_model:-$ROOT_MODEL}|}" "$pc"
  docker exec hermes sed -i "0,/^  max_turns: /{s|^  max_turns: .*|  max_turns: $ROOT_MAX_TURNS|}" "$pc"
  docker exec hermes sed -i "0,/^  auto_thread: /{s|^  auto_thread: .*|  auto_thread: $ROOT_AUTO_THREAD|}" "$pc"
  docker exec hermes sed -i "s|user_id: ''|user_id: hermes-reddit|" "$pc"
done

# Pin auxiliary.compression to the explicit ollama route. provider:auto's
# discovery chain can reach an endpoint with no Authorization header and abort
# context compression with "401 Missing Authentication header". Idempotent;
# patches the root config and every profile config inside the container.
# See terraform/scripts/fix-aux-routes.py.
docker exec hermes /opt/hermes/.venv/bin/python /opt/hermes-deploy/terraform/scripts/fix-aux-routes.py || true

# Cron fleet default (Hermes v0.21): every cron job remembers the provider
# it was created with, and jobs created under v0.17 recorded our
# `provider: auto` + ollama.com base_url as 'openrouter' — so after the
# upgrade they looked for an OPENROUTER_API_KEY and failed with "No LLM
# provider configured" (`hermes cron resnap` just re-records 'openrouter').
# cron.model_provider/cron.model outrank that snapshot, so jobs stay unpinned
# and follow one place. cron.model tracks the root model on every deploy;
# when changing the default model live, change it here too.
if docker exec hermes grep -q '^  model_provider:' /opt/data/config.yaml; then
  docker exec hermes sed -i "/^cron:$/,/^[a-z]/{s|^  model: .*|  model: $ROOT_MODEL|}" /opt/data/config.yaml
else
  docker exec hermes sed -i "/^cron:$/a\\  model: $ROOT_MODEL\\n  model_provider: auto" /opt/data/config.yaml
fi

# Narrow, Reddit-only credentials file for reddit-login.py — deliberately
# NOT /tmp/hermes-deploy.env, which also holds Discord tokens, R2 keys, the
# email password and API keys. Claudiano/Barbero can safely run
# reddit-login.py themselves (it only ever reads this file), without ever
# needing to touch the shared secrets blob. Lives in the volume so it
# survives restarts and is visible at /opt/data/.reddit-credentials inside
# the container as well as /root/.hermes/.reddit-credentials on the host.
if [ -n "${REDDIT_USERNAME:-}" ] && [ -n "${REDDIT_PASSWORD:-}" ]; then
  cat > /root/.hermes/.reddit-credentials <<EOF
REDDIT_USERNAME=$REDDIT_USERNAME
REDDIT_PASSWORD=$REDDIT_PASSWORD
EOF
  chmod 600 /root/.hermes/.reddit-credentials
  chown 10000:10000 /root/.hermes/.reddit-credentials
fi

# Same narrow-file pattern for Blind (teamblind.com) — see blind-login.py.
if [ -n "${BLIND_USERNAME:-}" ] && [ -n "${BLIND_PASSWORD:-}" ]; then
  cat > /root/.hermes/.blind-credentials <<EOF
BLIND_USERNAME=$BLIND_USERNAME
BLIND_PASSWORD=$BLIND_PASSWORD
EOF
  chmod 600 /root/.hermes/.blind-credentials
  chown 10000:10000 /root/.hermes/.blind-credentials
fi

# Fresh Camofox installs need an initial Reddit login. setup-camofox.sh does
# it itself when the credentials file exists; otherwise it leaves this marker,
# acted on here once the credentials file above is available.
if [ -f /tmp/camofox-needs-reddit-login ]; then
  echo "Logging Camofox into Reddit..."
  python3 /opt/hermes-deploy/terraform/scripts/reddit-login.py || \
    echo "Reddit login failed — run reddit-login.py manually to retry"
  rm -f /tmp/camofox-needs-reddit-login
fi

# Restart to pick up the corrected config.yaml (Hermes reads it at startup
# only). Runs BEFORE the per-profile Discord bot block below, not after —
# `docker compose restart gateway` resets s6's runtime service state back
# to its static defaults, undoing any `s6-svc -d` stop from a prior run.
# Confirmed live: with this restart last, a profile explicitly stopped
# below would come right back up on this restart, and — without its own
# .env, since that part of the fix does hold — silently fall back to
# connecting on the *shared default* bot token instead, alongside
# whichever profile already legitimately uses it. The per-profile start/
# stop below needs to be the actual last word.
cd /opt/hermes && docker compose restart gateway 2>/dev/null || true
until docker exec hermes echo ready 2>/dev/null; do
  echo "Waiting for hermes container..."
  sleep 3
done

# Per-profile Discord bots (from PROFILE_DISCORD_TOKENS map). Runs here,
# not in setup-hermes.sh, because this script's rclone copy above would
# otherwise silently restore a removed profile's stale .env right back —
# confirmed live: swapping which profile owns a token stopped the old
# profile's gateway for the moment, but the restore brought its .env back
# from an older R2 snapshot, and it reconnected with a token that had
# since been reassigned, racing the new profile for the same Discord
# session.
echo "$PROFILE_DISCORD_TOKENS" | python3 -c "
import glob, sys, json, os
tokens = json.loads(sys.stdin.read())
for profile, token in tokens.items():
    if not token:
        continue
    profile_dir = f'/root/.hermes/profiles/{profile}'
    os.makedirs(profile_dir, exist_ok=True)
    env_path = f'{profile_dir}/.env'
    with open(env_path, 'w') as f:
        f.write(f'DISCORD_BOT_TOKEN={token}\n')
        f.write(f'DISCORD_ALLOWED_USERS={os.environ[\"DISCORD_ALLOWED_USERS\"]}\n')
        f.write(f'OLLAMA_API_KEY={os.environ[\"OLLAMA_API_KEY\"]}\n')
        f.write(f'OLLAMA_BASE_URL=https://ollama.com/v1\n')
    os.system(f'chown -R 10000:10000 {env_path}')
    print(f'  Configured Discord bot for profile: {profile}')

for env_path in glob.glob('/root/.hermes/profiles/*/.env'):
    profile = env_path.split('/')[-2]
    if not tokens.get(profile):
        os.remove(env_path)
        print(f'  Removed stale Discord bot credentials for profile: {profile}')
"

# Per-profile GitHub tokens for coder (Kitt) and bruno-barbieri (Bruno) —
# deliberately distinct identities, not the shared /opt/data/.github_token,
# so Bruno reviewing Kitt's PR isn't the same GitHub account approving its
# own PR (branch protection rules can block or devalue that). Same
# staleness trap as the Discord/Ollama .env above applies here too, so
# this runs in this script, not setup-hermes.sh.
python3 -c "
import os
tokens = {
    'coder': os.environ.get('KITT_GITHUB_TOKEN', ''),
    'bruno-barbieri': os.environ.get('BRUNO_GITHUB_TOKEN', ''),
}
for profile, token in tokens.items():
    if not token:
        continue
    profile_dir = f'/root/.hermes/profiles/{profile}'
    os.makedirs(profile_dir, exist_ok=True)
    token_path = f'{profile_dir}/.github_token'
    with open(token_path, 'w') as f:
        f.write(token)
    os.system(f'chown 10000:10000 {token_path} && chmod 600 {token_path}')
    print(f'  Configured GitHub token for profile: {profile}')
"

# Start gateway services: only profiles with tokens, stop the rest.
#
# Uses `hermes gateway start/stop` (via HERMES_HOME pointed at the
# profile), NOT raw `s6-svc -u/-d` — found live that s6-svc only changes
# the CURRENT container's runtime state. On every container boot, an
# earlier boot hook (container_boot.py, "reconcile_profile_gateways")
# reads each profile's *persisted* profiles/<name>/gateway_state.json
# and auto-restarts exactly the ones whose `desired_state` says
# "running", regardless of whatever s6 runtime state existed before the
# restart. A profile stopped only via s6-svc comes right back on the very
# next restart (including the config-picking-up restart earlier in this
# same script) — confirmed live twice tonight, the second time by reading
# container_boot.py directly rather than guessing again from timestamps.
# The `hermes gateway` CLI is what actually writes `desired_state`.
#
# Since v0.22 (multiplex-only), ONE root gateway (gateway-default) serves
# every profile; the boot hook folds the named slots' intent into it. On a
# named profile `gateway stop` now PARKS it (writes profiles/<name>/
# gateway.parked, so the host gateway stops serving it) and `gateway start`
# unparks it. Same calls, same intent: profiles without a token stay offline.
docker exec hermes /opt/hermes/.venv/bin/hermes gateway start 2>/dev/null || true
# Park/unpark only once the host gateway is up. Found live on the v0.23.5
# upgrade: `gateway stop` sent ~30s into the gateway's boot printed nothing,
# wrote no gateway.parked, and the token-less profiles stayed served.
for _ in $(seq 1 40); do
  docker exec hermes /opt/hermes/.venv/bin/hermes gateway list 2>/dev/null | grep -q '✓ default' && break
  sleep 3
done
echo "$PROFILE_DISCORD_TOKENS" | python3 -c "
import sys, json, os, subprocess

tokens = json.loads(sys.stdin.read())
profiles_with_tokens = {p for p, t in tokens.items() if t}

result = subprocess.run(['docker', 'exec', 'hermes', 'ls', '/opt/data/profiles/'], capture_output=True, text=True)
# 'default' shows up as a profiles/ subdirectory (deploy-profiles.sh
# copies its SOUL.md/config.yaml there like any other profile), but it
# is NOT a real gateway target the way the others are — the default
# profile's actual home is /opt/data itself, already started explicitly
# above. Including it here stops the main shared-token gateway right
# after starting it (confirmed live: took the whole default gateway
# down with a real outage) since it never appears in
# PROFILE_DISCORD_TOKENS to begin with.
all_profiles = [p for p in result.stdout.split() if p and p != 'default']

import time
for profile in all_profiles:
    home = f'/opt/data/profiles/{profile}'
    marker = f'/root/.hermes/profiles/{profile}/gateway.parked'
    if profile in profiles_with_tokens:
        # Served by the host gateway unless parked; `gateway start` on a
        # served profile only prints a refusal, so unpark only when needed.
        if os.path.exists(marker):
            os.system(f'docker exec -e HERMES_HOME={home} hermes /opt/hermes/.venv/bin/hermes gateway start >/dev/null 2>&1 || true')
        print(f'  Serving gateway: {profile}' + (' (STILL PARKED)' if os.path.exists(marker) else ''))
    else:
        # Verify the park actually landed (marker on disk); retry while the
        # host gateway finishes settling.
        for attempt in range(5):
            os.system(f'docker exec -e HERMES_HOME={home} hermes /opt/hermes/.venv/bin/hermes gateway stop >/dev/null 2>&1 || true')
            if os.path.exists(marker):
                break
            time.sleep(5)
        print(f'  Parked gateway (no token): {profile}' if os.path.exists(marker)
              else f'  WARNING: could not park {profile}')
"

echo "=== Restore complete ==="
