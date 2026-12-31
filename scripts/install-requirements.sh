#!/bin/bash

# =============================================================================
# BREBES-WAF
# First-Time Installation & Deployment Script
#
# File    : scripts/install-requirements.sh
# Version : 1.6.1
# Author  : Brebes CSIRT
#
# Purpose:
#   First-time installation, dependency setup, ModSecurity configuration,
#   OWASP CRS configuration, BREBES-WAF rule deployment, legacy cleanup,
#   version marker tracking (.version), and Nginx activation.
#
# Supported:
#   Ubuntu 26.04 Resolute (primary baseline)
#   Ubuntu 24.04 Noble    (supported compatibility)
#   Ubuntu 22.04 Jammy    (legacy / best-effort)
#
# Compatibility Notes:
#   - BREBES_WAF_HOME is fixed to /opt/Brebes-WAF by standard.
#   - Ubuntu repositories point to archive.ubuntu.com / security.ubuntu.com.
#   - Output is pre-aligned with DefenseOps Wazuh Agent (v4.14.10 / v1.8.26):
#       * Dedicated JSON access log with escape=json & integration="brebes-waf"
#       * ModSecurity Concurrent audit log with Parts ABCDEFHIJZ (includes Z)
#       * Separate SecDebugLog (plain-text)
#       * Non-destructive conf.d/brebes-waf-reverser-compat.conf
#
# After first installation:
#   ./scripts/deploy.sh
# =============================================================================

set -Eeuo pipefail

# =============================================================================
# Configuration
# =============================================================================

readonly BREBES_WAF_HOME="/opt/Brebes-WAF"
readonly BREBES_WAF_VERSION="1.6.1"
readonly VERSION_FILE="${BREBES_WAF_HOME}/.version"

readonly NGINX_MAIN_CONF="/etc/nginx/nginx.conf"
readonly NGINX_SITES_ENABLED="/etc/nginx/sites-enabled"
readonly NGINX_SITES_AVAILABLE="/etc/nginx/sites-available"
readonly NGINX_SNIPPETS="/etc/nginx/snippets"
readonly NGINX_CONF_D="/etc/nginx/conf.d"
readonly NGINX_MODULES_ENABLED="/etc/nginx/modules-enabled"
readonly NGINX_MODULES_AVAILABLE="/etc/nginx/modules-available"

readonly MODSECURITY_CONF="/etc/nginx/modsecurity.conf"
readonly MODSECURITY_INCLUDE="/etc/nginx/modsecurity_includes.conf"
readonly MODSECURITY_DIR="/etc/nginx/modsecurity"

readonly CRS_LOAD_FILE="${MODSECURITY_DIR}/crs-load.conf"
readonly CRS_REPOSITORY_FILE="${BREBES_WAF_HOME}/nginx/modsecurity/crs-load.conf"
readonly RULES_DIR="${BREBES_WAF_HOME}/rules"

# Ubuntu official repositories
readonly UBUNTU_MAIN_REPOSITORY="http://archive.ubuntu.com/ubuntu"
readonly UBUNTU_SECURITY_REPOSITORY="http://security.ubuntu.com/ubuntu"

# Original configuration backup
readonly ORIGINAL_BACKUP_ROOT="${BREBES_WAF_HOME}/backup/orig"
BACKUP_TIMESTAMP="$(date '+%Y%m%d-%H%M%S')"
readonly BACKUP_TIMESTAMP
readonly CURRENT_BACKUP_DIR="${ORIGINAL_BACKUP_ROOT}/${BACKUP_TIMESTAMP}"

# ModSecurity runtime/logging
readonly MODSECURITY_AUDIT_DIR="/var/log/nginx/modsecurity"
readonly MODSECURITY_AUDIT_STORAGE_DIR="${MODSECURITY_AUDIT_DIR}"
readonly MODSECURITY_DEBUG_LOG="${MODSECURITY_AUDIT_DIR}/debug.log"
readonly MODSECURITY_AUDIT_RETENTION_DAYS="15"
readonly MODSECURITY_AUDIT_RETENTION_MINUTES="$((MODSECURITY_AUDIT_RETENTION_DAYS * 1440))"
readonly MODSECURITY_RETENTION_SCRIPT="/usr/local/sbin/brebes-waf-modsecurity-retention.sh"
readonly MODSECURITY_RETENTION_SERVICE="/etc/systemd/system/brebes-waf-modsecurity-retention.service"
readonly MODSECURITY_RETENTION_TIMER="/etc/systemd/system/brebes-waf-modsecurity-retention.timer"
readonly MODSECURITY_DEBUG_LOGROTATE="/etc/logrotate.d/brebes-waf-modsecurity-debug"

readonly BREBES_WAF_LOG_FORMAT_FILE="${NGINX_CONF_D}/brebes-waf-log-format.conf"
readonly BREBES_WAF_REVERSER_COMPAT_FILE="${NGINX_CONF_D}/brebes-waf-reverser-compat.conf"
readonly BREBES_WAF_ACCESS_LOG="/var/log/nginx/brebes-waf/access.json"

# Packages & modules
readonly MODSECURITY_MODULE_PACKAGE="libnginx-mod-http-modsecurity"
readonly NGINX_NDK_PACKAGE="libnginx-mod-http-ndk"
readonly CRS_PACKAGE="modsecurity-crs"

MODSECURITY_MODULE_PATH="/usr/lib/nginx/modules/ngx_http_modsecurity_module.so"
readonly NDK_MODULE_PATH="/usr/lib/nginx/modules/ndk_http_module.so"
readonly MODSECURITY_MODULE_CONFIG="/etc/nginx/modules-enabled/50-mod-http-modsecurity.conf"
readonly MODSECURITY_MODULE_AVAILABLE="/etc/nginx/modules-available/mod-http-modsecurity.conf"

# Baseline values (single source of truth for generation & validation)
readonly REQUEST_BODY_LIMIT="134217728"
readonly REQUEST_BODY_NO_FILES_LIMIT="131072"
readonly JSON_DEPTH_LIMIT="512"
readonly ARGUMENTS_LIMIT="1000"
readonly PCRE_MATCH_LIMIT="100000"
readonly PCRE_RECURSION_LIMIT="100000"

readonly RESPONSE_BODY_ACCESS="On"
readonly RESPONSE_BODY_MIME_TYPES="text/plain text/html text/xml application/json"
readonly RESPONSE_BODY_LIMIT="1048576"
readonly RESPONSE_BODY_LIMIT_ACTION="ProcessPartial"

readonly AUDIT_ENGINE="RelevantOnly"
readonly AUDIT_RELEVANT_STATUS='^(?:5|4(?!04))'
readonly AUDIT_PARTS="ABCDEFHIJZ"
readonly AUDIT_TYPE="Concurrent"

# Runtime state
BACKUP_COMPLETED=false
UBUNTU_CODENAME=""
INSTALLED_PREV_VERSION="none"

# =============================================================================
# Colors & Logging Helpers
# =============================================================================

readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly NC='\033[0m'

log_info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[ OK ]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }

log_section() {
    echo
    echo "============================================================"
    echo " $*"
    echo "============================================================"
}

die() {
    log_error "$*"
    exit 1
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

package_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

file_backup() {
    local src="$1"
    local relative="$2"
    if [[ -e "$src" ]]; then
        mkdir -p "${CURRENT_BACKUP_DIR}/$(dirname "$relative")"
        cp -a "$src" "${CURRENT_BACKUP_DIR}/${relative}"
        log_ok "Backup: ${src}"
    fi
}

rollback_nginx_conf() {
    if [[ "${BACKUP_COMPLETED}" == "true" && -f "${CURRENT_BACKUP_DIR}/etc/nginx/nginx.conf" ]]; then
        cp -a "${CURRENT_BACKUP_DIR}/etc/nginx/nginx.conf" "${NGINX_MAIN_CONF}"
        log_ok "nginx.conf dipulihkan dari backup."
    fi
}

on_error() {
    local exit_code=$?
    log_error "Deployment berhenti pada line ${BASH_LINENO[0]:-unknown} dengan exit code ${exit_code}."
    if [[ "${BACKUP_COMPLETED}" == "true" ]]; then
        log_warn "Original configuration backup tersedia di:"
        echo "    ${CURRENT_BACKUP_DIR}"
    fi
    exit "${exit_code}"
}

# =============================================================================
# Reusable Validation Helpers
# =============================================================================

nginx_dump_has_directive() {
    local dump="$1"
    local directive="$2"
    local expected="$3"

    awk -v d="${directive}" -v e="${expected}" '
        /^[[:space:]]*#/ { next }
        $1 == d && $2 == e { found = 1 }
        END { exit(found ? 0 : 1) }
    ' <<< "${dump}"
}

nginx_dump_has_modsecurity_module() {
    local dump="$1"
    awk '
        /^[[:space:]]*#/ { next }
        $1 == "load_module" && $0 ~ /ngx_http_modsecurity_module[.]so/ { found = 1 }
        END { exit(found ? 0 : 1) }
    ' <<< "${dump}"
}

ensure_audit_storage_perms() {
    local owner mode
    mkdir -p "${MODSECURITY_AUDIT_STORAGE_DIR}"
    owner="$(stat -c '%U:%G' "${MODSECURITY_AUDIT_STORAGE_DIR}")"
    mode="$(stat -c '%a' "${MODSECURITY_AUDIT_STORAGE_DIR}")"

    if [[ "${owner}" != "www-data:adm" ]]; then
        log_warn "Ownership audit storage salah (${owner}); memperbaiki ke www-data:adm."
        chown www-data:adm "${MODSECURITY_AUDIT_STORAGE_DIR}"
    fi

    if [[ "${mode}" != "750" ]]; then
        log_warn "Mode audit storage salah (${mode}); memperbaiki ke 0750."
        chmod 0750 "${MODSECURITY_AUDIT_STORAGE_DIR}"
    fi

    owner="$(stat -c '%U:%G' "${MODSECURITY_AUDIT_STORAGE_DIR}")"
    mode="$(stat -c '%a' "${MODSECURITY_AUDIT_STORAGE_DIR}")"
    [[ "${owner}" == "www-data:adm" ]] || die "Ownership audit storage tetap salah: ${owner}"
    [[ "${mode}" == "750" ]] || die "Mode audit storage tetap salah: ${mode}"
}

check_exact_directive() {
    local directive="$1"
    local expected="$2"
    if grep -Eq "^[[:space:]]*${directive}[[:space:]]+${expected}([[:space:]]*)$" "${MODSECURITY_CONF}"; then
        log_ok "${directive}: ${expected}"
    else
        die "${directive} tidak sesuai. Expected: ${expected}"
    fi
}

# =============================================================================
# Versioning & Legacy Cleanup Functions
# =============================================================================

detect_brebes_waf_version() {
    log_section "BREBES-WAF Version Detection"

    if [[ -f "${VERSION_FILE}" ]]; then
        INSTALLED_PREV_VERSION="$(grep -E '^version=' "${VERSION_FILE}" 2>/dev/null | head -n 1 | cut -d'=' -f2- | tr -d '[:space:]' || true)"
        [[ -n "${INSTALLED_PREV_VERSION}" ]] || INSTALLED_PREV_VERSION="unknown"
        log_info "File marker ditemukan: ${VERSION_FILE} (versi: ${INSTALLED_PREV_VERSION})"
        if [[ "${INSTALLED_PREV_VERSION}" == "${BREBES_WAF_VERSION}" ]]; then
            log_ok "Host sudah berada pada baseline ${BREBES_WAF_VERSION}; akan dijalankan re-validasi & sinkronisasi."
        else
            log_warn "Upgrade/migrasi terdeteksi: ${INSTALLED_PREV_VERSION} -> ${BREBES_WAF_VERSION}"
        fi
    else
        if [[ -f "${MODSECURITY_CONF}" || -f "${MODSECURITY_INCLUDE}" ]]; then
            INSTALLED_PREV_VERSION="legacy-unversioned"
            log_warn "Konfigurasi Brebes-WAF existing ditemukan tanpa ${VERSION_FILE} (legacy-unversioned)."
            log_info "Skrip akan melakukan backup, pembersihan legacy aman, dan menerapkan baseline ${BREBES_WAF_VERSION}."
        else
            INSTALLED_PREV_VERSION="none"
            log_info "Instalasi baru terdeteksi; menerapkan baseline ${BREBES_WAF_VERSION}."
        fi
    fi
}

cleanup_legacy_configurations() {
    log_section "Legacy Configuration Cleanup"
    local cleaned=0

    # Hapus file temporary/backup sisa manual dari conf.d jika ada (sudah dibackup ke CURRENT_BACKUP_DIR)
    local stale_file
    while IFS= read -r -d '' stale_file; do
        rm -f -- "${stale_file}"
        log_info "Dibersihkan file legacy/stale: ${stale_file}"
        cleaned=$((cleaned + 1))
    done < <(find "${NGINX_CONF_D}" -maxdepth 1 -type f \( -name 'brebes-waf-*.bak*' -o -name 'brebes-waf-*.tmp*' \) -print0 2>/dev/null)

    # Normalisasi modsecurity_includes.conf jika masih memakai relative include modsecurity.conf
    if [[ -f "${MODSECURITY_INCLUDE}" ]] && grep -Eq '^[[:space:]]*include[[:space:]]+modsecurity\.conf[[:space:]]*;' "${MODSECURITY_INCLUDE}"; then
        sed -i -E 's|^[[:space:]]*include[[:space:]]+modsecurity\.conf[[:space:]]*;|include /etc/nginx/modsecurity.conf|' "${MODSECURITY_INCLUDE}"
        log_ok "Include relatif 'modsecurity.conf' di ${MODSECURITY_INCLUDE} dinormalisasi ke path absolut."
        cleaned=$((cleaned + 1))
    fi

    if [[ "${cleaned}" -eq 0 ]]; then
        log_ok "Tidak ada konfigurasi legacy/stale yang perlu dibersihkan."
    else
        log_ok "Pembersihan legacy selesai (${cleaned} item)."
    fi
}

write_version_marker() {
    log_section "Writing BREBES-WAF Version Marker"
    local tmp_ver
    tmp_ver="$(mktemp "${VERSION_FILE}.tmp.XXXXXX")"

    cat > "${tmp_ver}" <<EOF
version=${BREBES_WAF_VERSION}
baseline=true
previous_version=${INSTALLED_PREV_VERSION}
installed_at=$(date -Iseconds)
os_codename=${UBUNTU_CODENAME}
script=scripts/install-requirements.sh
EOF

    chmod 0644 "${tmp_ver}"
    mv -f -- "${tmp_ver}" "${VERSION_FILE}"
    log_ok "Version marker ditulis: ${VERSION_FILE} (version=${BREBES_WAF_VERSION})"
}

# =============================================================================
# Step Functions
# =============================================================================

check_prerequisites() {
    if [[ "${EUID}" -ne 0 ]]; then
        log_error "Script harus dijalankan sebagai root."
        echo -e "\nGunakan:\n\n    sudo $0\n"
        exit 1
    fi

    log_section "BREBES-WAF Repository Check"
    [[ -d "${BREBES_WAF_HOME}" ]] || die "BREBES-WAF repository tidak ditemukan: ${BREBES_WAF_HOME}"
    [[ -d "${RULES_DIR}" ]] || die "BREBES-WAF rules directory tidak ditemukan: ${RULES_DIR}"
    log_ok "Repository : ${BREBES_WAF_HOME}"
    log_ok "Rules dir  : ${RULES_DIR}"

    if command_exists git && [[ -d "${BREBES_WAF_HOME}/.git" ]]; then
        echo "Git HEAD   : $(git -C "${BREBES_WAF_HOME}" log -1 --oneline 2>/dev/null || true)"
    fi

    log_section "Operating System Check"
    [[ -f /etc/os-release ]] || die "/etc/os-release tidak ditemukan."
    # shellcheck disable=SC1091
    source /etc/os-release

    [[ "${ID:-}" == "ubuntu" ]] || die "Operating system bukan Ubuntu."
    UBUNTU_CODENAME="${VERSION_CODENAME:-}"
    if [[ -z "${UBUNTU_CODENAME}" ]] && command_exists lsb_release; then
        UBUNTU_CODENAME="$(lsb_release -sc)"
    fi
    [[ -n "${UBUNTU_CODENAME}" ]] || die "Ubuntu codename tidak dapat dideteksi."

    echo "OS            : ${PRETTY_NAME:-unknown}"
    echo "Version       : ${VERSION_ID:-unknown}"
    echo "Codename      : ${UBUNTU_CODENAME}"
    echo "Architecture  : $(dpkg --print-architecture)"

    case "${UBUNTU_CODENAME}" in
        resolute)
            log_ok "Ubuntu 26.04 Resolute terdeteksi (PRIMARY BASELINE)."
            ;;
        noble)
            log_info "Ubuntu 24.04 Noble terdeteksi (SUPPORTED COMPATIBILITY)."
            ;;
        jammy)
            log_warn "Ubuntu 22.04 Jammy terdeteksi (LEGACY / BEST-EFFORT)."
            ;;
        *)
            die "Ubuntu version/codename tidak didukung: ${UBUNTU_CODENAME}"
            ;;
    esac

    command_exists apt-get || die "apt-get tidak ditemukan."
    log_ok "apt-get tersedia."
}

