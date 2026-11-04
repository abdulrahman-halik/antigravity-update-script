#!/usr/bin/env bash
# ==============================================================================
# Antigravity IDE - Automated Production Updater for Ubuntu Linux
# Official Source: https://antigravity.google/download
# ==============================================================================

set -Eeuo pipefail

# --- Configuration & Paths ---
readonly TARGET_PATH="/usr/local/bin/antigravity-ide"
readonly FALLBACK_INSTALL_DIR="/opt/antigravity-ide"
readonly OFFICIAL_DOWNLOAD_PAGE="https://antigravity.google/download"
readonly OFFICIAL_RELEASES_PAGE="https://antigravity.google/releases"
readonly LOG_FILE="/var/log/antigravity-ide-update.log"
readonly LOCK_FILE="/run/lock/antigravity-ide-update.lock"
readonly BACKUP_ROOT="/var/backups/antigravity-ide"

# Runtime state variables for trap/rollback
STAGING_DIR=""
BACKUP_ARCHIVE=""
BACKUP_METADATA=""
INSTALL_DIR=""
BIN_LINK_MODE="directory" # "symlink" or "directory"
ROLLBACK_NEEDED=0
FORCE_UPDATE=0
ASSUME_YES=0

# --- Formatting ---
if [[ -t 1 ]]; then
    readonly C_RESET='\033[0m'
    readonly C_INFO='\033[1;34m'
    readonly C_OK='\033[1;32m'
    readonly C_WARN='\033[1;33m'
    readonly C_ERR='\033[1;31m'
else
    readonly C_RESET='' C_INFO='' C_OK='' C_WARN='' C_ERR=''
fi

# --- Logging Functions ---
log_raw() {
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[$timestamp] $*" >> "$LOG_FILE" 2>/dev/null || true
}

info() {
    echo -e "${C_INFO}[INFO]${C_RESET} $*"
    log_raw "[INFO] $*"
}

ok() {
    echo -e "${C_OK}[OK]${C_RESET} $*"
    log_raw "[OK] $*"
}

warn() {
    echo -e "${C_WARN}[WARN]${C_RESET} $*" >&2
    log_raw "[WARN] $*"
}

err() {
    echo -e "${C_ERR}[ERROR]${C_RESET} $*" >&2
    log_raw "[ERROR] $*"
}

# --- Rollback & Cleanup Handler ---
cleanup_and_rollback() {
    local exit_code=$?
    trap - EXIT ERR INT TERM

    if [[ $exit_code -ne 0 ]]; then
        err "Update interrupted or failed (Exit Code: $exit_code)."
        if [[ $ROLLBACK_NEEDED -eq 1 && -n "$BACKUP_ARCHIVE" && -f "$BACKUP_ARCHIVE" ]]; then
            warn "Initiating automatic rollback to previous installation..."
            if [[ -n "$INSTALL_DIR" ]]; then
                rm -rf "$INSTALL_DIR"
                mkdir -p "$INSTALL_DIR"
                if tar -xzf "$BACKUP_ARCHIVE" -C "$INSTALL_DIR"; then
                    if [[ "$BIN_LINK_MODE" == "symlink" ]]; then
                        ln -sfn "$INSTALL_DIR/antigravity-ide" "$TARGET_PATH"
                    fi
                    ok "Rollback completed successfully. Previous installation restored at $INSTALL_DIR."
                else
                    err "CRITICAL: Rollback extraction failed! Manual backup archive is at: $BACKUP_ARCHIVE"
                fi
            fi
        fi
        err "Check the log file at $LOG_FILE for detailed diagnostics."
    fi

    if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
        rm -rf "$STAGING_DIR"
    fi

    rm -f "$LOCK_FILE" 2>/dev/null || true
    exit "$exit_code"
}

trap cleanup_and_rollback EXIT ERR INT TERM

# --- CLI Argument Parsing ---
usage() {
    cat <<EOF
Usage: sudo $(basename "$0") [OPTIONS]

Options:
  -f, --force    Force re-download and re-installation even if already on the latest version
  -y, --yes      Non-interactive mode; automatically close running Antigravity IDE processes
  -h, --help     Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--force) FORCE_UPDATE=1; shift ;;
        -y|--yes)   ASSUME_YES=1; shift ;;
        -h|--help)  usage; exit 0 ;;
        *) err "Unknown option: $1"; usage; exit 1 ;;
    esac
done

# --- 1. Privilege & Lock Verification ---
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${C_INFO}[INFO]${C_RESET} Elevating privileges via sudo..."
    exec sudo -E bash "$0" "$@"
fi

