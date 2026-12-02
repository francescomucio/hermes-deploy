#!/bin/bash
set -euo pipefail

# Load config
set -a
source "${1:-/root/.deploy-staging/hermes-deploy.env}"   # env file path from Terraform (main.tf), root-only staging dir
set +a

# hermes_profiles can trigger on its own (profiles_hash changed) without
# hermes_setup also running, but only hermes_setup normally does the git
# pull — without this, a profile-only edit would deploy stale content from
# whatever /opt/hermes-deploy last had checked out.
cd /opt/hermes-deploy && git pull

echo "=== Deploying profiles ==="

# Copy default SOUL.md to live location
cp /opt/hermes-deploy/profiles/default/SOUL.md /root/.hermes/SOUL.md

# Append timezone to SOUL.md
cat >> /root/.hermes/SOUL.md <<EOF

## Timezone

The user's timezone is $USER_TIMEZONE. When the user mentions a time (e.g. "remind me at 9am", "check at 3pm"), always interpret it as $USER_TIMEZONE. When displaying times to the user, convert from UTC to $USER_TIMEZONE. The system runs in UTC internally — use TZ=$USER_TIMEZONE date to get the user's local time.
EOF

# Deploy all non-default profiles
for profile in /opt/hermes-deploy/profiles/*/; do
  name=$(basename "$profile")
  [ "$name" = "default" ] && continue
  echo "Deploying profile: $name"
  mkdir -p "/root/.hermes/profiles/$name"
  for f in SOUL.md profile.yaml; do
    [ -f "$profile/$f" ] && cp "$profile/$f" "/root/.hermes/profiles/$name/$f"
  done
done

# Our own Hermes plugins (plugins/<name>/ in this repo), copied over and
# enabled. Plugins are opt-in: `hermes plugins enable` adds them to the root
# config's plugins.enabled, which the single multiplexed gateway reads.
for plugin in /opt/hermes-deploy/plugins/*/; do
  [ -d "$plugin" ] || continue
  name=$(basename "$plugin")
  echo "Deploying plugin: $name"
  rm -rf "/root/.hermes/plugins/$name"
  cp -r "$plugin" "/root/.hermes/plugins/$name"
  touch "/root/.hermes/plugins/$name/.from-deploy-repo"   # marks it as ours, see below
  chown -R 10000:10000 "/root/.hermes/plugins/$name"
  docker exec hermes hermes plugins enable "$name" >/dev/null 2>&1 || echo "WARNING: could not enable plugin $name"
done
# A plugin we deployed earlier but since removed/renamed in the repo: disable
# and delete it, so it can't keep running next to its replacement. Plugins
# installed any other way (catalog, by hand) have no marker and are left alone.
for marker in /root/.hermes/plugins/*/.from-deploy-repo /root/.hermes/plugins/voice-languages/plugin.yaml; do
  [ -e "$marker" ] || continue
  name=$(basename "$(dirname "$marker")")
  [ -d "/opt/hermes-deploy/plugins/$name" ] && continue
  echo "Removing plugin no longer in the repo: $name"
  docker exec hermes hermes plugins disable "$name" >/dev/null 2>&1 || true
  rm -rf "/root/.hermes/plugins/$name"
done

# Write himalaya config
mkdir -p /root/.hermes/.config/himalaya
cp /root/.deploy-staging/himalaya-config.toml /root/.hermes/.config/himalaya/config.toml

# Deploy skills from deploy repo
for skill in /opt/hermes-deploy/skills/*/; do
  name=$(basename "$skill")
  echo "Deploying skill: $name"
  mkdir -p "/root/.hermes/skills/$name"
  cp -r "$skill"/* "/root/.hermes/skills/$name/"
done

# Fix ownership
chown -R 10000:10000 /root/.hermes/SOUL.md
chown -R 10000:10000 /root/.hermes/profiles/ 2>/dev/null || true
chown -R 10000:10000 /root/.hermes/.config/ 2>/dev/null || true

echo "=== Restarting gateway ==="
cd /opt/hermes && docker compose restart gateway

echo "=== Profiles deployed ==="
