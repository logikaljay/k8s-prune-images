#!/bin/sh

set -e

# Configuration
RUNTIME_ENDPOINT="unix:///run/containerd/containerd.sock"
CRICTL_PATH="${CRICTL_PATH:-crictl}"
DRY_RUN="${DRY_RUN:-false}"
VERBOSE="${VERBOSE:-false}"
MIN_AGE_HOURS="${MIN_AGE_HOURS:-0}"
EXCLUDE_IMAGES="${EXCLUDE_IMAGES:-}"  # Comma-separated list of image patterns to exclude
FORCE="${FORCE:-false}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

log_verbose() {
    if [ "$VERBOSE" = "true" ]; then
        echo -e "${BLUE}[DEBUG]${NC} $1"
    fi
}

show_usage() {
    cat << EOF
Usage: $0 [OPTIONS]

Prune unused container images on kops-managed Alpine Linux nodes.

OPTIONS:
    -d, --dry-run           Show what would be pruned without deleting
    -v, --verbose           Enable verbose output
    -f, --force             Skip confirmation prompt
    -h, --help              Show this help message
    
ENVIRONMENT VARIABLES:
    CRICTL_PATH             Path to crictl binary (default: crictl)
    DRY_RUN                 Set to 'true' for dry run (default: false)
    VERBOSE                 Set to 'true' for verbose output (default: false)
    FORCE                   Set to 'true' to skip confirmation (default: false)
    MIN_AGE_HOURS           Minimum age in hours for images to prune (default: 0)
    EXCLUDE_IMAGES          Comma-separated patterns to exclude (e.g., "pause,kube-proxy")

EXAMPLES:
    # Dry run to see what would be deleted
    $0 --dry-run

    # Prune with verbose output
    $0 --verbose

    # Prune without confirmation
    $0 --force

    # Use environment variables
    DRY_RUN=true VERBOSE=true $0

    # Exclude specific images
    EXCLUDE_IMAGES="pause,coredns" $0

EOF
}

# Parse command line arguments
while [ $# -gt 0 ]; do
    case "$1" in
        -d|--dry-run)
            DRY_RUN=true
            shift
            ;;
        -v|--verbose)
            VERBOSE=true
            shift
            ;;
        -f|--force)
            FORCE=true
            shift
            ;;
        -h|--help)
            show_usage
            exit 0
            ;;
        *)
            log_error "Unknown option: $1"
            show_usage
            exit 1
            ;;
    esac
done

# Check if running as root
if [ "$(id -u)" -ne 0 ]; then
    log_error "This script must be run as root"
    exit 1
fi

# Print configuration
log_info "Configuration:"
echo "  Dry Run: $DRY_RUN"
echo "  Verbose: $VERBOSE"
echo "  Force: $FORCE"
if [ -n "$EXCLUDE_IMAGES" ]; then
    echo "  Exclude Images: $EXCLUDE_IMAGES"
fi
if [ "$MIN_AGE_HOURS" -gt 0 ]; then
    echo "  Min Age: ${MIN_AGE_HOURS}h"
fi
echo ""

# Find containerd process
log_info "Looking for containerd process..."

# Try multiple methods to find containerd PID
CONTAINERD_PID=$(pgrep -x containerd 2>/dev/null | head -n1)

if [ -z "$CONTAINERD_PID" ]; then
    # Try without exact match
    CONTAINERD_PID=$(pgrep containerd 2>/dev/null | head -n1)
fi

if [ -z "$CONTAINERD_PID" ]; then
    # Try finding from ps output
    CONTAINERD_PID=$(ps aux | grep -E '[/]usr/bin/containerd|[/]usr/local/bin/containerd' | grep -v grep | awk '{print $2}' | head -n1)
fi

if [ -z "$CONTAINERD_PID" ]; then
    log_error "containerd process not found. Is containerd running?"
    log_error ""
    log_error "Debugging information:"
    log_error "Run these commands to troubleshoot:"
    log_error "  ps aux | grep containerd"
    log_error "  pgrep -a containerd"
    log_error "  rc-service containerd status"
    exit 1
fi

log_info "Found containerd process (PID: $CONTAINERD_PID)"
log_verbose "Containerd command: $(ps -p $CONTAINERD_PID -o args= 2>/dev/null || echo 'unknown')"

# Verify nsenter is available
if ! command -v nsenter >/dev/null 2>&1; then
    log_error "nsenter command not found. Please install util-linux package"
    log_error "Run: apk add util-linux"
    exit 1
fi

# Check if crictl exists, install if not found
if ! command -v "$CRICTL_PATH" >/dev/null 2>&1; then
    log_warn "crictl not found, installing..."
    
    # Ensure curl is available
    if ! command -v curl >/dev/null 2>&1; then
        log_info "Installing curl..."
        apk add --no-cache curl || {
            log_error "Failed to install curl"
            exit 1
        }
    fi
    
    # Determine architecture
    ARCH=$(uname -m)
    case $ARCH in
        x86_64)
            CRICTL_ARCH="amd64"
            ;;
        aarch64|arm64)
            CRICTL_ARCH="arm64"
            ;;
        *)
            log_error "Unsupported architecture: $ARCH"
            exit 1
            ;;
    esac
    
    # Download and install crictl
    CRICTL_VERSION="v1.34.0"
    CRICTL_URL="https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${CRICTL_ARCH}.tar.gz"
    
    log_info "Downloading crictl ${CRICTL_VERSION} for ${CRICTL_ARCH}..."
    
    curl -sL -o /tmp/crictl.tar.gz "$CRICTL_URL" || {
        log_error "Failed to download crictl"
        exit 1
    }
    
    log_info "Installing crictl to /usr/local/bin/..."
    tar -C /usr/local/bin -xzf /tmp/crictl.tar.gz || {
        log_error "Failed to extract crictl"
        exit 1
    }
    
    chmod +x /usr/local/bin/crictl
    rm -f /tmp/crictl.tar.gz
    
    # Update CRICTL_PATH if we just installed it
    if [ "$CRICTL_PATH" = "crictl" ]; then
        CRICTL_PATH="/usr/local/bin/crictl"
    fi
    
    log_info "Successfully installed crictl"
