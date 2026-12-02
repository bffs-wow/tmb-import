#!/bin/sh
set -e

# Helper function to match the Node.js timestamp format
log() {
  # The -u flag forces UTC output
  echo "[$(date -u '+%Y-%m-%d %H:%M:%S')] $1"
}

# 1. Clean up ANY leftover lock files from previous crashes
log "🧹 Cleaning up Chromium lock files..."
rm -f /app/user_data/SingletonLock
rm -f /app/user_data/SingletonCookie
rm -f /app/user_data/SingletonSocket
log "🧹 Pruning Chromium cache to prevent protocol timeouts..."
# These folders are NOT needed for your login session but cause the 'Page.enable' hang
rm -rf /app/user_data/Default/Cache/*
rm -rf /app/user_data/Default/Code\ Cache/*
rm -rf /app/user_data/Default/Service\ Worker/*
rm -rf /app/user_data/Default/WebStorage/*

# 2. Prevent overlapping runs. flock is a kernel-level lock on the lockfile, so
# a stale file left by a SIGKILLed run (reboot, docker kill, OOM) has no holder
# and the next run acquires the lock immediately (self-healing). A live-but-
# wedged holder (entrypoint has no per-step timeout, e.g. a hung git clone)
# would hold flock indefinitely, so an aged lock file is additionally treated as
# defunct and broken. Legitimate runs are hard-capped at ~8 min (5-min watchdog
# in src/app.js + git steps), so 10 minutes is a safe ceiling.
LOCKFILE="/app/temp/tmb-import.lock"
LOCK_TTL_MINUTES=10
# >> (append) so probing never truncates/refreshes a live holder's mtime
exec 9>>"$LOCKFILE"
while ! flock -n 9; do
    if [ -n "$(find "$LOCKFILE" -mmin +"$LOCK_TTL_MINUTES" 2>/dev/null)" ]; then
        log "⚠️ Lockfile is ${LOCK_TTL_MINUTES}m+ old (holder wedged). Breaking stale lock..."
        rm -f "$LOCKFILE"
        exec 9>>"$LOCKFILE"
    else
        log "⚠️ Another import is already running (Lockfile exists). Exiting."
        exit 0
    fi
done
# Remove our own lockfile on exit (a leftover file is harmless, but keep temp clean)
trap 'rm -f "$LOCKFILE"' INT TERM EXIT

# 3. Run the App
node src/app.js

# --- Extract Git Config from YAML ---
GIT_EMAIL=$(grep "GIT_USER_EMAIL:" config.yaml | cut -d '"' -f 2)
GIT_NAME=$(grep "GIT_USER_NAME:" config.yaml | cut -d '"' -f 2)

# Apply the Git configuration extracted from YAML
log "👤 Setting Git identity to: $GIT_NAME <$GIT_EMAIL>"
git config --global user.email "$GIT_EMAIL"
git config --global user.name "$GIT_NAME"

# Define the repo directory
REPO_DIR="repo"

# ssh-keys for github: loaded from host via docker-compose volume (/app/ssh_keys)
SSH_URL="git@github.com:bffs-wow/loot.git"
HTTPS_URL="https://github.com/bffs-wow/loot.git"

clone_url() {
  local url="$SSH_URL"
  if [ -f /app/ssh_keys/id_ed25519 ]; then
    url="$SSH_URL"
  else
    log "⚠️ No SSH key found at /app/ssh_keys/id_ed25519; falling back to HTTPS clone (push will need credentials)."
    url="$HTTPS_URL"
  fi
  echo "$url"
}

# Always deliver a clean gh-pages checkout, but avoid re-downloading the whole
# history every run. Use a reusable partial clone (blob:none + depth 1): the
# working repo holds only the tree/commit metadata, and each blob is fetched
# lazily on first access — so updating one assets/tmb-data.json pulls just that
# file. A fresh clone is ~0.5 MiB instead of ~88 MiB.
if [ -d "$REPO_DIR/.git" ]; then
  log "🔄 Reusing partial clone; fetching latest gh-pages..."
  if ! (cd "$REPO_DIR" && git checkout gh-pages -q && git pull --ff-only origin gh-pages -q); then
    log "⚠️ Pull failed (checkout may be corrupted). Re-cloning fresh..."
    find "$REPO_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
    git clone --depth 1 --filter=blob:none --single-branch --branch gh-pages "$(clone_url)" "$REPO_DIR"
  fi
else
  log "🚚 Cloning repository (partial: trees only, blobs fetched lazily)..."
  git clone --depth 1 --filter=blob:none --single-branch --branch gh-pages "$(clone_url)" "$REPO_DIR"
fi

cd "$REPO_DIR"

# Keep a copy of the previously committed snapshot for the diff/notification step
if [ -f assets/tmb-data.json ]; then
  log "📸 Saving previous snapshot for diffing..."
  cp assets/tmb-data.json ../temp/previous.json
fi

# Copy the downloaded data into the repo
log "📂 Copying data to assets..."
cp ../temp/tmb-data.json assets/tmb-data.json

# Item notes CSV (price overrides) is optional: only copy when the export ran.
# Published under its own name - assets/tmb-items.csv is a hand-curated item
# catalog with a different schema and must not be overwritten.
if [ -f ../temp/tmb-items.csv ]; then
  cp ../temp/tmb-items.csv assets/tmb-item-notes.csv
  log "📂 Copied item notes to assets/tmb-item-notes.csv"
else
  log "ℹ️ No item notes downloaded (EXPORT_ITEMS_URL unset?) - skipping"
fi

# Commit & push
log "🚀 Committing and pushing to GitHub..."
git add .
# Added a quick check to avoid empty commits if nothing changed
if [ -n "$(git status --porcelain)" ]; then
    git commit -m "Automated tmb data import - $(date)"
    git push origin gh-pages
    log "✅ Push successful."
else
    log "ℹ️ No changes detected in data. Skipping commit."
fi

# Clean up repo directory after successful execution
cd ..
log "🧹 Cleaning up repository directory..."
rm -rf "$REPO_DIR"/.* "$REPO_DIR"/* 2>/dev/null || true

# Notify Discord if the data payload changed (empty imports stay silent).
# The import already succeeded at this point — a notification failure must not
# fail the run, so don't let set -e abort us.
if [ -f temp/previous.json ] && [ -f temp/tmb-data.json ]; then
    log "🔔 Checking for data changes to notify about..."
    if node notify.js temp/tmb-data.json temp/previous.json; then
        :
    else
        log "⚠️ Notification step exited with an error (data push already succeeded)."
    fi
else
    log "ℹ️ No previous snapshot yet — skipping notification."
fi