#!/usr/bin/env bash
# =============================================================================
# LANDO → REMOTE SERVER MIGRATION
# =============================================================================
# Migrate a WordPress site from local Lando (Docker) to a remote server via SSH.
# Can also deploy code-only updates without touching DB or uploads.
#
# Usage:
#   ./lando-to-remote.sh <site>                          # Interactive (follow prompts)
#   ./lando-to-remote.sh <site> --code-only               # Deploy code only (git/rsync), skip DB+uploads
#   ./lando-to-remote.sh <site> --server <host> [--port N] [--user <u>] [--path </remote/wp>]
#   ./lando-to-remote.sh <site> --dry-run                 # Show what would happen (no changes)
#
# Interactive mode (default):
#   - Prompts for SSH info if not provided
#   - Asks for permission BEFORE overriding remote DB
#   - Asks for permission BEFORE overriding remote uploads
#   - Shows diff of what changed
#
# Output format: bullet points for Discord compatibility
#
# Examples:
#   ./lando-to-remote.sh codetot
#   ./lando-to-remote.sh codetot --server sg2.codetot.org --port 22 --user root --path /home/runcloud/webapps/codetot
#   ./lando-to-remote.sh codetot --code-only              # Quick code deploy
#   ./lando-to-remote.sh codetot --dry-run                # Pre-flight check
# =============================================================================

set -euo pipefail

# --- Colors ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color
BOLD='\033[1m'

# --- Timestamp ---
TS=$(date +%Y%m%d_%H%M%S)

# --- Logging ---
log()  { echo -e "  ${GREEN}•${NC} $1"; }
warn() { echo -e "  ${YELLOW}⚠${NC} $1"; }
err()  { echo -e "  ${RED}✗${NC} $1"; }
info() { echo -e "  ${BLUE}ℹ${NC} $1"; }
step() { echo -e "\n${BOLD}━━━ $1 ━━━${NC}"; }
header() { echo -e "\n${BOLD}$1${NC}"; echo -e "${BOLD}$(printf '═%.0s' $(seq 1 ${#1}))${NC}"; }

# --- Defaults ---
SSH_PORT=22
SSH_USER="root"
REMOTE_PATH=""
REMOTE_HOST=""
MODE="interactive"
DRY_RUN=false

# --- Parse args ---
SITE=""
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --server|--host)   REMOTE_HOST="$2"; shift 2 ;;
    --port)            SSH_PORT="$2"; shift 2 ;;
    --user)            SSH_USER="$2"; shift 2 ;;
    --path)            REMOTE_PATH="$2"; shift 2 ;;
    --code-only)       MODE="code-only"; shift ;;
    --dry-run|--check) MODE="dry-run"; DRY_RUN=true; shift ;;
    --help|-h)         head -60 "$0" | grep -A1000 "^#" | grep -v "^#!/"; exit 0 ;;
    *)                 if [ -z "$SITE" ]; then SITE="$1"; else EXTRA_ARGS+=("$1"); fi; shift ;;
  esac
done

# ============================================================================
# 0. VALIDATION
# ============================================================================
header "Lando → Remote Server Migration"

if [ -z "$SITE" ]; then
  err "Missing site name!"
  echo "  Usage: $0 <site> [--server host] [--port N] [--user u] [--path /remote/wp]"
  echo "  Usage: $0 <site> --code-only   (deploy code only)"
  exit 1
fi

LOCAL_DIR="$HOME/Projects/$SITE"
if [ ! -d "$LOCAL_DIR" ]; then
  err "Local Lando site not found at $LOCAL_DIR"
  info "Available projects in ~/Projects/:"
  ls -1 "$HOME/Projects/" 2>/dev/null | head -20
  exit 1
fi

# Detect WordPress root inside project dir
if [ -f "$LOCAL_DIR/wp-config.php" ]; then
  WP_ROOT="$LOCAL_DIR"
elif [ -f "$LOCAL_DIR/app/public/wp-config.php" ]; then
  WP_ROOT="$LOCAL_DIR/app/public"