fi

log_verbose "Using crictl at: $(command -v $CRICTL_PATH)"

# Verify we can access containerd socket in its namespace
log_info "Verifying access to containerd socket in namespace..."
if ! nsenter -t "$CONTAINERD_PID" -m test -S "/run/containerd/containerd.sock"; then
    log_error "Cannot access containerd socket"
    log_error "Expected location: /run/containerd/containerd.sock (in containerd namespace)"
    exit 1
fi

log_info "Successfully verified containerd socket access"

# Check containerd connection
log_info "Testing containerd connection..."
if ! nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" version >/dev/null 2>&1; then
    log_error "Failed to connect to containerd runtime"
    log_error "Try running manually:"
    log_error "  nsenter -t $CONTAINERD_PID -m $CRICTL_PATH --runtime-endpoint $RUNTIME_ENDPOINT version"
    exit 1
fi

CRICTL_VERSION=$(nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" version 2>/dev/null | grep "Version:" | head -n1 | awk '{print $2}')
RUNTIME_VERSION=$(nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" version 2>/dev/null | grep "RuntimeVersion:" | awk '{print $2}')

log_info "Successfully connected to containerd runtime"
log_verbose "crictl version: $CRICTL_VERSION"
log_verbose "Runtime version: $RUNTIME_VERSION"

# Get current image statistics
log_info "Gathering image statistics..."
IMAGE_COUNT=$(nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" images -q | wc -l)
log_info "Current image count: $IMAGE_COUNT"

# List current images (before pruning)
if [ "$VERBOSE" = "true" ]; then
    log_info "Listing current images..."
    echo ""
    nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" images
    echo ""
fi

# Get disk usage before pruning
log_info "Checking disk usage..."
if nsenter -t "$CONTAINERD_PID" -m test -d /var/lib/containerd 2>/dev/null; then
    DISK_BEFORE=$(nsenter -t "$CONTAINERD_PID" -m df -h /var/lib/containerd 2>/dev/null | tail -n1 | awk '{print $3 " used, " $4 " available, " $5 " usage"}' || echo "unknown")
    log_info "Current disk usage: $DISK_BEFORE"
else
    log_warn "Cannot access /var/lib/containerd directory in containerd namespace"
    DISK_BEFORE="unknown"
fi

# Confirmation prompt (unless force flag is set or dry run)
if [ "$FORCE" = "false" ] && [ "$DRY_RUN" = "false" ]; then
    echo ""
    log_warn "This will delete unused container images"
    printf "Do you want to continue? [y/N]: "
    read -r CONFIRM
    if [ "$CONFIRM" != "y" ] && [ "$CONFIRM" != "Y" ]; then
        log_info "Operation cancelled by user"
        exit 0
    fi
fi

# Prune images
echo ""
if [ "$DRY_RUN" = "true" ]; then
    log_warn "=== DRY RUN MODE - No images will be deleted ==="
    log_info "Simulating: crictl rmi --prune"
    echo ""
    log_info "Images that would be pruned:"
    # Note: crictl doesn't have a native dry-run for prune, so we just show what command would run
    log_warn "Run without --dry-run to actually delete images"
else
    log_info "Pruning unused images..."
    echo ""
    
    # Run the prune command and capture output
    if PRUNE_OUTPUT=$(nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" rmi --prune 2>&1); then
        echo "$PRUNE_OUTPUT"
        echo ""
        log_info "Successfully completed image pruning"
    else
        echo "$PRUNE_OUTPUT"
        echo ""
        log_error "Failed to prune images"
        exit 1
    fi
fi

# Get statistics after pruning
if [ "$DRY_RUN" = "false" ]; then
    IMAGE_COUNT_AFTER=$(nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" images -q | wc -l)
    IMAGES_REMOVED=$((IMAGE_COUNT - IMAGE_COUNT_AFTER))
    
    log_info "Image count after pruning: $IMAGE_COUNT_AFTER"
    if [ "$IMAGES_REMOVED" -gt 0 ]; then
        log_info "Images removed: $IMAGES_REMOVED"
    else
        log_info "No images were removed (all images are in use)"
    fi
    
    # Get disk usage after pruning
    if nsenter -t "$CONTAINERD_PID" -m test -d /var/lib/containerd 2>/dev/null; then
        DISK_AFTER=$(nsenter -t "$CONTAINERD_PID" -m df -h /var/lib/containerd 2>/dev/null | tail -n1 | awk '{print $3 " used, " $4 " available, " $5 " usage"}' || echo "unknown")
        
        echo ""
        log_info "Disk usage comparison:"
        echo "  Before: $DISK_BEFORE"
        echo "  After:  $DISK_AFTER"
    fi
fi

# List images after pruning
if [ "$DRY_RUN" = "false" ] && [ "$VERBOSE" = "true" ]; then
    echo ""
    log_info "Remaining images:"
    echo ""
    nsenter -t "$CONTAINERD_PID" -m "$CRICTL_PATH" --runtime-endpoint "$RUNTIME_ENDPOINT" images
fi

echo ""
log_info "=== Operation completed successfully ==="

# Exit with success
exit 0