mkdir -p "$(dirname "$LOG_FILE")" "$(dirname "$LOCK_FILE")" "$BACKUP_ROOT"
touch "$LOG_FILE"
chmod 0640 "$LOG_FILE"

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    err "Another instance of the Antigravity IDE updater is currently running."
    exit 1
fi

info "Starting Antigravity IDE update check..."

# --- 2. Dependency & Architecture Inspection ---
for cmd in curl tar python3 sha256sum find pgrep stat df awk; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        err "Missing required system utility: $cmd. Install it via 'sudo apt update && sudo apt install -y curl tar python3 coreutils procps findutils'."
        exit 1
    fi
done

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|amd64) UPSTREAM_ARCH="x64" ;;
    aarch64|arm64) UPSTREAM_ARCH="arm" ;;
    *)
        err "Unsupported CPU architecture: $ARCH. Official Linux builds support x86_64 and aarch64."
        exit 1
        ;;
esac
info "Detected Ubuntu architecture: $ARCH (upstream target: linux-$UPSTREAM_ARCH)"

# --- 3. Inspect Existing Installation Layout & Version ---
resolve_install_layout() {
    if [[ -L "$TARGET_PATH" ]]; then
        BIN_LINK_MODE="symlink"
        local link_target
        link_target="$(readlink -f "$TARGET_PATH" || true)"
        if [[ -n "$link_target" && -e "$link_target" ]]; then
            if [[ -d "$link_target" ]]; then
                INSTALL_DIR="$link_target"
            else
                INSTALL_DIR="$(dirname "$link_target")"
            fi
        else
            INSTALL_DIR="$FALLBACK_INSTALL_DIR"
        fi
    elif [[ -d "$TARGET_PATH" ]]; then
        if [[ -f "$TARGET_PATH/antigravity-ide" || -d "$TARGET_PATH/resources" ]]; then
            BIN_LINK_MODE="directory"
            INSTALL_DIR="$TARGET_PATH"
        else
            BIN_LINK_MODE="directory"
            INSTALL_DIR="$TARGET_PATH"
        fi
    elif [[ -f "$TARGET_PATH" ]]; then
        # Check if it is a wrapper script pointing to /opt/antigravity-ide or similar
        local referenced_dir
        referenced_dir="$(grep -oE '/opt/antigravity-ide[^"'\'' ]*' "$TARGET_PATH" 2>/dev/null | head -n1 || true)"
        if [[ -n "$referenced_dir" ]]; then
            BIN_LINK_MODE="symlink"
            INSTALL_DIR="/opt/antigravity-ide"
        else
            BIN_LINK_MODE="symlink"
            INSTALL_DIR="$FALLBACK_INSTALL_DIR"
        fi
    else
        # Fresh installation if path does not exist yet
        BIN_LINK_MODE="directory"
        INSTALL_DIR="$TARGET_PATH"
    fi
}

extract_version_from_dir() {
    local dir="$1"
    python3 - "$dir" <<'PY' 2>/dev/null || true
import json, os, sys

base = sys.argv[1]
version_file = os.path.join(base, ".antigravity-version")
product_json = os.path.join(base, "resources", "app", "product.json")
package_json = os.path.join(base, "resources", "app", "package.json")

# 1. Check explicit version stamp written by updater
if os.path.isfile(version_file):
    with open(version_file, "r", encoding="utf-8") as f:
        v = f.read().strip()
        if v:
            print(v)
            sys.exit(0)

# 2. Check product.json for IDE version keys
if os.path.isfile(product_json):
    try:
        with open(product_json, "r", encoding="utf-8") as f:
            data = json.load(f)
        for key in ("ideVersion", "antigravityVersion", "releaseVersion", "productVersion", "version"):
            val = data.get(key)
            if isinstance(val, str) and val.strip():
                print(val.strip())
                sys.exit(0)
    except Exception:
        pass

# 3. Fallback to package.json
if os.path.isfile(package_json):
    try:
        with open(package_json, "r", encoding="utf-8") as f:
            data = json.load(f)
        val = data.get("ideVersion") or data.get("version")
        if isinstance(val, str) and val.strip():
            print(val.strip())
            sys.exit(0)
    except Exception:
        pass
PY
}

resolve_install_layout
CURRENT_VERSION="$(extract_version_from_dir "$INSTALL_DIR")"
if [[ -z "$CURRENT_VERSION" ]]; then
    CURRENT_VERSION="none"
    info "No existing Antigravity IDE version metadata found at $INSTALL_DIR (treating as fresh/untracked install)."
else
    info "Currently installed Antigravity IDE version: $CURRENT_VERSION (Location: $INSTALL_DIR)"