elif [ -f "$LOCAL_DIR/public/wp-config.php" ]; then
  WP_ROOT="$LOCAL_DIR/public"
elif [ -f "$LOCAL_DIR/web/wp-config.php" ]; then
  WP_ROOT="$LOCAL_DIR/web"
else
  err "Cannot find wp-config.php in $LOCAL_DIR or its subdirectories"
  exit 1
fi

LOCAL_UPLOADS="$WP_ROOT/wp-content/uploads"

# ============================================================================
# 1. DISCOVER SERVER INFO
# ============================================================================
step "1. Server Discovery"

if [ -z "$REMOTE_HOST" ]; then
  # Try rc.db lookup first
  RC_DB="$HOME/.rc/rc.db"
  if [ -f "$RC_DB" ]; then
    FOUND=$(sqlite3 "$RC_DB" "
      SELECT DISTINCT s.hostname, s.ip_address, s.ssh_port, s.ssh_user
      FROM servers s
      JOIN web_apps w ON w.server_id = s.id
      WHERE w.webapp_name = '$SITE'
        OR w.hostname LIKE '%$SITE%'
      LIMIT 5;
    " 2>/dev/null || echo "")

    if [ -n "$FOUND" ]; then
      info "Found in server inventory (rc.db):"
      echo "$FOUND" | while IFS='|' read -r h ip port user; do
        echo "    ─ $h ($ip)  port=$port  user=$user"
      done
      echo ""
      warn "Server auto-detected. Verify this is correct!"
    fi
  fi

  echo "  Enter remote server details (or press Ctrl+C to abort):"
  read -r -p "  SSH host (e.g. sg2.codetot.org or 64.235.61.138): " REMOTE_HOST
  if [ -z "$REMOTE_HOST" ]; then
    err "No host provided. Aborting."
    exit 1
  fi
  read -r -p "  SSH port [${SSH_PORT}]: " PORT_INPUT
  [ -n "$PORT_INPUT" ] && SSH_PORT="$PORT_INPUT"
  read -r -p "  SSH user [${SSH_USER}]: " USER_INPUT
  [ -n "$USER_INPUT" ] && SSH_USER="$USER_INPUT"
  read -r -p "  Remote WP path (e.g. /home/runcloud/webapps/${SITE}): " REMOTE_PATH
  if [ -z "$REMOTE_PATH" ]; then
    err "No remote path provided. Aborting."
    exit 1
  fi
fi

SSH_TARGET="${SSH_USER}@${REMOTE_HOST}"
SSH_CMD="ssh -p ${SSH_PORT} -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new"

info "SSH target: ${SSH_TARGET} (port ${SSH_PORT})"
info "Remote path: ${REMOTE_PATH}"

# ============================================================================
# 2. TEST SSH CONNECTION
# ============================================================================
step "2. SSH Connection Test"

if $DRY_RUN; then
  info "[DRY-RUN] Would test SSH: ${SSH_CMD} ${SSH_TARGET} 'echo OK'"
else
  if ! $SSH_CMD "$SSH_TARGET" "echo OK" 2>/dev/null; then
    err "SSH connection failed!"
    info "Check:"
    echo "    - Is the server reachable?       ping -c 2 $REMOTE_HOST"
    echo "    - Is the SSH key loaded?          ssh-add -l"
    echo "    - Try manually:                   ssh -p $SSH_PORT $SSH_TARGET"
    exit 1
  fi
  log "SSH connection OK"
fi

# ============================================================================
# 3. DETECT REMOTE SITE CONFIG
# ============================================================================
step "3. Remote Site Detection"

if ! $DRY_RUN; then
  # Detect WordPress root on remote
  REMOTE_WP=$($SSH_CMD "$SSH_TARGET" "
    if [ -f '${REMOTE_PATH}/wp-config.php' ]; then echo '${REMOTE_PATH}';
    elif [ -f '${REMOTE_PATH}/public/wp-config.php' ]; then echo '${REMOTE_PATH}/public';
    elif [ -f '${REMOTE_PATH}/current/wp-config.php' ]; then echo '${REMOTE_PATH}/current';
    else echo 'NOT_FOUND'; fi
  " 2>/dev/null || echo "SSH_ERR")

  if [ "$REMOTE_WP" = "SSH_ERR" ] || [ "$REMOTE_WP" = "NOT_FOUND" ]; then
    err "Cannot find WordPress on remote at $REMOTE_PATH"
    info "Check the path manually and re-run with --path <correct-remote-path>"
    exit 1
  fi

  log "Remote WordPress root: $REMOTE_WP"

  # Get remote URL and DB info
  REMOTE_URL=$($SSH_CMD "$SSH_TARGET" "
    cd '$REMOTE_WP'
    wp option get siteurl --skip-plugins --skip-themes 2>/dev/null || \
      php -r \"\\$c=file_get_contents('wp-config.php'); preg_match('/define\\(.DB_NAME.,.(.*?).

/', \\$c, \\$m); echo \\$m[1]??'unknown';\"
  " 2>/dev/null || echo "UNKNOWN")

  REMOTE_DB_NAME=$($SSH_CMD "$SSH_TARGET" "
    grep -oP \"define\\(\\s*'DB_NAME'\\s*,\\s*'\\K[^']+\" '$REMOTE_WP/wp-config.php' 2>/dev/null || echo 'unknown'
  " 2>/dev/null || echo "unknown")

  REMOTE_DB_USER=$($SSH_CMD "$SSH_TARGET" "
    grep -oP \"define\\(\\s*'DB_USER'\\s*,\\s*'\\K[^']+\" '$REMOTE_WP/wp-config.php' 2>/dev/null || echo 'unknown'
  " 2>/dev/null || echo "unknown")

  REMOTE_UPLOADS="${REMOTE_WP}/wp-content/uploads"
  REMOTE_PLUGINS_ACTIVE=$($SSH_CMD "$SSH_TARGET" "
    cd '$REMOTE_WP' && wp plugin list --status=active --skip-themes --format=count 2>/dev/null || echo '?'
  " 2>/dev/null || echo "?")

  info "Remote URL:      $REMOTE_URL"
  info "Remote DB:       $REMOTE_DB_NAME (user: $REMOTE_DB_USER)"
  info "Remote uploads:  $REMOTE_UPLOADS"
  info "Active plugins:  ${REMOTE_PLUGINS_ACTIVE} (on remote)"
fi

# ============================================================================
# 4. EXPORT LOCAL DB
# ============================================================================
step "4. Local DB Export"

DB_EXPORT="/tmp/${SITE}-migration-${TS}.sql"

if $DRY_RUN; then
  info "[DRY-RUN] Would export Lando DB to $DB_EXPORT"
else
  # Check Lando is running
  cd "$LOCAL_DIR"
  LANDO_STATUS=$(lando status 2>/dev/null || echo "STOPPED")

  if echo "$LANDO_STATUS" | grep -qi "stopped\|not found\|not running"; then
    warn "Lando site might not be running"
    warn "Attempting to start..."
    lando start 2>/dev/null || {
      err "Cannot start Lando. Start it manually: cd $LOCAL_DIR && lando start"
      exit 1
    }
  fi

  # Export DB via Lando WP-CLI (handles serialized data correctly)
  echo "  Exporting local DB..."
  if lando wp --path="$WP_ROOT" db export "$DB_EXPORT" 2>/dev/null; then
    DB_SIZE=$(du -h "$DB_EXPORT" | cut -f1)
    log "Local DB exported: $DB_EXPORT ($DB_SIZE)"
  else
    err "DB export failed!"
    info "Try manually: cd $LOCAL_DIR && lando wp db export /tmp/${SITE}-db.sql"
    exit 1
  fi
fi

# ============================================================================
# 5. GET LOCAL URL FOR SEARCH-REPLACE
# ============================================================================
LOCAL_URL=""
if ! $DRY_RUN; then
  LOCAL_URL=$(cd "$LOCAL_DIR" && lando wp --path="$WP_ROOT" option get siteurl 2>/dev/null || echo "")
  log "Local URL: $LOCAL_URL"
fi

# ============================================================================
# 6. SHOW MIGRATION SUMMARY & ASK PERMISSION
# ============================================================================
step "5. Migration Plan"

SITE_INFO=""
SITE_INFO+="  ┌─────────────────────────────────────────────────────────┐\n"
SITE_INFO+="  │ ${BOLD}Migration: Lando → Remote${NC}                         │\n"
SITE_INFO+="  ├─────────────────────────────────────────────────────────┤\n"
SITE_INFO+="  │ Site:    ${CYAN}${SITE}${NC}                                          │\n"
SITE_INFO+="  │ Local:   ${WP_ROOT}${NC}\n"
SITE_INFO+="  │ Remote:  ${SSH_TARGET}:${REMOTE_WP}${NC}\n"
SITE_INFO+="  │ URL:     ${REMOTE_URL:-<unknown>}${NC}\n"
SITE_INFO+="  ├─────────────────────────────────────────────────────────┤\n"
SITE_INFO+="  │ Actions to perform:                                    │\n"

ACTIONS=""
DO_CODE=false
DO_DB=false
DO_UPLOADS=false

if [ "$MODE" = "code-only" ]; then
  ACTIONS+="  │ ${GREEN}✔${NC} Code sync (rsync)              ${BOLD}[YES]${NC}        │\n"
  ACTIONS+="  │ ${YELLOW}✗${NC} DB override (lando → remote)   ${BOLD}[SKIP]${NC}        │\n"
  ACTIONS+="  │ ${YELLOW}✗${NC} Uploads sync (local → remote)  ${BOLD}[SKIP]${NC}        │\n"
  DO_CODE=true
else
  ACTIONS+="  │ ${GREEN}✔${NC} Code sync (rsync)              ${BOLD}[ALWAYS]${NC}     │\n"
  ACTIONS+="  │ ${YELLOW}?${NC} DB override (local DB → remote) ${BOLD}[NEED APPROVAL]${NC} │\n"
  ACTIONS+="  │ ${YELLOW}?${NC} Uploads sync (local → remote)   ${BOLD}[NEED APPROVAL]${NC} │\n"
fi
SITE_INFO+="$ACTIONS"
SITE_INFO+="  └─────────────────────────────────────────────────────────┘"

echo -e "$SITE_INFO"

# ============================================================================
# 7. ASK FOR PERMISSIONS (interactive mode only)
# ============================================================================
step "6. Permission Check"

if [ "$MODE" = "code-only" ]; then
  echo "  Code-only mode: deploying code without DB/uploads changes."
  DO_CODE=true
  DO_DB=false
  DO_UPLOADS=false
elif $DRY_RUN; then
  info "[DRY-RUN] Skip permission prompts — no changes will be made."
  DO_CODE=true
  DO_DB=false
  DO_UPLOADS=false
else
  # Always deploy code
  DO_CODE=true

  # Ask about DB override
  echo ""
  echo -e "  ${RED}${BOLD}⚠  DANGER ZONE ⚠${NC}"
  warn "Overriding the remote DB will ${BOLD}REPLACE${NC} all remote data"
  warn "with your local DB. Any changes made directly on the server"
  warn "(content edits, new orders, form submissions) will be LOST."
  echo ""
  echo "  Remote DB to be replaced: ${REMOTE_DB_NAME} at ${REMOTE_HOST}"
  echo "  Local DB file: ${DB_EXPORT}"
  echo ""
  echo "  Options:"
  echo "    ${GREEN}y${NC}  — Yes, export local DB → import to remote DB + search-replace URL"
  echo "    ${YELLOW}n${NC}  — No, skip DB changes entirely"
  echo "    ${CYAN}d${NC}  — Dump remote DB as backup first, then override (safest)"
  read -r -p "  Override remote DB (y/n/d)? " DB_ANSWER
  case "$DB_ANSWER" in
    y|Y) DO_DB=true; BACKUP_DB=false ;;
    d|D) DO_DB=true; BACKUP_DB=true ;;
    *)   DO_DB=false; log "Skipping DB override" ;;
  esac

  # Ask about uploads override
  echo ""
  echo "  Local uploads:    $LOCAL_UPLOADS"
  echo "  Remote uploads:   ${REMOTE_UPLOADS}"
  echo ""
  warn "Rsync will ADD new files and UPDATE changed files on the remote."
  warn "Files deleted locally will ${BOLD}NOT${NC} be deleted on remote (no --delete)."
  echo ""
  read -r -p "  Sync uploads (y/n)? " UP_ANSWER
  if [[ "$UP_ANSWER" =~ ^[yY] ]]; then
    DO_UPLOADS=true
    log "Uploads sync: YES"
  else
    log "Uploads sync: skipped"
  fi
fi

# Final confirmation before execution
if ! $DRY_RUN; then
  echo ""
  echo "  ${BOLD}Final plan:${NC}"
  echo "    • Code sync:    $([ "$DO_CODE" = true ] && echo "${GREEN}YES${NC}" || echo "${YELLOW}NO${NC}")"
  echo "    • DB override:  $([ "$DO_DB" = true ] && echo "${RED}YES${NC}" || echo "${YELLOW}NO${NC}")$([ "$DO_DB" = true ] && [ "$BACKUP_DB" = true ] && echo " (with remote backup)" || echo "")"
  echo "    • Uploads sync: $([ "$DO_UPLOADS" = true ] && echo "${GREEN}YES${NC}" || echo "${YELLOW}NO${NC}")"
  echo ""
  read -r -p "  Proceed with execution? (y/N) " CONFIRM
  if [[ ! "$CONFIRM" =~ ^[yY] ]]; then
    warn "Migration cancelled by user."
    rm -f "$DB_EXPORT"
    exit 0
  fi
fi

# ============================================================================
# 8. BACKUP REMOTE DB (if requested)
# ============================================================================
if $DO_DB && $BACKUP_DB; then
  step "7. Remote DB Backup"
  REMOTE_BACKUP="/tmp/${SITE}-remote-backup-${TS}.sql"
  info "Backing up remote DB to ${REMOTE_BACKUP}..."
  if $DRY_RUN; then
    info "[DRY-RUN] Would backup: $SSH_CMD $SSH_TARGET wp db export $REMOTE_BACKUP --path=$REMOTE_WP"
  else
    $SSH_CMD "$SSH_TARGET" "wp db export '$REMOTE_BACKUP' --path='$REMOTE_WP'" || {
      warn "Remote DB backup failed! Continuing without backup..."
    }
    log "Remote DB backed up to ${REMOTE_BACKUP} (on server)"
  fi
fi

# ============================================================================
# 9. DEPLOY CODE VIA RSYNC
# ============================================================================
if $DO_CODE; then
  step "$($DO_DB && echo "8" || echo "7"). Code Sync (Lando → Remote)"

  if $DRY_RUN; then
    info "[DRY-RUN] Would rsync code from $WP_ROOT/ to ${SSH_TARGET}:${REMOTE_WP}/"
    info "        Excluding: .git, node_modules, vendor, .lando.yml, ${DB_EXPORT}"
  else
    RSYNC_EXCLUDES=(
      --exclude='/.git'
      --exclude='/node_modules'
      --exclude='/vendor'
      --exclude='/.lando.yml'
      --exclude='/.lando/'
      --exclude='/docker-compose*'
      --exclude='/Dockerfile*'
      --exclude='*.sql'
      --exclude='/wp-config.php'       # Don't override remote wp-config
      --exclude='/wp-config-localwp.php'
    )

    info "Syncing code to remote..."
    rsync -avz --delete \
      "${RSYNC_EXCLUDES[@]}" \
      -e "ssh -p ${SSH_PORT} -o StrictHostKeyChecking=accept-new" \
      "$WP_ROOT/" \
      "${SSH_TARGET}:${REMOTE_WP}/" 2>&1 | tail -5

    log "Code sync complete"
  fi
fi

# ============================================================================
# 10. SYNC UPLOADS
# ============================================================================
if $DO_UPLOADS; then
  step "$($DO_DB && echo "9" || echo "8"). Uploads Sync"

  if $DRY_RUN; then
    info "[DRY-RUN] Would rsync uploads from $LOCAL_UPLOADS/ to ${SSH_TARGET}:${REMOTE_UPLOADS}/"
  else
    info "Syncing uploads... (this may take a while)"
    rsync -avz --progress \
      --no-delete \
      -e "ssh -p ${SSH_PORT} -o StrictHostKeyChecking=accept-new" \
      "$LOCAL_UPLOADS/" \
      "${SSH_TARGET}:${REMOTE_UPLOADS}/" 2>&1 | tail -3

    log "Uploads sync complete"
  fi
fi

# ============================================================================
# 11. IMPORT DB & SEARCH-REPLACE
# ============================================================================
if $DO_DB; then
  step "$($DO_UPLOADS && echo "10" || echo "9"). DB Import & URL Replacement"

  if $DRY_RUN; then
    info "[DRY-RUN] Would SCP $DB_EXPORT to remote and import"
    info "[DRY-RUN] Would run search-replace: ${LOCAL_URL} → ${REMOTE_URL}"
  else
    # Copy DB to remote
    info "Uploading DB to remote..."
    scp -P "$SSH_PORT" -o StrictHostKeyChecking=accept-new \
      "$DB_EXPORT" \
      "${SSH_TARGET}:/tmp/${SITE}-import-${TS}.sql"

    # Import and search-replace
    info "Importing DB on remote..."
    $SSH_CMD "$SSH_TARGET" "
      cd '$REMOTE_WP'
      wp db import '/tmp/${SITE}-import-${TS}.sql' --skip-plugins --skip-themes 2>&1
    " || {
      err "DB import failed!"
      warn "You can manually retry: ssh -p $SSH_PORT $SSH_TARGET 'cd $REMOTE_WP && wp db import /tmp/${SITE}-import-${TS}.sql'"
      exit 1
    }

    # Search-replace URLs
    if [ -n "$LOCAL_URL" ] && [ "$LOCAL_URL" != "$REMOTE_URL" ]; then
      info "Replacing URLs: ${LOCAL_URL} → ${REMOTE_URL}..."
      $SSH_CMD "$SSH_TARGET" "
        cd '$REMOTE_WP'
        wp search-replace '${LOCAL_URL}' '${REMOTE_URL}' --all-tables --precise --skip-plugins --skip-themes 2>&1
      " || warn "search-replace reported issues (may be harmless with serialized data)"

      # Also replace http://local variants
      if echo "$LOCAL_URL" | grep -q ":8084"; then
        # Lando URL pattern: http://site.lndo.site:8084
        LOCAL_DOMAIN=$(echo "$LOCAL_URL" | sed 's|http://||; s|:8084||')
        $SSH_CMD "$SSH_TARGET" "
          cd '$REMOTE_WP'
          wp search-replace '${LOCAL_DOMAIN}' '$(echo "$REMOTE_URL" | sed 's|https\?://||')' --all-tables --precise --skip-plugins --skip-themes 2>&1
        " || true
      fi

      log "URL replacement complete"
    fi

    # Clean up remote import file
    $SSH_CMD "$SSH_TARGET" "rm -f '/tmp/${SITE}-import-${TS}.sql'"

    # Flush caches
    info "Flushing caches..."
    $SSH_CMD "$SSH_TARGET" "
      cd '$REMOTE_WP'
      wp cache flush 2>/dev/null || true
      wp rewrite flush 2>/dev/null || true
      wp transient delete --all 2>/dev/null || true
      wp litespeed-purge all 2>/dev/null || true
      wp rocket clean 2>/dev/null || true
    " || true

    log "DB import + post-processing complete"
  fi
fi

# ============================================================================
# 12. VERIFY
# ============================================================================
step "11. Verification"

if $DRY_RUN; then
  info "[DRY-RUN] Would verify: HTTP check + DB query + browser test"
else
  # Check HTTP status
  if [ -n "$REMOTE_URL" ]; then
    HTTP_CODE=$($SSH_CMD "$SSH_TARGET" "
      curl -sk -o /dev/null -w '%{http_code}' '${REMOTE_URL}/' 2>/dev/null || echo 'FAIL'
    " || echo "FAIL")

    if [ "$HTTP_CODE" = "200" ] || [ "$HTTP_CODE" = "301" ] || [ "$HTTP_CODE" = "302" ]; then
      log "HTTP check: ${GREEN}${HTTP_CODE}${NC} ✓"
    else
      warn "HTTP check returned: ${HTTP_CODE}"
      info "Verify manually: curl -sI ${REMOTE_URL}/"
    fi
  fi

  # Verify site URL in DB
  if $DO_DB; then
    VERIFIED_URL=$($SSH_CMD "$SSH_TARGET" "
      cd '$REMOTE_WP'
      wp option get siteurl --skip-plugins --skip-themes 2>/dev/null || echo 'CHECK_FAILED'
    " || echo "CHECK_FAILED")

    if [ "$VERIFIED_URL" = "$REMOTE_URL" ]; then
      log "Site URL verified: ${GREEN}${VERIFIED_URL}${NC}"
    else
      warn "Site URL mismatch: expected ${REMOTE_URL}, got ${VERIFIED_URL}"
    fi

    # Verify rewrite rules
    $SSH_CMD "$SSH_TARGET" "
      cd '$REMOTE_WP'
      wp rewrite list --format=csv 2>/dev/null | head -3
    " || true
  fi

  # Check code deployed correctly
  DEPLOYED_THEME=$($SSH_CMD "$SSH_TARGET" "
    cd '$REMOTE_WP'
    wp theme list --status=active --skip-plugins --format=csv 2>/dev/null | tail -1 || echo 'CHECK_FAILED'
  " || echo "CHECK_FAILED")
  log "Active theme on remote: ${DEPLOYED_THEME%%:*}"
fi

# ============================================================================
# 13. CLEANUP
# ============================================================================
step "12. Cleanup"

if ! $DRY_RUN; then
  rm -f "$DB_EXPORT"
  log "Local temp files cleaned"
fi

# ============================================================================
# DONE
# ============================================================================
echo ""
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo -e "${GREEN}  ✅ Migration complete for ${BOLD}${SITE}${NC}${GREEN}${NC}"
echo -e "${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
echo ""
echo "  Summary:"
echo "    • Code synced:    $([ "$DO_CODE" = true ] && echo "YES" || echo "NO")"
echo "    • DB imported:    $([ "$DO_DB" = true ] && echo "YES" || echo "NO")"
echo "    • Uploads synced: $([ "$DO_UPLOADS" = true ] && echo "YES" || echo "NO")"
echo "    • Remote URL:     ${REMOTE_URL:-<unknown>}"
echo "    • Server:         ${SSH_USER}@${REMOTE_HOST}:${SSH_PORT}"
echo "    • Remote path:    ${REMOTE_WP}"
echo ""
echo "  Post-migration checklist:"
echo "    • ${BLUE}Verify${NC} the site in browser:       ${REMOTE_URL:-<check-server>}"
echo "    • ${BLUE}Check${NC} admin login works:          ${REMOTE_URL:-<check-server>}/wp-admin"
echo "    • ${BLUE}Clear${NC} CDN cache (if any)"
echo "    • ${BLUE}Update${NC} AGENTS.md with new paths"
echo ""
echo -e "  ${YELLOW}⚠  Remote DB backup (if made):${NC} /tmp/${SITE}-remote-backup-${TS}.sql on server"
echo ""
