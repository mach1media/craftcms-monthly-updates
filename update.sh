#!/bin/bash

# Craft CMS Update Orchestrator
# Run from project root: .update/update.sh

set -e  # Exit on error

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Get script directory
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
LOG_FILE="$SCRIPT_DIR/logs/update-$(date +%Y%m%d-%H%M%S).log"

# Source helper functions (includes environment detection)
source "$SCRIPT_DIR/scripts/helpers.sh"

# Initialize environment (detects from branch or prompts user)
# Supports: --env=staging, --env=production, --staging, --production
init_environment "update" "$@"

# Export ENV so child scripts (sync-db.sh, etc.) inherit environment without re-prompting
export ENV="$CURRENT_ENV"

# Parse config using helper function
PRODUCTION_URL=$(get_config "production_url")
DEPLOYMENT_METHOD=$(get_config "deployment_method")
PRODUCTION_BRANCH=$(get_config "branch" "main")
RUN_NPM_BUILD=$(get_config "run_npm_build" "false")
NPM_BUILD_COMMAND=$(get_config "npm_build_command" "npm run build")
ASSET_STORAGE_TYPE=$(get_config "asset_storage_type" "local")
ADDITIONAL_SYNC_DIRS=$(get_config "additional_sync_dirs")

# Create log directory
mkdir -p "$SCRIPT_DIR/logs"

# Start logging
exec > >(tee -a "$LOG_FILE")
exec 2>&1

info "Starting Craft CMS update process"
info "Project: $PROJECT_ROOT"
info "Log file: $LOG_FILE"

# Step 1: Navigate to project root
cd "$PROJECT_ROOT" || error "Failed to navigate to project root"
success "✓ In project root"

# Step 2: Pull from git
info "Pulling latest changes from git..."
git pull origin "$PRODUCTION_BRANCH" || pause_on_error "Git pull failed" $EXIT_GIT_FAILED
success "✓ Git pull complete"

# Step 3 & 4: Database sync
info "Syncing database from production..."
# Pass AGENT_MODE to child script
AGENT_MODE="${AGENT_MODE:-0}" "$SCRIPT_DIR/scripts/sync-db.sh" || pause_on_error "Database sync failed" $EXIT_DB_BACKUP_FAILED
success "✓ Database synced"

# Step 5: Asset sync (only for local storage)
if [ "$ASSET_STORAGE_TYPE" = "local" ]; then
    info "Syncing assets from production (local storage)..."
    # Pass AGENT_MODE to child script
    AGENT_MODE="${AGENT_MODE:-0}" "$SCRIPT_DIR/scripts/sync-assets.sh" || pause_on_error "Asset sync failed" $EXIT_ASSET_SYNC_FAILED
    success "✓ Assets synced"
else
    info "Asset storage type: $ASSET_STORAGE_TYPE (cloud storage - skipping local sync)"
fi

# Step 5b: Additional directory sync
if [ -n "$ADDITIONAL_SYNC_DIRS" ]; then
    info "Syncing additional directories from production..."
    "$SCRIPT_DIR/scripts/sync-directories.sh" || pause_on_error "Additional directory sync failed"
    success "✓ Additional directories synced"
fi

# Create or switch to update branch
UPDATE_BRANCH="update/$(date +%Y-%m-%d)"
CURRENT_BRANCH=$(git rev-parse --abbrev-ref HEAD)

if [ "$CURRENT_BRANCH" = "$UPDATE_BRANCH" ]; then
    # Already on the update branch
    info "Already on update branch: $UPDATE_BRANCH"

    # Verify working tree is clean (allow untracked files)
    if ! git diff --quiet || ! git diff --cached --quiet; then
        warning "Working tree has uncommitted changes"
        warning "Continuing with existing changes..."
    fi
    success "✓ Using existing update branch"
elif git show-ref --verify --quiet "refs/heads/$UPDATE_BRANCH"; then
    # Branch exists but we're not on it - switch to it
    info "Update branch exists, switching to: $UPDATE_BRANCH"
    git checkout "$UPDATE_BRANCH" || error "Failed to switch to update branch"
    success "✓ Switched to existing update branch"