backup_existing_configuration() {
    log_section "Original Configuration Backup"
    mkdir -p "${CURRENT_BACKUP_DIR}"
    log_info "Backup konfigurasi existing ke: ${CURRENT_BACKUP_DIR}"

    local items=(
        "${VERSION_FILE}:opt/Brebes-WAF/.version"
        "${NGINX_MAIN_CONF}:etc/nginx/nginx.conf"
        "${NGINX_MODULES_ENABLED}:etc/nginx/modules-enabled"
        "${NGINX_MODULES_AVAILABLE}:etc/nginx/modules-available"
        "${NGINX_SITES_ENABLED}:etc/nginx/sites-enabled"
        "${NGINX_SITES_AVAILABLE}:etc/nginx/sites-available"
        "${NGINX_SNIPPETS}:etc/nginx/snippets"
        "${NGINX_CONF_D}:etc/nginx/conf.d"
        "${MODSECURITY_DEBUG_LOGROTATE}:etc/logrotate.d/brebes-waf-modsecurity-debug"
        "${MODSECURITY_RETENTION_SERVICE}:etc/systemd/system/brebes-waf-modsecurity-retention.service"
        "${MODSECURITY_RETENTION_TIMER}:etc/systemd/system/brebes-waf-modsecurity-retention.timer"
        "${MODSECURITY_RETENTION_SCRIPT}:usr/local/sbin/brebes-waf-modsecurity-retention.sh"
        "${MODSECURITY_CONF}:etc/nginx/modsecurity.conf"
        "${MODSECURITY_INCLUDE}:etc/nginx/modsecurity_includes.conf"
        "${MODSECURITY_DIR}:etc/nginx/modsecurity"
        "/etc/apt/sources.list:etc/apt/sources.list"
        "/etc/apt/sources.list.d:etc/apt/sources.list.d"
        "/etc/modsecurity:etc/modsecurity"
        "/etc/modsecurity-crs:etc/modsecurity-crs"
    )

    local entry src rel
    for entry in "${items[@]}"; do
        src="${entry%%:*}"
        rel="${entry#*:}"
        file_backup "${src}" "${rel}"
    done

    {
        echo "BREBES-WAF original configuration backup"
        echo "Timestamp : ${BACKUP_TIMESTAMP}"
        echo "Hostname  : $(hostname -f 2>/dev/null || hostname)"
        echo "OS        : ${PRETTY_NAME:-unknown}"
        echo "Codename  : ${UBUNTU_CODENAME}"
        echo "Version   : ${VERSION_ID:-unknown}"
        echo "Prev WAF  : ${INSTALLED_PREV_VERSION}"
        echo "Script    : ${0}"
    } > "${CURRENT_BACKUP_DIR}/BACKUP-INFO.txt"

    chmod 0700 "${CURRENT_BACKUP_DIR}"
    BACKUP_COMPLETED=true
    log_ok "Original configuration backup selesai."
}

