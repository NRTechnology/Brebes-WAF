#!/bin/bash

# =============================================================================
# BREBES-WAF
# =============================================================================
# Script  : analyze-detection.sh
# Version : 1.5.0
#
# Description:
#   Analyze ModSecurity concurrent audit logs for a specific domain and date.
#   Displays enriched detection details (Timestamp, Client IP, Method, URI,
#   HTTP Status, Rule ID, Message) plus summaries by Rule ID, Top Client IPs,
#   and Top Targeted URIs.
#
# Usage:
#   ./analyze-detection.sh <domain> [YYYYMMDD] [--summary-only]
#
# Example:
#   ./analyze-detection.sh app.example.com
#   ./analyze-detection.sh app.example.com 20261228
#   ./analyze-detection.sh app.example.com 20261228 --summary-only
#
# Domain detection is based strictly on HTTP Host from section B.
# Do NOT use [hostname "..."] from section H to identify the domain.
# =============================================================================

set -u

# =============================================================================
# Configuration
# =============================================================================

BASE_DIR="/var/log/nginx/modsecurity"
SUMMARY_ONLY=false

# =============================================================================
# Functions
# =============================================================================

usage() {
    cat <<EOF

Usage:
  $0 <domain> [YYYYMMDD] [--summary-only]

Options:
  --summary-only   Show only summary tables (hide per-file raw detections)

Example:
  $0 app.example.com
  $0 app.example.com 20261228
  $0 app.example.com 20261228 --summary-only

EOF
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

normalize_host() {
    local host="$1"
    host="${host//$'\r'/}"
    host="${host//$'\n'/}"
    host="${host#"${host%%[![:space:]]*}"}"
    host="${host%"${host##*[![:space:]]}"}"
    host="${host%.}"

    if [[ "$host" =~ ^([^:]+):[0-9]+$ ]]; then
        host="${BASH_REMATCH[1]}"
    fi

    printf '%s' "${host,,}"
}

# =============================================================================
# Arguments and validation
# =============================================================================

DOMAIN=""
DATE=""

for arg in "$@"; do
    case "$arg" in
        --summary-only)
            SUMMARY_ONLY=true
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            if [[ -z "$DOMAIN" ]]; then
                DOMAIN="$arg"
            elif [[ -z "$DATE" ]]; then
                DATE="$arg"
            else
                usage
                die "Unexpected argument: ${arg}"
            fi
            ;;
    esac
done

DATE="${DATE:-$(date +%Y%m%d)}"

if [[ -z "$DOMAIN" ]]; then
    usage
    exit 1
fi

DOMAIN="$(normalize_host "$DOMAIN")"

if [[ -z "$DOMAIN" || "$DOMAIN" == *"/"* || "$DOMAIN" == *" "* ]]; then
    die "Invalid domain: ${DOMAIN}"
fi

if [[ ! "$DATE" =~ ^[0-9]{8}$ ]]; then
    die "Invalid date format. Use YYYYMMDD."
fi

NORMALIZED_DATE="$(date -d "$DATE" +%Y%m%d 2>/dev/null)" ||
    die "Invalid calendar date: ${DATE}"

if [[ "$NORMALIZED_DATE" != "$DATE" ]]; then
    die "Invalid calendar date: ${DATE}"
fi

LOG_DIR="${BASE_DIR}/${DATE}"

# =============================================================================
# Dependency checks
# =============================================================================

for command_name in awk date find sort strings head; do
    command -v "$command_name" >/dev/null 2>&1 ||
        die "Required command not found: ${command_name}"
done

# =============================================================================
# Header
# =============================================================================

echo
echo "============================================================"
echo " BREBES-WAF Detection Analysis (v1.5.0)"
echo "============================================================"
echo
echo "Domain : ${DOMAIN}"
echo "Date   : ${DATE}"
echo

# =============================================================================
# Validate log directory & enumerate files
# =============================================================================

if [[ ! -d "$LOG_DIR" ]]; then
    die "Log directory not found: ${LOG_DIR}"
fi

if [[ ! -r "$LOG_DIR" || ! -x "$LOG_DIR" ]]; then
    die "Log directory is not readable/searchable: ${LOG_DIR}"
fi

FIND_ERROR_FILE="$(mktemp)" || die "Unable to create temporary file."

if ! find "$LOG_DIR" -type f ! -name 'debug.log' -print0 2>"$FIND_ERROR_FILE" |
    sort -z >"${FIND_ERROR_FILE}.sorted"; then
    cat "$FIND_ERROR_FILE" >&2
    rm -f "$FIND_ERROR_FILE" "${FIND_ERROR_FILE}.sorted"
    die "Failed to enumerate audit log files."
fi

if [[ -s "$FIND_ERROR_FILE" ]]; then
    cat "$FIND_ERROR_FILE" >&2
    rm -f "$FIND_ERROR_FILE" "${FIND_ERROR_FILE}.sorted"
    die "Errors occurred while enumerating audit log files."
fi

mapfile -d '' LOG_FILES <"${FIND_ERROR_FILE}.sorted"
rm -f "$FIND_ERROR_FILE" "${FIND_ERROR_FILE}.sorted"

if [[ "${#LOG_FILES[@]}" -eq 0 ]]; then
    echo "No audit log files found in: ${LOG_DIR}"
    echo
    echo "============================================================"
    echo " Detection Analysis Completed"
    echo "============================================================"
    echo
    exit 0
fi

# =============================================================================
# Statistics
# =============================================================================

TOTAL_LOGS=0
READABLE_LOGS=0
MATCHED_DOMAIN_LOGS=0
DETECTION_LOGS=0
BREBES_WAF_COUNT=0
CRS_COUNT=0
OTHER_RULE_COUNT=0
UNCLASSIFIED_ID_COUNT=0

declare -A RULE_ID_COUNTS=()
declare -A RULE_ID_CATEGORIES=()
declare -A RULE_ID_MESSAGES=()
declare -A CLIENT_IP_COUNTS=()
declare -A URI_COUNTS=()

# =============================================================================
# Process audit logs (single-pass awk extraction per file)
# =============================================================================

for LOG in "${LOG_FILES[@]}"; do
    TOTAL_LOGS=$((TOTAL_LOGS + 1))

    if [[ ! -r "$LOG" ]]; then
        echo "WARNING: Cannot read file: ${LOG}" >&2
        continue
    fi

    PARSED="$(strings "$LOG" 2>/dev/null | awk '
        BEGIN { sec=""; req_line=""; host=""; ts=""; cip=""; status=""; det="" }
        /^---.*---([A-Z])--$/ {
            sec = $0
            sub(/^---.*---/, "", sec)
            sub(/--$/, "", sec)
            next
        }
        sec == "A" && ts == "" {
            line = $0; sub(/\r$/, "", line)
            if (match(line, /^\[[^]]+\]/)) ts = substr(line, RSTART+1, RLENGTH-2)
            split(line, f, " ")
            if (f[4] != "") cip = f[4]
        }
        sec == "B" {
            line = $0; sub(/\r$/, "", line)
            if (req_line == "" && line ~ /^[A-Z]+[[:space:]]+/) {
                req_line = line
            } else if (host == "" && tolower(line) ~ /^host:[[:space:]]*/) {
                sub(/^[^:]*:[[:space:]]*/, "", line)
                host = line
            }
        }
        sec == "F" && status == "" {
            line = $0; sub(/\r$/, "", line)
            if (line ~ /^HTTP\/[0-9.]+[[:space:]]+[0-9]{3}/) {
                split(line, f, " ")
                status = f[2]
            }
        }
        sec == "H" {
            line = $0; sub(/\r$/, "", line)
            if (line != "") det = (det == "" ? line : det "\n" line)
        }
        END {
            if (host != "") {
                printf "HOST=%s\n", host
                printf "TS=%s\n", ts
                printf "CIP=%s\n", cip
                printf "REQ=%s\n", req_line
                printf "STATUS=%s\n", status
                printf "---DETECTIONS---\n%s", det
            }
        }
    ')" || {
        echo "WARNING: Failed to read audit log: ${LOG}" >&2
        continue
    }

    [[ -z "$PARSED" ]] && continue
    READABLE_LOGS=$((READABLE_LOGS + 1))

    RAW_HOST="${PARSED#HOST=}"
    RAW_HOST="${RAW_HOST%%$'\n'*}"
    REQUEST_HOST="$(normalize_host "$RAW_HOST")"

    [[ -z "$REQUEST_HOST" || "$REQUEST_HOST" != "$DOMAIN" ]] && continue
    MATCHED_DOMAIN_LOGS=$((MATCHED_DOMAIN_LOGS + 1))

    HEADER_PART="${PARSED%%$'\n---DETECTIONS---'*}"
    DETECTIONS="${PARSED#*$'\n---DETECTIONS---'$'\n'}"
    [[ "$DETECTIONS" == "$PARSED" || -z "$DETECTIONS" ]] && continue

    TS="$(awk -F= '/^TS=/{sub(/^TS=/,""); print; exit}' <<<"$HEADER_PART")"
    CIP="$(awk -F= '/^CIP=/{sub(/^CIP=/,""); print; exit}' <<<"$HEADER_PART")"
    REQ="$(awk -F= '/^REQ=/{sub(/^REQ=/,""); print; exit}' <<<"$HEADER_PART")"
    STATUS="$(awk -F= '/^STATUS=/{sub(/^STATUS=/,""); print; exit}' <<<"$HEADER_PART")"

    METHOD="${REQ%% *}"
    REST="${REQ#* }"
    URI="${REST%% *}"
    URI_PATH="${URI%%\?*}"

    BREBES_WAF=""
    CRS=""
    OTHER_RULES=""
    HAS_DETECTION=false

    while IFS= read -r DETECTION_LINE; do
        [[ -z "$DETECTION_LINE" ]] && continue

        if [[ "$DETECTION_LINE" == *'BREBES-WAF'* ]]; then
            CATEGORY="BREBES-WAF"
            BREBES_WAF+="${DETECTION_LINE}"$'\n'
            BREBES_WAF_COUNT=$((BREBES_WAF_COUNT + 1))
            HAS_DETECTION=true
        elif [[ "$DETECTION_LINE" == *'OWASP_CRS/'* ||
                "$DETECTION_LINE" == *'owasp-crs'* ||
                "$DETECTION_LINE" =~ REQUEST-[A-Z0-9_-]+\.conf ]]; then
            CATEGORY="OWASP CRS"
            CRS+="${DETECTION_LINE}"$'\n'
            CRS_COUNT=$((CRS_COUNT + 1))
            HAS_DETECTION=true
        elif [[ "$DETECTION_LINE" =~ \[id[[:space:]]\"[0-9]+\"\] ]]; then
            CATEGORY="Other ModSecurity"
            OTHER_RULES+="${DETECTION_LINE}"$'\n'
            OTHER_RULE_COUNT=$((OTHER_RULE_COUNT + 1))
            HAS_DETECTION=true
        else
            continue
        fi

        if [[ "$DETECTION_LINE" =~ \[id[[:space:]]\"([0-9]+)\"\] ]]; then
            RULE_ID="${BASH_REMATCH[1]}"
            RULE_ID_COUNTS["$RULE_ID"]=$(( ${RULE_ID_COUNTS["$RULE_ID"]:-0} + 1 ))

            if [[ -n "${RULE_ID_CATEGORIES[$RULE_ID]:-}" ]]; then
                case "|${RULE_ID_CATEGORIES[$RULE_ID]}|" in
                    *"|${CATEGORY}|"*) ;;
                    *) RULE_ID_CATEGORIES["$RULE_ID"]+=", ${CATEGORY}" ;;
                esac
            else
                RULE_ID_CATEGORIES["$RULE_ID"]="$CATEGORY"
            fi

            if [[ -z "${RULE_ID_MESSAGES[$RULE_ID]:-}" && "$DETECTION_LINE" =~ \[msg[[:space:]]\"([^\"]+)\"\] ]]; then
                RULE_ID_MESSAGES["$RULE_ID"]="${BASH_REMATCH[1]}"
            fi
        else
            UNCLASSIFIED_ID_COUNT=$((UNCLASSIFIED_ID_COUNT + 1))
        fi
    done <<<"$DETECTIONS"

    [[ "$HAS_DETECTION" == false ]] && continue
    DETECTION_LOGS=$((DETECTION_LOGS + 1))

    [[ -n "$CIP" ]] && CLIENT_IP_COUNTS["$CIP"]=$(( ${CLIENT_IP_COUNTS["$CIP"]:-0} + 1 ))
    [[ -n "$URI_PATH" ]] && URI_COUNTS["${METHOD:-?} ${URI_PATH}"]=$(( ${URI_COUNTS["${METHOD:-?} ${URI_PATH}"]:-0} + 1 ))

    if [[ "$SUMMARY_ONLY" == false ]]; then
        echo "============================================================"
        echo " Log File  : ${LOG}"
        echo " Time      : ${TS:-N/A} | Client IP: ${CIP:-N/A} | Status: ${STATUS:-N/A}"
        echo " Request   : ${METHOD:-N/A} ${URI:-N/A}"
        echo " Domain    : ${REQUEST_HOST}"
        echo "============================================================"

        if [[ -n "$BREBES_WAF" ]]; then
            echo
            echo "===== BREBES-WAF ====="
            printf '%s' "$BREBES_WAF"
        fi

        if [[ -n "$CRS" ]]; then
            echo
            echo "===== OWASP CRS ====="
            printf '%s' "$CRS"
        fi

        if [[ -n "$OTHER_RULES" ]]; then
            echo
            echo "===== OTHER MODSECURITY RULES ====="
            printf '%s' "$OTHER_RULES"
        fi

        echo
    fi
done

# =============================================================================
# Summary
# =============================================================================

echo "============================================================"
echo " Detection Analysis Summary"
echo "============================================================"
echo
echo "Domain                       : ${DOMAIN}"
echo "Date                         : ${DATE}"
echo "Total audit log files        : ${TOTAL_LOGS}"
echo "Readable audit log files     : ${READABLE_LOGS}"
echo "Domain matched audit logs    : ${MATCHED_DOMAIN_LOGS}"
echo "Logs containing detections   : ${DETECTION_LOGS}"
echo "BREBES-WAF detection events  : ${BREBES_WAF_COUNT}"
echo "OWASP CRS detection events   : ${CRS_COUNT}"
echo "Other ModSecurity events     : ${OTHER_RULE_COUNT}"
echo "Rule events without ID       : ${UNCLASSIFIED_ID_COUNT}"
echo

# Rule ID summary sorted by highest event count.
echo "============================================================"
echo " Rule ID Summary (sorted by event count)"
echo "============================================================"

if [[ "${#RULE_ID_COUNTS[@]}" -eq 0 ]]; then
    echo "No Rule ID events found."
else
    printf '%-10s %-8s %-20s %s\n' "RULE ID" "COUNT" "CATEGORY" "MESSAGE"
    printf '%-10s %-8s %-20s %s\n' "----------" "--------" "--------------------" "-------"

    while IFS=$'\t' read -r COUNT RULE_ID; do
        printf '%-10s %-8s %-20s %s\n' \
            "$RULE_ID" \
            "$COUNT" \
            "${RULE_ID_CATEGORIES[$RULE_ID]}" \
            "${RULE_ID_MESSAGES[$RULE_ID]:-N/A}"
    done < <(
        for id in "${!RULE_ID_COUNTS[@]}"; do
            printf '%d\t%s\n' "${RULE_ID_COUNTS[$id]}" "$id"
        done | sort -k1,1nr -k2,2n
    )
fi

echo
echo "============================================================"
echo " Top Client IPs (by detection logs)"
echo "============================================================"
if [[ "${#CLIENT_IP_COUNTS[@]}" -eq 0 ]]; then
    echo "No client IP data available."
else
    printf '%-8s %s\n' "LOGS" "CLIENT IP"
    printf '%-8s %s\n' "--------" "---------"
    for ip in "${!CLIENT_IP_COUNTS[@]}"; do
        printf '%d\t%s\n' "${CLIENT_IP_COUNTS[$ip]}" "$ip"
    done | sort -k1,1nr | head -n 10 | while IFS=$'\t' read -r cnt ip; do
        printf '%-8s %s\n' "$cnt" "$ip"
    done
fi

echo
echo "============================================================"
echo " Top Targeted Endpoints (by detection logs)"
echo "============================================================"
if [[ "${#URI_COUNTS[@]}" -eq 0 ]]; then
    echo "No endpoint data available."
else
    printf '%-8s %s\n' "LOGS" "METHOD & URI"
    printf '%-8s %s\n' "--------" "------------"
    for u in "${!URI_COUNTS[@]}"; do
        printf '%d\t%s\n' "${URI_COUNTS[$u]}" "$u"
    done | sort -k1,1nr | head -n 10 | while IFS=$'\t' read -r cnt u; do
        printf '%-8s %s\n' "$cnt" "$u"
    done
fi

echo

if [[ "$DETECTION_LOGS" -eq 0 ]]; then
    echo "No BREBES-WAF/OWASP CRS/other ModSecurity rule detection found."
fi

echo "============================================================"
echo " Detection Analysis Completed"
echo "============================================================"
echo

exit 0