else
    # Branch doesn't exist - create it
    info "Creating update branch: $UPDATE_BRANCH"
    git checkout -b "$UPDATE_BRANCH" || error "Failed to create update branch"
    success "✓ Update branch created"
fi

# Step 6: Composer update
info "Running composer update..."

# Get correct Craft command for this project
CRAFT_CMD=$(get_craft_cmd)
info "Using Craft command: $CRAFT_CMD"

# Get Craft CMS version before update (from composer.lock)
CRAFT_VERSION_BEFORE=$(grep -A1 '"name": "craftcms/cms"' composer.lock 2>/dev/null | grep '"version"' | grep -o '[0-9]\+\.[0-9]\+\.[0-9]\+' | head -1 || echo "")

ddev composer update || pause_on_error "Composer update failed" $EXIT_COMPOSER_FAILED

# Get Craft CMS version after update (from composer.lock)
CRAFT_VERSION_AFTER=$(grep -A1 '"name": "craftcms/cms"' composer.lock 2>/dev/null | grep '"version"' | grep -o '[0-9]\+\.[0-9]\+\.[0-9]\+' | head -1 || echo "")

# Create commit message with Craft version if updated
COMMIT_MESSAGE="Update: Composer dependencies"
if [ -n "$CRAFT_VERSION_BEFORE" ] && [ -n "$CRAFT_VERSION_AFTER" ] && [ "$CRAFT_VERSION_BEFORE" != "$CRAFT_VERSION_AFTER" ]; then
    COMMIT_MESSAGE="$COMMIT_MESSAGE - updates craft to $CRAFT_VERSION_AFTER"
    info "Craft CMS updated from $CRAFT_VERSION_BEFORE to $CRAFT_VERSION_AFTER"
fi

git add composer.lock
git commit -m "$COMMIT_MESSAGE" || true
success "✓ Composer dependencies updated"

# Step 7: Craft migrations
info "Running Craft migrations..."
$CRAFT_CMD up || pause_on_error "Craft migrations failed" $EXIT_MIGRATION_FAILED

# Optional: NPM build
if [ "$RUN_NPM_BUILD" = "true" ]; then
    info "Running npm build..."
    $NPM_BUILD_COMMAND || pause_on_error "NPM build failed"
    success "✓ NPM build complete"
fi

# Commit any remaining changes
info "Committing remaining changes..."
git add -A
git commit -m "Update: Post-migration changes" || true

# Step 8: Health check
info "Running health check..."

# Get DDEV primary URL (handle both --json and --json-output flags for different DDEV versions)
SITE_URL=$(ddev describe --json-output 2>/dev/null | jq -r '.raw.primary_url' 2>/dev/null || ddev describe --json 2>/dev/null | jq -r '.raw.primary_url' 2>/dev/null || echo "")

if [ -n "$SITE_URL" ]; then
    HTTP_STATUS=$(curl -sI "${SITE_URL}/actions/app/health-check" 2>/dev/null | head -1 | awk '{print $2}')

    if [ "$HTTP_STATUS" = "200" ]; then
        success "Health check passed (HTTP 200)"
    else
        if is_agent_mode; then
            echo -e "${RED}[ERROR]${NC} Health check failed (HTTP $HTTP_STATUS)" >&2
            echo -e "${RED}[ERROR]${NC} Check storage/logs/web.log for details" >&2
            exit $EXIT_HEALTH_CHECK_FAILED
        else
            warning "Health check returned HTTP $HTTP_STATUS"
            warning "Please verify the site manually before deploying"
        fi
    fi
else
    warning "Could not determine DDEV site URL for health check"
fi

# Verification prompt
echo ""
echo -e "${GREEN}=========================================${NC}"
echo -e "${GREEN}Update steps completed!${NC}"
echo -e "${GREEN}=========================================${NC}"
echo ""