configure_ubuntu_repositories() {
    log_section "Ubuntu Repository Configuration"
    local ubuntu_sources_file="/etc/apt/sources.list.d/ubuntu.sources"

    if [[ -f "${ubuntu_sources_file}" ]]; then
        cat > "${ubuntu_sources_file}" <<EOF
Types: deb
URIs: ${UBUNTU_MAIN_REPOSITORY}
Suites: ${UBUNTU_CODENAME} ${UBUNTU_CODENAME}-updates ${UBUNTU_CODENAME}-backports
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: ${UBUNTU_SECURITY_REPOSITORY}
Suites: ${UBUNTU_CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF
        log_ok "Ubuntu Deb822 repository dikonfigurasi ke archive.ubuntu.com."
    else
        cat > /etc/apt/sources.list <<EOF
deb ${UBUNTU_MAIN_REPOSITORY} ${UBUNTU_CODENAME} main restricted universe multiverse
deb ${UBUNTU_MAIN_REPOSITORY} ${UBUNTU_CODENAME}-updates main restricted universe multiverse
deb ${UBUNTU_MAIN_REPOSITORY} ${UBUNTU_CODENAME}-backports main restricted universe multiverse
deb ${UBUNTU_SECURITY_REPOSITORY} ${UBUNTU_CODENAME}-security main restricted universe multiverse
EOF
        log_ok "Ubuntu traditional sources.list dikonfigurasi ke archive.ubuntu.com."
    fi

    echo "    Main     : ${UBUNTU_MAIN_REPOSITORY}"
    echo "    Security : ${UBUNTU_SECURITY_REPOSITORY}"

    log_section "APT Update"
    apt-get update
    log_ok "APT package index berhasil diperbarui."
}

install_dependencies() {
    log_section "ModSecurity Package Detection"
    local modsec_lib_pkg=""
    if apt-cache show libmodsecurity3t64 >/dev/null 2>&1; then
        modsec_lib_pkg="libmodsecurity3t64"
    elif apt-cache show libmodsecurity3 >/dev/null 2>&1; then
        modsec_lib_pkg="libmodsecurity3"
    else
        die "Package ModSecurity v3 tidak tersedia pada repository."
    fi
    log_ok "ModSecurity library package: ${modsec_lib_pkg}"

    if apt-cache show libmodsecurity-dev >/dev/null 2>&1; then
        log_ok "ModSecurity dev package tersedia: libmodsecurity-dev"
    else
        log_info "libmodsecurity-dev tidak tersedia (tidak wajib untuk runtime)."
    fi

    log_section "Package Dependency Check"
    local required_packages=(
        nginx
        curl
        ca-certificates
        git
        unzip
        "${MODSECURITY_MODULE_PACKAGE}"
        "${modsec_lib_pkg}"
        "${NGINX_NDK_PACKAGE}"
        "${CRS_PACKAGE}"
    )

    local missing_packages=()
    local pkg version
    for pkg in "${required_packages[@]}"; do
        if package_installed "${pkg}"; then
            version="$(dpkg-query -W -f='${Version}' "${pkg}" 2>/dev/null || echo unknown)"
            log_ok "${pkg} [${version}]"
        else
            log_warn "${pkg} belum terinstall."
            missing_packages+=("${pkg}")
        fi
    done

    if [[ "${#missing_packages[@]}" -gt 0 ]]; then
        log_section "Installing Missing Packages"
        printf '    - %s\n' "${missing_packages[@]}"
        DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing_packages[@]}"
        log_ok "Missing packages berhasil diinstall."
    else
        log_ok "Semua package dependency sudah tersedia."
    fi

    log_section "Nginx & ModSecurity Module Check"
    command_exists nginx || die "Nginx tidak ditemukan setelah installation."
    log_ok "Nginx version: $(nginx -v 2>&1 | sed 's/^nginx version: //')"

    if ! ldconfig -p 2>/dev/null | grep -q "libmodsecurity"; then
        package_installed libmodsecurity3 || package_installed libmodsecurity3t64 ||
            die "ModSecurity v3 library tidak ditemukan."
    fi
    log_ok "ModSecurity v3 library tersedia."

    if [[ ! -f "${MODSECURITY_MODULE_PATH}" ]]; then
        local detected_so
        detected_so="$(find /usr/lib -maxdepth 4 -type f -name 'ngx_http_modsecurity_module.so' 2>/dev/null | head -n 1 || true)"
        if [[ -n "${detected_so}" ]]; then
            MODSECURITY_MODULE_PATH="${detected_so}"
            log_warn "Module ditemukan di path non-default: ${MODSECURITY_MODULE_PATH}"
        else
            die "ngx_http_modsecurity_module.so tidak ditemukan."
        fi
    fi
    log_ok "ModSecurity Nginx module: ${MODSECURITY_MODULE_PATH}"

    if [[ -f "${NDK_MODULE_PATH}" ]]; then
        log_ok "Nginx NDK module: ${NDK_MODULE_PATH}"
    else
        log_warn "Nginx NDK module tidak ditemukan: ${NDK_MODULE_PATH}"
    fi

    if [[ -f "${MODSECURITY_MODULE_CONFIG}" ]]; then
        log_ok "ModSecurity module configuration sudah aktif: ${MODSECURITY_MODULE_CONFIG}"
    elif [[ -f "${MODSECURITY_MODULE_AVAILABLE}" ]]; then
        ln -sf "${MODSECURITY_MODULE_AVAILABLE}" "${MODSECURITY_MODULE_CONFIG}"
        log_ok "ModSecurity Nginx module berhasil diaktifkan."
    else
        die "ModSecurity module configuration tidak ditemukan: ${MODSECURITY_MODULE_AVAILABLE}"
    fi
}

create_proxy_common_snippet() {
    log_section "Nginx Proxy Common Snippet"
    local snippet_file="${NGINX_SNIPPETS}/proxy-common.conf"
    mkdir -p "${NGINX_SNIPPETS}"

    if [[ ! -e "${snippet_file}" ]]; then
        cat > "${snippet_file}" <<'EOF'
proxy_http_version 1.1;

# BREBES-WAF: Standard proxy headers for real client IP & origin context.
proxy_set_header Host $host;
proxy_set_header X-Forwarded-Host $host;
proxy_set_header X-Forwarded-Proto $scheme;
proxy_set_header X-Forwarded-Port $server_port;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
proxy_set_header X-Real-IP $remote_addr;

# BREBES-WAF: propagate Nginx-generated request ID to the upstream.
proxy_set_header X-Request-ID $request_id;

# Minta backend mengirim response tanpa kompresi (agar ModSecurity response body dapat inspeksi)
proxy_set_header Accept-Encoding "";
EOF
        chmod 0644 "${snippet_file}"
        log_ok "Nginx proxy common snippet baru dibuat dengan header real client IP lengkap."
        return 0
    fi

    # Ensure every required real-IP & tracing header exists without wiping custom directives.
    local required_headers=(
        'proxy_set_header Host $host;'
        'proxy_set_header X-Forwarded-Host $host;'
        'proxy_set_header X-Forwarded-Proto $scheme;'
        'proxy_set_header X-Forwarded-Port $server_port;'
        'proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;'
        'proxy_set_header X-Real-IP $remote_addr;'
        'proxy_set_header X-Request-ID $request_id;'
        'proxy_set_header Accept-Encoding "";'
    )

    local header_line header_key added=0
    for header_line in "${required_headers[@]}"; do
        header_key="$(awk '{print $2}' <<< "${header_line}")"
        if ! grep -Eq "^[[:space:]]*proxy_set_header[[:space:]]+${header_key}[[:space:]]+" "${snippet_file}"; then
            printf '%s\n' "${header_line}" >> "${snippet_file}"
            log_ok "Ditambahkan ke proxy-common.conf: ${header_line}"
            added=$((added + 1))
        fi
    done

    if [[ "${added}" -eq 0 ]]; then
        log_ok "proxy-common.conf sudah lengkap dengan semua header real client IP & X-Request-ID."
    fi
}