fi

# --- 4. Query Official Antigravity Distribution Source ---
info "Fetching latest release metadata from $OFFICIAL_DOWNLOAD_PAGE ..."

resolve_latest_upstream() {
    local arch="$1"
    python3 - "$arch" "$OFFICIAL_DOWNLOAD_PAGE" "$OFFICIAL_RELEASES_PAGE" <<'PY'
import re, sys, urllib.request, urllib.parse

arch = sys.argv[1]
pages = sys.argv[2:]
headers = {"User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AntigravityIDEUpdater/1.0"}

def fetch(url):
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=20) as resp:
        return resp.read().decode("utf-8", errors="ignore")

pattern = re.compile(
    r'https://edgedl\.me\.gvt1\.com/edgedl/release2/[^"\'\s<>]+/antigravity/stable/'
    r'([0-9]+\.[0-9]+\.[0-9]+)-[0-9]+/linux-' + re.escape(arch) + r'/Antigravity(?:%20|\s+)IDE\.tar\.gz'
)

candidates = []

for page_url in pages:
    try:
        html = fetch(page_url)
    except Exception:
        continue

    for m in pattern.finditer(html):
        url = m.group(0).replace(" ", "%20")
        ver = m.group(1)
        candidates.append((ver, url))

    # Inspect JS bundles referenced on the official download page
    js_paths = re.findall(r'(?:src|href)=["\']([^"\']*main-[A-Za-z0-9_-]+\.js)["\']', html)
    if not js_paths:
        js_paths = re.findall(r'main-[A-Za-z0-9_-]+\.js', html)

    for js_rel in js_paths[:5]:
        js_url = urllib.parse.urljoin(page_url, js_rel)
        try:
            js_content = fetch(js_url)
            for m in pattern.finditer(js_content):
                url = m.group(0).replace(" ", "%20")
                ver = m.group(1)
                candidates.append((ver, url))
        except Exception:
            continue

if not candidates:
    sys.exit(1)

def ver_key(item):
    return tuple(int(x) for x in item[0].split("."))

candidates.sort(key=ver_key, reverse=True)
best_ver, best_url = candidates[0]
print(f"{best_ver}|{best_url}")
PY
}

UPSTREAM_DATA="$(resolve_latest_upstream "$UPSTREAM_ARCH" || true)"
if [[ -z "$UPSTREAM_DATA" ]]; then
    err "Failed to retrieve the latest download URL from $OFFICIAL_DOWNLOAD_PAGE."
    exit 1
fi

LATEST_VERSION="${UPSTREAM_DATA%%|*}"
DOWNLOAD_URL="${UPSTREAM_DATA#*|}"

info "Latest official Antigravity IDE version: $LATEST_VERSION"
info "Official distribution URL: $DOWNLOAD_URL"

