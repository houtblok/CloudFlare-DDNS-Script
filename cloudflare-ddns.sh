#!/bin/bash

# ==========================================
# Cloudflare Dynamic DNS Updater
# ==========================================

set -u

CONFIG="/etc/cloudflare-ddns.conf"

# Check configuration
if [ ! -f "$CONFIG" ]; then
    echo "ERROR: Configuration file not found: $CONFIG"
    exit 1
fi

# Load configuration
source "$CONFIG"

# Check required variables
if [ -z "${API_TOKEN:-}" ]; then
    echo "ERROR: API_TOKEN is not configured."
    exit 1
fi

if [ "${#RECORDS[@]}" -eq 0 ]; then
    echo "ERROR: No DNS records configured."
    exit 1
fi

# Where the Zone IDs and Record IDs are stored between runs.
# Can be overridden in the configuration file.
CACHE_FILE="${CACHE_FILE:-/var/lib/cloudflare-ddns/ids.cache}"

API="https://api.cloudflare.com/client/v4"

# ------------------------------------------
# ID cache
# ------------------------------------------
# File format, one entry per line:
#   zone   <zone name>   <zone id>
#   record <record name> <record id>

declare -A ZONE_IDS=()
declare -A RECORD_IDS=()
CACHE_CHANGED=0

is_valid_id() {
    [[ "$1" =~ ^[0-9a-fA-F]{32}$ ]]
}

load_cache() {
    [ -f "$CACHE_FILE" ] || return 0

    local kind name id
    while read -r kind name id; do
        is_valid_id "${id:-}" || continue
        case "$kind" in
            zone)   ZONE_IDS["$name"]="$id" ;;
            record) RECORD_IDS["$name"]="$id" ;;
        esac
    done < "$CACHE_FILE"
}

save_cache() {
    [ "$CACHE_CHANGED" -eq 1 ] || return 0

    local dir tmp name
    dir=$(dirname "$CACHE_FILE")

    if ! mkdir -p "$dir" 2>/dev/null; then
        echo "WARNING: Could not create cache directory: $dir"
        return 1
    fi

    if ! tmp=$(mktemp "$dir/.ids.cache.XXXXXX" 2>/dev/null); then
        echo "WARNING: Could not write cache file: $CACHE_FILE"
        return 1
    fi

    {
        for name in "${!ZONE_IDS[@]}"; do
            echo "zone $name ${ZONE_IDS[$name]}"
        done
        for name in "${!RECORD_IDS[@]}"; do
            echo "record $name ${RECORD_IDS[$name]}"
        done
    } > "$tmp"

    chmod 600 "$tmp"
    mv -f "$tmp" "$CACHE_FILE"
}

# ------------------------------------------
# Cloudflare lookups (only used on a cache miss)
# ------------------------------------------

cf_get() {
    curl -fsS --max-time 10 \
        -H "Authorization: Bearer $API_TOKEN" \
        -H "Content-Type: application/json" \
        "$API/$1"
}

# Prints the Zone ID for a zone name, from the cache or the API
get_zone_id() {
    local zone_name="$1" zone_id

    if [ -n "${ZONE_IDS[$zone_name]:-}" ]; then
        echo "${ZONE_IDS[$zone_name]}"
        return 0
    fi

    zone_id=$(cf_get "zones?name=$zone_name" | jq -r '.result[0].id // empty')
    is_valid_id "$zone_id" || return 1

    echo "$zone_id"
}

# Prints the Record ID for an A record, looked up through the API
lookup_record_id() {
    local zone_id="$1" record_name="$2" record_id

    record_id=$(cf_get "zones/$zone_id/dns_records?type=A&name=$record_name" | jq -r '.result[0].id // empty')
    is_valid_id "$record_id" || return 1

    echo "$record_id"
}

forget_record() {
    unset 'RECORD_IDS[$1]'
    CACHE_CHANGED=1
}

forget_zone() {
    unset 'ZONE_IDS[$1]'
    CACHE_CHANGED=1
}

# ------------------------------------------
# Main
# ------------------------------------------

load_cache

# Remove cached records that are no longer configured
declare -A CONFIGURED=()
for RECORD_NAME in "${RECORDS[@]}"; do
    CONFIGURED["$RECORD_NAME"]=1
done
for RECORD_NAME in "${!RECORD_IDS[@]}"; do
    [ -n "${CONFIGURED[$RECORD_NAME]:-}" ] || forget_record "$RECORD_NAME"
done