prepare_modsecurity_runtime_and_conf() {
    log_section "ModSecurity Runtime Directories"
    mkdir -p "${MODSECURITY_DIR}" "/var/lib/modsecurity/tmp" "/var/lib/modsecurity/data"
    chmod 0755 "${MODSECURITY_DIR}"
    chown -R www-data:www-data "/var/lib/modsecurity/tmp" "/var/lib/modsecurity/data"
    chmod 0700 "/var/lib/modsecurity/tmp" "/var/lib/modsecurity/data"
    ensure_audit_storage_perms
    log_ok "ModSecurity runtime directories siap."

    log_section "ModSecurity Base Configuration"
    cat > "${MODSECURITY_CONF}" <<EOF
# =============================================================================
# BREBES-WAF
# ModSecurity v3 Base Configuration (generated by install-requirements.sh v${BREBES_WAF_VERSION})
# =============================================================================

SecRuleEngine On

# Request body handling
SecRequestBodyAccess On
SecRequestBodyLimit ${REQUEST_BODY_LIMIT}
SecRequestBodyNoFilesLimit ${REQUEST_BODY_NO_FILES_LIMIT}
SecRequestBodyLimitAction Reject

SecRule REQUEST_HEADERS:Content-Type "^(?:application(?:/soap\+|/)|text/)xml" \
    "id:'200000',phase:1,t:none,t:lowercase,pass,nolog,ctl:requestBodyProcessor=XML"

SecRule REQUEST_HEADERS:Content-Type "^application/json" \
    "id:'200001',phase:1,t:none,t:lowercase,pass,nolog,ctl:requestBodyProcessor=JSON"

SecRequestBodyJsonDepthLimit ${JSON_DEPTH_LIMIT}
SecArgumentsLimit ${ARGUMENTS_LIMIT}

SecRule &ARGS "@ge ${ARGUMENTS_LIMIT}" \
    "id:'200007',phase:2,t:none,log,deny,status:400,msg:'Failed to fully parse request body due to large argument count',severity:2"

SecRule REQBODY_ERROR "!@eq 0" \
    "id:'200002',phase:2,t:none,log,deny,status:400,msg:'Failed to parse request body.',logdata:'%{reqbody_error_msg}',severity:2"

SecRule MULTIPART_STRICT_ERROR "!@eq 0" \
    "id:'200003',phase:2,t:none,log,deny,status:400,msg:'Multipart request body failed strict validation: PE %{REQBODY_PROCESSOR_ERROR}, BQ %{MULTIPART_BOUNDARY_QUOTED}, BW %{MULTIPART_BOUNDARY_WHITESPACE}, DB %{MULTIPART_DATA_BEFORE}, DA %{MULTIPART_DATA_AFTER}, HF %{MULTIPART_HEADER_FOLDING}, LF %{MULTIPART_LF_LINE}, SM %{MULTIPART_MISSING_SEMICOLON}, IQ %{MULTIPART_INVALID_QUOTING}, IP %{MULTIPART_INVALID_PART}, IH %{MULTIPART_INVALID_HEADER_FOLDING}, FL %{MULTIPART_FILE_LIMIT_EXCEEDED}'"

SecRule MULTIPART_UNMATCHED_BOUNDARY "@eq 1" \
    "id:'200004',phase:2,t:none,log,deny,msg:'Multipart parser detected a possible unmatched boundary.'"

# PCRE tuning
SecPcreMatchLimit ${PCRE_MATCH_LIMIT}
SecPcreMatchLimitRecursion ${PCRE_RECURSION_LIMIT}

SecRule TX:/^MSC_/ "!@streq 0" \
    "id:'200005',phase:2,t:none,deny,msg:'ModSecurity internal error flagged: %{MATCHED_VAR_NAME}'"

# Response body handling
SecResponseBodyAccess ${RESPONSE_BODY_ACCESS}
SecResponseBodyMimeType ${RESPONSE_BODY_MIME_TYPES}
SecResponseBodyLimit ${RESPONSE_BODY_LIMIT}
SecResponseBodyLimitAction ${RESPONSE_BODY_LIMIT_ACTION}

# Filesystem configuration
SecTmpDir /var/lib/modsecurity/tmp/
SecDataDir /var/lib/modsecurity/data/

# Debug log (collected separately as plain-text syslog by Wazuh)
SecDebugLog ${MODSECURITY_DEBUG_LOG}
SecDebugLogLevel 0

# Audit log (CSIRT Lab Reverser Concurrent baseline; required Z section for Wazuh)
SecAuditEngine ${AUDIT_ENGINE}
SecAuditLogRelevantStatus "${AUDIT_RELEVANT_STATUS}"
SecAuditLogParts ${AUDIT_PARTS}
SecAuditLogType ${AUDIT_TYPE}
SecAuditLogStorageDir ${MODSECURITY_AUDIT_STORAGE_DIR}/

# Miscellaneous
SecArgumentSeparator &
SecCookieFormat 0
SecUnicodeMapFile /etc/nginx/unicode.mapping 20127
SecStatusEngine Off
EOF
    chmod 0644 "${MODSECURITY_CONF}"

    touch "${MODSECURITY_DEBUG_LOG}"
    chown www-data:adm "${MODSECURITY_DEBUG_LOG}"
    chmod 0640 "${MODSECURITY_DEBUG_LOG}"

    log_section "ModSecurity Configuration Validation"
    check_exact_directive "SecRuleEngine" "On"
    check_exact_directive "SecRequestBodyAccess" "On"
    check_exact_directive "SecRequestBodyLimit" "${REQUEST_BODY_LIMIT}"
    check_exact_directive "SecRequestBodyNoFilesLimit" "${REQUEST_BODY_NO_FILES_LIMIT}"
    check_exact_directive "SecRequestBodyLimitAction" "Reject"
    check_exact_directive "SecRequestBodyJsonDepthLimit" "${JSON_DEPTH_LIMIT}"
    check_exact_directive "SecArgumentsLimit" "${ARGUMENTS_LIMIT}"
    check_exact_directive "SecPcreMatchLimit" "${PCRE_MATCH_LIMIT}"
    check_exact_directive "SecPcreMatchLimitRecursion" "${PCRE_RECURSION_LIMIT}"
    check_exact_directive "SecResponseBodyAccess" "${RESPONSE_BODY_ACCESS}"
    check_exact_directive "SecResponseBodyMimeType" "${RESPONSE_BODY_MIME_TYPES}"
    check_exact_directive "SecResponseBodyLimit" "${RESPONSE_BODY_LIMIT}"
    check_exact_directive "SecResponseBodyLimitAction" "${RESPONSE_BODY_LIMIT_ACTION}"
    check_exact_directive "SecAuditEngine" "${AUDIT_ENGINE}"
    check_exact_directive "SecAuditLogParts" "${AUDIT_PARTS}"
    check_exact_directive "SecAuditLogType" "${AUDIT_TYPE}"
    check_exact_directive "SecAuditLogStorageDir" "${MODSECURITY_AUDIT_STORAGE_DIR}/"
    check_exact_directive "SecStatusEngine" "Off"

    local rule_id
    for rule_id in 200000 200001 200002 200003 200004 200005 200007; do
        grep -Eq "id:'${rule_id}'" "${MODSECURITY_CONF}" ||
            die "Base ModSecurity rule ${rule_id} tidak ditemukan."
    done
    log_ok "ModSecurity base configuration valid."
}