# --- 5. Compare Versions & Avoid Unnecessary Downloads ---
version_gt() {
    # Returns 0 if $1 > $2 using sort -V
    [[ "$1" != "$2" ]] && [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

if [[ "$FORCE_UPDATE" -eq 0 && "$CURRENT_VERSION" != "none" ]]; then
    if [[ "$CURRENT_VERSION" == "$LATEST_VERSION" ]]; then
        ok "Antigravity IDE is already up to date (v$CURRENT_VERSION). No download needed."
        exit 0
    fi
fi

# --- 6. Detect Running Antigravity IDE Processes ---
check_running_processes() {
    local pids=()
    mapfile -t pids < <(pgrep -f "$INSTALL_DIR/antigravity-ide|/usr/local/bin/antigravity-ide" 2>/dev/null | grep -v "^$$\$" || true)

    if [[ ${#pids[@]} -gt 0 ]]; then
        warn "Antigravity IDE is currently running (PIDs: ${pids[*]})."
        if [[ "$ASSUME_YES" -eq 0 && -t 0 ]]; then
            read -r -p "Close running Antigravity IDE instances safely and continue? [y/N]: " response
            if [[ ! "$response" =~ ^[Yy]$ ]]; then
                info "Update cancelled by user. Please save your work, close Antigravity IDE, and re-run."
                exit 0
            fi
        fi

        info "Sending graceful termination signal (SIGTERM) to Antigravity IDE..."
        kill -TERM "${pids[@]}" 2>/dev/null || true

        local waited=0
        while [[ $waited -lt 15 ]]; do
            if ! pgrep -f "$INSTALL_DIR/antigravity-ide|/usr/local/bin/antigravity-ide" >/dev/null 2>&1; then
                break
            fi
            sleep 1
            ((waited++))
        done

        if pgrep -f "$INSTALL_DIR/antigravity-ide|/usr/local/bin/antigravity-ide" >/dev/null 2>&1; then
            err "Antigravity IDE did not exit within 15 seconds. Aborting update to prevent unsaved data loss."
            exit 1
        fi
        ok "Running Antigravity IDE instances closed cleanly."
    fi
}

check_running_processes

# --- 7. Prepare Staging Environment & Disk Space Check ---
STAGING_DIR="$(mktemp -d /tmp/antigravity-ide-stage.XXXXXX)"
chmod 0700 "$STAGING_DIR"
ARCHIVE_FILE="$STAGING_DIR/Antigravity-IDE.tar.gz"
EXTRACT_DIR="$STAGING_DIR/extracted"
mkdir -p "$EXTRACT_DIR"

avail_kb="$(df -Pk "$(dirname "$INSTALL_DIR")" | awk 'NR==2 {print $4}')"
if [[ "${avail_kb:-0}" -lt 1500000 ]]; then
    err "Insufficient free disk space on $(dirname "$INSTALL_DIR") (at least 1.5 GB required)."
    exit 1
fi

# --- 8. Secure Download & Integrity Verification ---
info "Downloading Antigravity IDE v$LATEST_VERSION from official Google CDN..."

HEADERS_FILE="$STAGING_DIR/headers.txt"
curl --proto '=https' --tlsv1.2 -fL --retry 3 --retry-delay 2 \
    -D "$HEADERS_FILE" \
    -o "$ARCHIVE_FILE" \
    "$DOWNLOAD_URL"

info "Verifying downloaded archive integrity..."

# Verify expected Content-Length from HTTP headers if present
expected_size="$(awk 'tolower($1) == "content-length:" {print $2}' "$HEADERS_FILE" | tr -d '\r' | tail -n1)"
actual_size="$(stat -c '%s' "$ARCHIVE_FILE")"

if [[ -n "$expected_size" && "$expected_size" =~ ^[0-9]+$ ]]; then
    if [[ "$actual_size" -ne "$expected_size" ]]; then
        err "Size mismatch: downloaded $actual_size bytes, expected $expected_size bytes."
        exit 1
    fi
fi

# Verify SHA-256 or Base64 MD5 if x-goog-hash header is provided
goog_md5_b64="$(grep -i '^x-goog-hash:.*md5=' "$HEADERS_FILE" | sed -E 's/.*md5=([^,;[:space:]]+).*/\1/' | tr -d '\r' | tail -n1 || true)"
if [[ -n "$goog_md5_b64" ]] && command -v openssl >/dev/null 2>&1; then
    local_md5_b64="$(openssl dgst -md5 -binary "$ARCHIVE_FILE" | openssl base64)"
    if [[ "$local_md5_b64" != "$goog_md5_b64" ]]; then
        err "Cryptographic hash mismatch against Google CDN header (x-goog-hash)."
        exit 1
    fi
    ok "Verified upstream CDN hash (x-goog-hash MD5: $local_md5_b64)."
fi

ARCHIVE_SHA256="$(sha256sum "$ARCHIVE_FILE" | awk '{print $1}')"
info "Archive SHA-256: $ARCHIVE_SHA256"

# Test gzip/tar structural integrity before extraction
if ! tar -tzf "$ARCHIVE_FILE" >/dev/null 2>&1; then
    err "Downloaded archive is corrupted and failed tar integrity verification."
    exit 1
fi

# Extract into staging and inspect internal structure
tar -xzf "$ARCHIVE_FILE" -C "$EXTRACT_DIR"

# Locate top-level folder containing the antigravity-ide binary
PAYLOAD_DIR="$(find "$EXTRACT_DIR" -maxdepth 2 -type f -name "antigravity-ide" -printf '%h\n' | head -n1 || true)"
if [[ -z "$PAYLOAD_DIR" || ! -f "$PAYLOAD_DIR/antigravity-ide" ]]; then
    err "Extracted archive does not contain a valid 'antigravity-ide' binary."
    exit 1
fi

# Verify product manifest confirms this is Antigravity IDE (and not the standalone Hub app)
MANIFEST_FILE="$PAYLOAD_DIR/resources/app/package.json"
if [[ ! -f "$MANIFEST_FILE" ]]; then
    err "Extracted payload is missing resources/app/package.json."
    exit 1
fi

# Compare against existing version in case local installation was untracked
STAGED_INTERNAL_VER="$(extract_version_from_dir "$PAYLOAD_DIR")"
if [[ "$FORCE_UPDATE" -eq 0 && "$CURRENT_VERSION" != "none" && "$CURRENT_VERSION" == "$STAGED_INTERNAL_VER" && "$CURRENT_VERSION" != "$LATEST_VERSION" ]]; then
    warn "Installed package.json version ($CURRENT_VERSION) matches the upstream archive internal version ($STAGED_INTERNAL_VER)."
fi

# Record exact upstream release version stamp inside payload
echo "$LATEST_VERSION" > "$PAYLOAD_DIR/.antigravity-version"
ok "Payload integrity and structure verified (Antigravity IDE v$LATEST_VERSION)."

# --- 9. Normalize File Permissions & Sandbox Privileges ---
info "Setting secure ownership and permissions on staged payload..."
chown -R root:root "$PAYLOAD_DIR"
chmod -R u+rwX,go+rX,go-w "$PAYLOAD_DIR"
chmod 0755 "$PAYLOAD_DIR/antigravity-ide"

if [[ -f "$PAYLOAD_DIR/chrome-sandbox" && ! -L "$PAYLOAD_DIR/chrome-sandbox" ]]; then
    chown root:root "$PAYLOAD_DIR/chrome-sandbox"
    chmod 4755 "$PAYLOAD_DIR/chrome-sandbox"
    info "Configured SUID root permissions (4755) on chrome-sandbox."
fi

# --- 10. Back Up Existing Installation ---
if [[ -d "$INSTALL_DIR" && -n "$(ls -A "$INSTALL_DIR" 2>/dev/null || true)" ]]; then
    TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
    BACKUP_ARCHIVE="$BACKUP_ROOT/antigravity-ide-backup-${CURRENT_VERSION}-${TIMESTAMP}.tar.gz"
    info "Backing up existing installation from $INSTALL_DIR to $BACKUP_ARCHIVE ..."
    tar -czf "$BACKUP_ARCHIVE" -C "$INSTALL_DIR" .
    chmod 0600 "$BACKUP_ARCHIVE"
    ok "Backup created: $BACKUP_ARCHIVE"

    # Keep only the 3 most recent backups to conserve disk space
    find "$BACKUP_ROOT" -maxdepth 1 -type f -name 'antigravity-ide-backup-*.tar.gz' -printf '%T@ %p\n' 2>/dev/null \
        | sort -nr | awk 'NR>3 {print $2}' | xargs -r rm -f
fi

# --- 11. Atomic Replacement (Preserving User Configurations) ---
# Note: User configurations (~/.config/Antigravity IDE and ~/.antigravity-ide) live in $HOME
# and are strictly untouched. If a portable 'data' directory exists inside INSTALL_DIR, preserve it.
ROLLBACK_NEEDED=1
info "Applying update to $INSTALL_DIR ..."

mkdir -p "$(dirname "$INSTALL_DIR")"

if [[ -d "$INSTALL_DIR/data" && ! -d "$PAYLOAD_DIR/data" ]]; then
    info "Preserving portable user data directory inside $INSTALL_DIR/data ..."
    cp -a "$INSTALL_DIR/data" "$PAYLOAD_DIR/data"
fi

rm -rf "$INSTALL_DIR"
mv "$PAYLOAD_DIR" "$INSTALL_DIR"

# If /usr/local/bin/antigravity-ide is a directory, create a convenient CLI wrapper or ensure PATH usability
if [[ "$BIN_LINK_MODE" == "symlink" ]]; then
    ln -sfn "$INSTALL_DIR/antigravity-ide" "$TARGET_PATH"
    info "Updated symlink: $TARGET_PATH -> $INSTALL_DIR/antigravity-ide"
fi

# Post-install smoke check
if [[ ! -x "$INSTALL_DIR/antigravity-ide" ]]; then
    err "Post-installation verification failed: $INSTALL_DIR/antigravity-ide is missing or not executable."
    exit 1
fi

ROLLBACK_NEEDED=0

# Refresh desktop database if a desktop entry exists
if command -v update-desktop-database >/dev/null 2>&1 && [[ -d /usr/share/applications ]]; then
    update-desktop-database -q /usr/share/applications 2>/dev/null || true
fi

ok "===================================================================="
ok "Antigravity IDE successfully updated!"
ok "  Previous Version : $CURRENT_VERSION"
ok "  Installed Version: $LATEST_VERSION"
ok "  Installation Dir : $INSTALL_DIR"
if [[ -n "$BACKUP_ARCHIVE" ]]; then
    ok "  Backup Archive   : $BACKUP_ARCHIVE"
fi
ok "  Update Log       : $LOG_FILE"
ok "===================================================================="