# In agent mode, just report success and exit
# The /update-craft skill handles git merge and deployment
if is_agent_mode; then
    info "Agent mode: Update steps completed successfully"
    info "Current branch: $UPDATE_BRANCH"
    info "Craft CMS: $CRAFT_VERSION_BEFORE → $CRAFT_VERSION_AFTER"

    # Output JSON summary for agent consumption
    echo ""
    echo "AGENT_SUMMARY_JSON:{"
    echo "  \"status\": \"success\","
    echo "  \"update_branch\": \"$UPDATE_BRANCH\","
    echo "  \"production_branch\": \"$PRODUCTION_BRANCH\","
    echo "  \"craft_before\": \"$CRAFT_VERSION_BEFORE\","
    echo "  \"craft_after\": \"$CRAFT_VERSION_AFTER\","
    echo "  \"generate_email\": true"
    echo "}"

    exit $EXIT_SUCCESS
fi

echo -e "${YELLOW}Please check your local DDEV site to verify the updates were successful.${NC}"
echo -e "${YELLOW}Current branch: $UPDATE_BRANCH${NC}"
echo ""
echo "What would you like to do?"
echo "1) Start over (delete branch and restart)"
echo "2) Merge to $PRODUCTION_BRANCH and deploy"
echo "3) Merge to $PRODUCTION_BRANCH without deploying"
echo "4) Exit (stay on update branch)"
echo ""
read -p "Enter your choice (1-4): " choice

case $choice in
    1)
        info "Starting over..."
        git checkout "$PRODUCTION_BRANCH"
        git branch -D "$UPDATE_BRANCH"
        exec "$0"  # Restart script
        ;;
    2)
        info "Merging to $PRODUCTION_BRANCH and deploying..."
        git checkout "$PRODUCTION_BRANCH"
        git merge "$UPDATE_BRANCH" --no-ff -m "Merge $UPDATE_BRANCH"
        git branch -d "$UPDATE_BRANCH"

        # Push to git
        info "Pushing changes to git..."
        git push origin "$PRODUCTION_BRANCH" || pause_on_error "Git push failed" $EXIT_GIT_FAILED
        success "✓ Changes pushed to git"

        # Deploy
        info "Deploying to production..."
        "$SCRIPT_DIR/scripts/deploy.sh" || pause_on_error "Deployment failed"
        success "✓ Deployed to production"

        # Prompt for update summary email
        echo ""
        read -p "Would you like to generate an update summary email for the client? [Y/n] " email_choice
        if [[ ! "$email_choice" =~ ^[Nn]$ ]]; then
            echo ""
            echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
            echo -e "${BLUE}Run the following command to generate the update summary email:${NC}"
            echo ""
            echo -e "  ${GREEN}/update-summary-email${NC}"
            echo ""
            echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        fi
        ;;
    3)
        info "Merging to $PRODUCTION_BRANCH without deploying..."
        git checkout "$PRODUCTION_BRANCH"
        git merge "$UPDATE_BRANCH" --no-ff -m "Merge $UPDATE_BRANCH"
        git branch -d "$UPDATE_BRANCH"

        # Push to git
        info "Pushing changes to git..."
        git push origin "$PRODUCTION_BRANCH" || pause_on_error "Git push failed" $EXIT_GIT_FAILED
        success "✓ Changes pushed to git"
        info "Skipping deployment. Run '.update/scripts/deploy.sh' manually when ready."

        # Prompt for update summary email
        echo ""
        read -p "Would you like to generate an update summary email for the client? [Y/n] " email_choice
        if [[ ! "$email_choice" =~ ^[Nn]$ ]]; then
            echo ""
            echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
            echo -e "${BLUE}Run the following command to generate the update summary email:${NC}"
            echo ""
            echo -e "  ${GREEN}/update-summary-email${NC}"
            echo ""
            echo -e "${BLUE}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
        fi
        ;;
    4)
        info "Exiting. You are still on branch: $UPDATE_BRANCH"
        info "To resume, manually merge to $PRODUCTION_BRANCH when ready."
        ;;
    *)
        error "Invalid choice"
        ;;
esac

info "========================================="
success "Update process completed!"
info "Log saved to: $LOG_FILE"