configure_crs_and_rules() {
    log_section "OWASP CRS Configuration"
    if [[ -f "${CRS_LOAD_FILE}" ]]; then
        log_ok "System CRS load configuration ditemukan: ${CRS_LOAD_FILE}"
    elif [[ -f "${CRS_REPOSITORY_FILE}" ]]; then
        cp -a "${CRS_REPOSITORY_FILE}" "${CRS_LOAD_FILE}"
        log_ok "CRS load configuration disalin dari repository."
    else
        die "OWASP CRS load configuration tidak ditemukan di ${CRS_LOAD_FILE} maupun ${CRS_REPOSITORY_FILE}"
    fi
    [[ -s "${CRS_LOAD_FILE}" ]] || die "CRS load configuration kosong: ${CRS_LOAD_FILE}"
    chmod 0644 "${CRS_LOAD_FILE}"

    log_section "BREBES-WAF Rule Discovery & Include Generation"
    local rule_files=()
    mapfile -d '' rule_files < <(find "${RULES_DIR}" -type f -name '*.conf' -print0 | sort -z)
    [[ "${#rule_files[@]}" -gt 0 ]] || die "Tidak ada BREBES-WAF rule (*.conf) ditemukan di ${RULES_DIR}"
    log_ok "Ditemukan ${#rule_files[@]} rule file(s)."

    local tmp_include="${MODSECURITY_INCLUDE}.tmp.$$"
    {
        echo "# Generated by scripts/install-requirements.sh v${BREBES_WAF_VERSION} - DO NOT EDIT MANUALLY"
        echo "include ${MODSECURITY_CONF}"
        echo "include ${CRS_LOAD_FILE}"
        echo
        local rf
        for rf in "${rule_files[@]}"; do
            printf 'Include %s\n' "${rf}"
        done
    } > "${tmp_include}"

    [[ -s "${tmp_include}" ]] || die "Gagal menghasilkan ModSecurity include."
    mv -f "${tmp_include}" "${MODSECURITY_INCLUDE}"
    chmod 0644 "${MODSECURITY_INCLUDE}"
    log_ok "ModSecurity include dibuat: ${MODSECURITY_INCLUDE}"
}

configure_nginx_global_modsecurity() {
    log_section "Nginx Global ModSecurity Configuration"
    [[ -f "${NGINX_MAIN_CONF}" ]] || die "Nginx main configuration tidak ditemukan: ${NGINX_MAIN_CONF}"

    if grep -Eq '^[[:space:]]*modsecurity[[:space:]]+on;' "${NGINX_MAIN_CONF}"; then
        log_ok "Global ModSecurity sudah aktif."
    else
        sed -i '/^[[:space:]]*http[[:space:]]*{/a\
\
        ##\
        # BREBES-WAF / ModSecurity\
        ##\
        modsecurity on;\
        modsecurity_rules_file /etc/nginx/modsecurity_includes.conf;\
' "${NGINX_MAIN_CONF}"
        log_ok "Global ModSecurity berhasil diaktifkan."
    fi

    if ! grep -Eq '^[[:space:]]*modsecurity_rules_file[[:space:]]+/etc/nginx/modsecurity_includes\.conf;' "${NGINX_MAIN_CONF}"; then
        sed -i '/^[[:space:]]*modsecurity[[:space:]]\+on;/a\
        modsecurity_rules_file /etc/nginx/modsecurity_includes.conf;' "${NGINX_MAIN_CONF}"
        log_ok "ModSecurity rules file ditambahkan."
    fi
}

configure_reverser_compat_log_format() {
    log_section "Nginx reverser Log Format Compatibility"
    if grep -RqsE '^[[:space:]]*log_format[[:space:]]+reverser([[:space:]]|$)' /etc/nginx --include='*.conf' 2>/dev/null; then
        log_ok "log_format reverser sudah tersedia dan dipertahankan."
        return 0
    fi

    mkdir -p "${NGINX_CONF_D}"
    cat > "${BREBES_WAF_REVERSER_COMPAT_FILE}" <<'EOF'
##
# BREBES Reverse Proxy Log Format (legacy compatibility)
# Declaration only: no access_log directive is added here so Wazuh Agent
# JSON validation stays clean.
##
log_format reverser
  '$remote_addr [$time_local] "$request" $status $body_bytes_sent '
  '"$http_referer" "$http_user_agent" '
  'host="$host" xff="$http_x_forwarded_for" '
  'rt=$request_time urt=$upstream_response_time upstream="$upstream_addr"';
EOF
    chmod 0644 "${BREBES_WAF_REVERSER_COMPAT_FILE}"
    log_ok "Legacy log_format reverser dibuat di ${BREBES_WAF_REVERSER_COMPAT_FILE}"
}