# Get current public IPv4 address
CURRENT_IP=$(curl -4 -fsS --max-time 10 https://api.ipify.org)

if [ -z "$CURRENT_IP" ]; then
    echo "ERROR: Could not determine public IP."
    exit 1
fi

# Basic IPv4 validation
if ! [[ "$CURRENT_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: Invalid public IP returned: $CURRENT_IP"
    exit 1
fi

echo "Current public IP: $CURRENT_IP"
echo

# Process every configured DNS record
for RECORD_NAME in "${RECORDS[@]}"; do

    echo "Checking $RECORD_NAME..."

    # Determine Cloudflare zone
    ZONE_NAME=$(echo "$RECORD_NAME" | awk -F. '{print $(NF-1)"."$NF}')

    if [ -z "$ZONE_NAME" ]; then
        echo "ERROR: Could not determine zone for $RECORD_NAME"
        echo
        continue
    fi

    RECORD_RESPONSE=""

    # Two attempts: the first may use cached IDs; if those turn out to be
    # stale (e.g. the record was deleted and recreated), they are dropped
    # and looked up again from the API.
    for ATTEMPT in 1 2; do
        FROM_CACHE=0
        [ -n "${RECORD_IDS[$RECORD_NAME]:-}" ] && [ -n "${ZONE_IDS[$ZONE_NAME]:-}" ] && FROM_CACHE=1

        # Find Cloudflare Zone ID
        if ! ZONE_ID=$(get_zone_id "$ZONE_NAME"); then
            echo "ERROR: Could not find Cloudflare zone: $ZONE_NAME"
            break
        fi
        if [ "${ZONE_IDS[$ZONE_NAME]:-}" != "$ZONE_ID" ]; then
            ZONE_IDS["$ZONE_NAME"]="$ZONE_ID"
            CACHE_CHANGED=1
        fi

        # Find the DNS Record ID
        RECORD_ID="${RECORD_IDS[$RECORD_NAME]:-}"
        if [ -z "$RECORD_ID" ]; then
            if ! RECORD_ID=$(lookup_record_id "$ZONE_ID" "$RECORD_NAME"); then
                echo "ERROR: DNS record not found: $RECORD_NAME"
                break
            fi
            RECORD_IDS["$RECORD_NAME"]="$RECORD_ID"
            CACHE_CHANGED=1
        fi

        # Fetch the record directly by its ID
        RECORD_RESPONSE=$(cf_get "zones/$ZONE_ID/dns_records/$RECORD_ID" 2>/dev/null)

        if [ "$(echo "$RECORD_RESPONSE" | jq -r '.success // false' 2>/dev/null)" = "true" ]; then
            break
        fi

        RECORD_RESPONSE=""

        if [ "$FROM_CACHE" -eq 1 ] && [ "$ATTEMPT" -eq 1 ]; then
            echo "Cached IDs for $RECORD_NAME are no longer valid, looking them up again..."
            forget_record "$RECORD_NAME"
            forget_zone "$ZONE_NAME"
            continue
        fi

        echo "ERROR: Could not fetch DNS record: $RECORD_NAME"
        break
    done

    if [ -z "$RECORD_RESPONSE" ]; then
        echo
        continue
    fi

    DNS_IP=$(echo "$RECORD_RESPONSE" | jq -r '.result.content')

    echo "Cloudflare IP: $DNS_IP"

    # Nothing to update
    if [ "$CURRENT_IP" = "$DNS_IP" ]; then
        echo "IP has not changed."
        echo
        continue
    fi

    echo "IP changed!"
    echo "Updating $RECORD_NAME: $DNS_IP -> $CURRENT_IP"

    # Update DNS record
    UPDATE_RESPONSE=$(curl -fsS --max-time 10 -X PUT \
        -H "Authorization: Bearer $API_TOKEN" \
        -H "Content-Type: application/json" \
        --data "{
            \"type\": \"A\",
            \"name\": \"$RECORD_NAME\",
            \"content\": \"$CURRENT_IP\",
            \"ttl\": 1,
            \"proxied\": true
        }" \
        "$API/zones/$ZONE_ID/dns_records/$RECORD_ID")

    SUCCESS=$(echo "$UPDATE_RESPONSE" | jq -r '.success')

    if [ "$SUCCESS" = "true" ]; then
        echo "Successfully updated $RECORD_NAME to $CURRENT_IP"
    else
        echo "ERROR: Cloudflare update failed for $RECORD_NAME"
        echo "$UPDATE_RESPONSE"
    fi

    echo
done

save_cache