configure_brebes_waf_json_access_log() {
    log_section "BREBES-WAF JSON Access Log Configuration"
    mkdir -p "${NGINX_CONF_D}" "$(dirname "${BREBES_WAF_ACCESS_LOG}")"

    if [[ ! -e "${BREBES_WAF_LOG_FORMAT_FILE}" ]]; then
        cat > "${BREBES_WAF_LOG_FORMAT_FILE}" <<'EOF'
##
# BREBES-WAF ACCESS LOG STANDARD v1.0
# Format : JSON Lines (NDJSON)
# Purpose: Security Monitoring & Incident Response (Wazuh-compatible)
##
log_format brebes_waf_json escape=json
  '{'
    '"integration":"brebes-waf",'
    '"@timestamp":"$time_iso8601",'
    '"event_type":"http_access",'
    '"observer_name":"$hostname",'
    '"request_id":"$request_id",'
    '"client_ip":"$remote_addr",'
    '"xff":"$http_x_forwarded_for",'
    '"host":"$host",'
    '"server_name":"$server_name",'
    '"server_addr":"$server_addr",'
    '"server_port":"$server_port",'
    '"scheme":"$scheme",'
    '"method":"$request_method",'
    '"uri":"$uri",'
    '"protocol":"$server_protocol",'
    '"status":$status,'
    '"request_length":$request_length,'
    '"body_bytes_sent":$body_bytes_sent,'
    '"bytes_sent":$bytes_sent,'
    '"referer":"$http_referer",'
    '"user_agent":"$http_user_agent",'
    '"request_time":$request_time,'
    '"upstream_addr":"$upstream_addr",'
    '"upstream_status":"$upstream_status",'
    '"upstream_connect_time":"$upstream_connect_time",'
    '"upstream_header_time":"$upstream_header_time",'
    '"upstream_response_time":"$upstream_response_time",'
    '"upstream_cache_status":"$upstream_cache_status",'
    '"connection":"$connection",'
    '"connection_requests":"$connection_requests",'
    '"ssl_protocol":"$ssl_protocol",'
    '"ssl_cipher":"$ssl_cipher"'
  '}';

# BREBES-WAF JSON Access Log (additional; existing logs preserved)
access_log /var/log/nginx/brebes-waf/access.json brebes_waf_json;
EOF
        chmod 0644 "${BREBES_WAF_LOG_FORMAT_FILE}"
        log_ok "Dedicated JSON log format file dibuat."
    else
        # Narrow migration for malformed integration comma from v1.5.5.
        local tmp_fmt
        tmp_fmt="$(mktemp "${BREBES_WAF_LOG_FORMAT_FILE}.XXXXXX")"
        awk -v q="'" '
            /^[[:space:]]*log_format[[:space:]]+brebes_waf_json([[:space:]]|$)/ { in_fmt = 1 }
            in_fmt && index($0, "\"integration\"") { sub(q "[[:space:]]*,[[:space:]]*$", "," q, $0) }
            { print }
            in_fmt && /;[[:space:]]*$/ { in_fmt = 0 }
        ' "${BREBES_WAF_LOG_FORMAT_FILE}" > "${tmp_fmt}"
        cat "${tmp_fmt}" > "${BREBES_WAF_LOG_FORMAT_FILE}"
        rm -f "${tmp_fmt}"

        grep -Eq '^[[:space:]]*log_format[[:space:]]+brebes_waf_json([[:space:]]|$)' "${BREBES_WAF_LOG_FORMAT_FILE}" ||
            die "Deklarasi log_format brebes_waf_json tidak ditemukan di ${BREBES_WAF_LOG_FORMAT_FILE}."
        grep -Eq 'escape=json' "${BREBES_WAF_LOG_FORMAT_FILE}" ||
            die "log_format brebes_waf_json wajib menggunakan escape=json agar kompatibel dengan Wazuh."
        grep -Eq '"integration"[[:space:]]*:[[:space:]]*"brebes-waf"' "${BREBES_WAF_LOG_FORMAT_FILE}" ||
            die 'Field JSON "integration":"brebes-waf" tidak ditemukan di log_format brebes_waf_json.'
        log_ok "JSON log format existing valid dan kompatibel dengan Wazuh."
    fi

    local other_json_formats
    other_json_formats="$(grep -RIlE '^[[:space:]]*log_format[[:space:]]+brebes_waf_json([[:space:]]|$)' \
        /etc/nginx --include='*.conf' 2>/dev/null | grep -Fvx "${BREBES_WAF_LOG_FORMAT_FILE}" || true)"
    [[ -z "${other_json_formats}" ]] ||
        die "log_format brebes_waf_json juga didefinisikan di file lain: ${other_json_formats}"

    local access_log_regex='^[[:space:]]*access_log[[:space:]]+/var/log/nginx/brebes-waf/access\.json[[:space:]]+brebes_waf_json[[:space:]]*;[[:space:]]*$'
    if ! grep -Eq "${access_log_regex}" "${BREBES_WAF_LOG_FORMAT_FILE}"; then
        printf '\n# BREBES-WAF JSON Access Log\naccess_log %s brebes_waf_json;\n' "${BREBES_WAF_ACCESS_LOG}" >> "${BREBES_WAF_LOG_FORMAT_FILE}"
        log_ok "Default JSON access_log ditambahkan."
    fi

    touch "${BREBES_WAF_ACCESS_LOG}"
    chown www-data:adm "${BREBES_WAF_ACCESS_LOG}"
    chmod 0640 "${BREBES_WAF_ACCESS_LOG}"
    log_ok "JSON access log: ${BREBES_WAF_ACCESS_LOG}"
}

warn_non_json_vhost_access_logs() {
    # Advisory check only: does not modify any vhost files.
    [[ -d "${NGINX_SITES_ENABLED}" ]] || return 0
    local found_non_json=""
    found_non_json="$(grep -RInE '^[[:space:]]*access_log[[:space:]]+' "${NGINX_SITES_ENABLED}" 2>/dev/null |
        grep -Ev 'access_log[[:space:]]+off;|brebes_waf_json' || true)"
    if [[ -n "${found_non_json}" ]]; then
        log_warn "Ditemukan access_log di sites-enabled yang mungkin bukan JSON (dapat menggagalkan validasi Wazuh Agent):"
        echo "${found_non_json}" | sed 's/^/    /'
        log_warn "Pertimbangkan menjalankan scripts/migrate-vhost-json-logging.sh sebelum memasang Wazuh Agent."
    fi
}

configure_modsecurity_log_retention() {
    log_section "ModSecurity Audit Log Retention"
    cat > "${MODSECURITY_RETENTION_SCRIPT}" <<EOF
#!/bin/bash
set -Eeuo pipefail
AUDIT_DIR="${MODSECURITY_AUDIT_DIR}"
RETENTION_MINUTES="${MODSECURITY_AUDIT_RETENTION_MINUTES}"
[[ -d "\${AUDIT_DIR}" ]] || exit 0
find "\${AUDIT_DIR}" -xdev -type f ! -name 'debug.log' -mmin +"\${RETENTION_MINUTES}" -print -delete
find "\${AUDIT_DIR}" -xdev -mindepth 1 -depth -type d -empty -delete
EOF
    chmod 0750 "${MODSECURITY_RETENTION_SCRIPT}"
    chown root:root "${MODSECURITY_RETENTION_SCRIPT}"

    cat > "${MODSECURITY_RETENTION_SERVICE}" <<EOF
[Unit]
Description=BREBES-WAF ModSecurity audit log retention cleanup

[Service]
Type=oneshot
ExecStart=${MODSECURITY_RETENTION_SCRIPT}
User=root
Group=root
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=${MODSECURITY_AUDIT_DIR}
EOF

    cat > "${MODSECURITY_RETENTION_TIMER}" <<'EOF'
[Unit]
Description=Daily BREBES-WAF ModSecurity audit log retention

[Timer]
OnCalendar=daily
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF

    cat > "${MODSECURITY_DEBUG_LOGROTATE}" <<EOF
${MODSECURITY_DEBUG_LOG} {
    daily
    rotate ${MODSECURITY_AUDIT_RETENTION_DAYS}
    maxage ${MODSECURITY_AUDIT_RETENTION_DAYS}
    missingok
    notifempty
    compress
    delaycompress
    create 0640 www-data adm
    sharedscripts
    postrotate
        if systemctl is-active --quiet nginx; then
            systemctl kill --signal=USR1 --kill-who=main nginx >/dev/null 2>&1 || true
        fi
    endscript
}
EOF
    chmod 0644 "${MODSECURITY_RETENTION_SERVICE}" "${MODSECURITY_RETENTION_TIMER}" "${MODSECURITY_DEBUG_LOGROTATE}"
    systemctl daemon-reload
    systemctl enable --now brebes-waf-modsecurity-retention.timer >/dev/null
    "${MODSECURITY_RETENTION_SCRIPT}"
    log_ok "ModSecurity retention ${MODSECURITY_AUDIT_RETENTION_DAYS} hari aktif."
}

validate_audit_log_samples() {
    log_section "ModSecurity Audit Log Format Check"
    local count
    count="$(find "${MODSECURITY_AUDIT_STORAGE_DIR}" -type f ! -name 'debug.log' 2>/dev/null | wc -l | tr -d ' ')"
    echo "    Existing audit transaction files: ${count}"
    if [[ "${count}" -eq 0 ]]; then
        log_info "Belum ada file transaksi; format Concurrent (A/B/H/Z) akan divalidasi saat traffic menghasilkan deteksi."
        return 0
    fi

    local sample_count=0 audit_file section ok_sections
    while IFS= read -r -d '' audit_file; do
        sample_count=$((sample_count + 1))
        ok_sections=""
        for section in A B H Z; do
            if grep -aEq "^---.*---${section}--$" "${audit_file}"; then
                ok_sections+="${section}"
            fi
        done
        if [[ "${ok_sections}" == "ABHZ" ]]; then
            log_ok "Sample #${sample_count} lengkap (ABHZ): ${audit_file}"
        else
            log_warn "Sample #${sample_count} section ditemukan [${ok_sections:-none}]: ${audit_file}"
        fi
        [[ "${sample_count}" -ge 3 ]] && break
    done < <(find "${MODSECURITY_AUDIT_STORAGE_DIR}" -type f ! -name 'debug.log' -print0 2>/dev/null | sort -z)
}

validate_and_reload_nginx() {
    log_section "Effective Nginx Configuration Check"
    local nginx_dump
    nginx_dump="$(nginx -T 2>&1)" || {
        echo "${nginx_dump}"
        rollback_nginx_conf
        die "Gagal membaca effective Nginx configuration."
    }

    nginx_dump_has_directive "${nginx_dump}" "modsecurity" "on;" || {
        rollback_nginx_conf
        die "Directive modsecurity on; tidak ditemukan pada effective configuration."
    }
    nginx_dump_has_directive "${nginx_dump}" "modsecurity_rules_file" "${MODSECURITY_INCLUDE};" || {
        rollback_nginx_conf
        die "Directive modsecurity_rules_file ${MODSECURITY_INCLUDE}; tidak ditemukan."
    }
    nginx_dump_has_modsecurity_module "${nginx_dump}" || {
        rollback_nginx_conf
        die "ModSecurity Nginx module tidak terdeteksi pada effective configuration."
    }
    awk -v log_path="${BREBES_WAF_ACCESS_LOG}" '
        /^[[:space:]]*#/ { next }
        $1 == "access_log" && $2 == log_path && $3 == "brebes_waf_json;" { found = 1 }
        END { exit(found ? 0 : 1) }
    ' <<< "${nginx_dump}" || {
        rollback_nginx_conf
        die "BREBES-WAF JSON access_log belum terdeteksi pada effective configuration."
    }

    ensure_audit_storage_perms
    warn_non_json_vhost_access_logs

    log_section "Final Nginx Configuration Test"
    if ! nginx -t; then
        rollback_nginx_conf
        die "Nginx configuration tidak valid."
    fi
    log_ok "Nginx configuration valid."

    log_section "Nginx Service"
    systemctl enable nginx >/dev/null 2>&1 || true
    if systemctl is-active --quiet nginx; then
        systemctl reload nginx || { systemctl status nginx --no-pager || true; die "Nginx reload gagal."; }
        log_ok "Nginx berhasil di-reload."
    else
        systemctl start nginx || { systemctl status nginx --no-pager || true; die "Nginx gagal dijalankan."; }
        log_ok "Nginx berhasil dijalankan."
    fi

    systemctl is-active --quiet brebes-waf-modsecurity-retention.timer ||
        die "ModSecurity retention timer tidak aktif."
}

print_summary() {
    local rule_count
    rule_count="$(find "${RULES_DIR}" -type f -name '*.conf' | wc -l | tr -d ' ')"

    log_section "BREBES-WAF First-Time Installation Summary"
    echo "    Status                : SUCCESS"
    echo "    Version               : ${BREBES_WAF_VERSION}"
    echo "    Previous Version      : ${INSTALLED_PREV_VERSION}"
    echo "    Version Marker        : ${VERSION_FILE}"
    echo "    BREBES-WAF            : ${BREBES_WAF_HOME}"
    echo "    Ubuntu                : ${PRETTY_NAME:-unknown} (${UBUNTU_CODENAME})"
    echo "    Nginx                 : RUNNING"
    echo "    ModSecurity           : ON (${MODSECURITY_MODULE_PATH})"
    echo "    BREBES-WAF Rules      : ${rule_count} file(s)"
    echo "    JSON Access Log       : ${BREBES_WAF_ACCESS_LOG}"
    echo "    Audit Storage         : ${MODSECURITY_AUDIT_STORAGE_DIR} (${AUDIT_TYPE}, ${AUDIT_PARTS}, ${MODSECURITY_AUDIT_RETENTION_DAYS} days)"
    echo "    Repository            : ${UBUNTU_MAIN_REPOSITORY}"
    echo "    Original Backup       : ${CURRENT_BACKUP_DIR}"
    echo
    log_ok "BREBES-WAF berhasil diinstall dan dikonfigurasi."
    echo "Next step: Gunakan scripts/deploy.sh untuk deployment/update rules berikutnya."
}

# =============================================================================
# Entrypoint
# =============================================================================

main() {
    trap on_error ERR

    check_prerequisites
    detect_brebes_waf_version
    backup_existing_configuration
    cleanup_legacy_configurations
    configure_ubuntu_repositories
    install_dependencies
    create_proxy_common_snippet
    prepare_modsecurity_runtime_and_conf
    configure_crs_and_rules
    configure_nginx_global_modsecurity
    configure_reverser_compat_log_format
    configure_brebes_waf_json_access_log
    configure_modsecurity_log_retention
    validate_audit_log_samples
    validate_and_reload_nginx
    write_version_marker
    print_summary
}

main "$@"