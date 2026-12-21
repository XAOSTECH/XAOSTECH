#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/../.." && pwd)
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/xaostech-d1-migrations.XXXXXX")

trap 'rm -rf -- "$WORK_DIR"' EXIT

export WRANGLER_CACHE_DIR="$WORK_DIR/wrangler-cache"
export WRANGLER_LOG_PATH="$WORK_DIR/wrangler-logs"
export WRANGLER_WRITE_LOGS=false
export WRANGLER_SEND_METRICS=false
export CLOUDFLARE_METRICS_DISABLED=true

WRANGLER=(npx --yes wrangler@latest)

DATABASES=()
ALL_DATABASES=false
LIST_ONLY=false
DRY_RUN=false
FORCE=false
DO_LOGIN=false
DEVICE_LOGIN=false
ACCOUNT_ID_ARG=""
LAST_DATABASE=""

declare -A MIGRATION_DIR_OVERRIDES=()

declare -A MIGRATION_DIRS=(
    ["account-db"]="$ROOT_DIR/data.xaostech.io/migrations/account"
    ["blog-db"]="$ROOT_DIR/data.xaostech.io/migrations/blog"
    ["learning-db"]="$ROOT_DIR/data.xaostech.io/migrations/learning"
    ["art-db"]="$ROOT_DIR/data.xaostech.io/migrations/art"
    ["data-db"]="$ROOT_DIR/data.xaostech.io/migrations/data"
    ["api-db"]="$ROOT_DIR/api.xaostech.io/migrations"
    ["payments-db"]="$ROOT_DIR/payments.xaostech.io/migrations"
)

declare -A MIGRATION_BINDINGS=(
    ["account-db"]="ACCOUNT_DB"
    ["blog-db"]="BLOG_DB"
    ["learning-db"]="LEARNING_DB"
    ["art-db"]="ART_DB"
    ["data-db"]="DB"
    ["api-db"]="DB"
    ["payments-db"]="DB"
)

usage() {
    cat <<'EOF'
Usage: shared/scripts/migrate-d1.sh [options]

Use the latest Wrangler release ephemerally and the existing Wrangler login.

Options:
  --database NAME        Select a D1 database; repeat for multiple databases
  --dir DIR              Override the migration directory for the previous --database
  --migration-dir DIR    Alias for --dir
  --all                  Apply migrations for all known local database targets
  --list                 List remote D1 databases and known local migration targets
  --dry-run              Show unapplied migrations without applying them
  --force, -y            Apply migrations without confirmation
  --account-id ID        Select a Cloudflare account ID
  --login                Log in with Wrangler before migration operations
  --device               Use device authorisation with --login
  -h, --help             Show this help

Examples:
  shared/scripts/migrate-d1.sh --database account-db
  shared/scripts/migrate-d1.sh --database account-db --database blog-db --dry-run
  shared/scripts/migrate-d1.sh --database account-db --dir data.xaostech.io/migrations/account
  shared/scripts/migrate-d1.sh --all --force
  shared/scripts/migrate-d1.sh --login --device
EOF
}

die() {
    echo "Error: $*" >&2
    exit 1
}

require_argument() {
    if [[ $# -lt 2 || "$2" == --* ]]; then
        die "Missing argument for $1"
    fi
}

resolve_directory() {
    local directory="$1"

    if [[ "$directory" = /* ]]; then
        cd "$directory" 2>/dev/null && pwd -P
    elif [[ -d "$ROOT_DIR/$directory" ]]; then
        cd "$ROOT_DIR/$directory" && pwd -P
    elif [[ -d "$directory" ]]; then
        cd "$directory" && pwd -P
    else
        return 1
    fi
}

trim_unique_sorted() {
    printf '%s\n' "$@" | sed '/^$/d' | sort -u
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --database)
            require_argument "$@"
            DATABASES+=("$2")
            LAST_DATABASE="$2"
            shift 2
            ;;
        --dir | --migration-dir)
            require_argument "$@"
            [[ -n "$LAST_DATABASE" ]] || die "$1 requires a preceding --database"
            resolved_dir=$(resolve_directory "$2") || die "Migration directory not found: $2"
            MIGRATION_DIR_OVERRIDES["$LAST_DATABASE"]="$resolved_dir"
            shift 2
            ;;
        --all)
            ALL_DATABASES=true
            shift
            ;;
        --list)
            LIST_ONLY=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --force | -y)
            FORCE=true
            shift
            ;;
        --account-id)
            require_argument "$@"
            ACCOUNT_ID_ARG="$2"
            shift 2
            ;;
        --login)
            DO_LOGIN=true
            shift
            ;;
        --device)
            DEVICE_LOGIN=true
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
done

if [[ "$DEVICE_LOGIN" == true && "$DO_LOGIN" != true ]]; then
    die "--device requires --login"
fi

if [[ "$DO_LOGIN" == true ]]; then
    if [[ "$DEVICE_LOGIN" == true ]]; then
        "${WRANGLER[@]}" login --device
    else
        "${WRANGLER[@]}" login
    fi
fi

WHOAMI_JSON="$WORK_DIR/whoami.json"
if ! "${WRANGLER[@]}" whoami --json >"$WHOAMI_JSON"; then
    die "Wrangler authentication is missing or invalid. Re-run with --login."
fi

if [[ -n "$ACCOUNT_ID_ARG" ]]; then
    ACCOUNT_ID="$ACCOUNT_ID_ARG"
elif [[ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ]]; then
    ACCOUNT_ID="$CLOUDFLARE_ACCOUNT_ID"
else
    ACCOUNT_ROWS="$WORK_DIR/accounts.tsv"
    node - "$WHOAMI_JSON" >"$ACCOUNT_ROWS" <<'NODE'
const fs = require("fs");

const input = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const accounts = Array.isArray(input.accounts)
    ? input.accounts
    : Array.isArray(input.result?.accounts)
        ? input.result.accounts
        : [];

for (const account of accounts) {
    const id = account.id || account.uuid || "";
    const name = account.name || "";
    if (id) {
        console.log(`${id}\t${name}`);
    }
}
NODE

    mapfile -t ACCOUNT_ROWS_ARRAY <"$ACCOUNT_ROWS"
    if [[ ${#ACCOUNT_ROWS_ARRAY[@]} -eq 0 ]]; then
        die "No Cloudflare account was returned by Wrangler. Re-run with --account-id or grant account-read access."
    elif [[ ${#ACCOUNT_ROWS_ARRAY[@]} -eq 1 ]]; then
        IFS=$'\t' read -r ACCOUNT_ID ACCOUNT_NAME <<<"${ACCOUNT_ROWS_ARRAY[0]}"
    elif [[ -t 0 && -t 1 ]]; then
        echo "Select a Cloudflare account:"
        PS3="Account number: "
        select account_row in "${ACCOUNT_ROWS_ARRAY[@]}"; do
            if [[ -n "${account_row:-}" ]]; then
                IFS=$'\t' read -r ACCOUNT_ID ACCOUNT_NAME <<<"$account_row"
                break
            fi
        done
    else
        echo "Multiple Cloudflare accounts were returned:" >&2
        cat "$ACCOUNT_ROWS" >&2
        die "Select one with --account-id or CLOUDFLARE_ACCOUNT_ID."
    fi
fi

export CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID"

if [[ -n "${ACCOUNT_NAME:-}" ]]; then
    echo "Using Cloudflare account: $ACCOUNT_NAME ($ACCOUNT_ID)"
else
    echo "Using Cloudflare account: $ACCOUNT_ID"
fi

D1_JSON="$WORK_DIR/d1-databases.json"
if ! "${WRANGLER[@]}" d1 list --json >"$D1_JSON"; then
    die "Could not list remote D1 databases."
fi

D1_ROWS="$WORK_DIR/d1-databases.tsv"
node - "$D1_JSON" >"$D1_ROWS" <<'NODE'
const fs = require("fs");

const input = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
const databases = Array.isArray(input)
    ? input
    : Array.isArray(input.result)
        ? input.result
        : Array.isArray(input.databases)
            ? input.databases
            : [];

for (const database of databases) {
    const name = database.name || database.database_name || "";
    const uuid = database.uuid || database.id || database.database_id || "";
    if (name && uuid) {
        console.log(`${name}\t${uuid}`);
    }
}
NODE

declare -A REMOTE_DATABASE_IDS=()
while IFS=$'\t' read -r database_name database_uuid; do
    [[ -n "$database_name" ]] || continue
    REMOTE_DATABASE_IDS["$database_name"]="$database_uuid"
done <"$D1_ROWS"

AVAILABLE_DATABASES=()
for database_name in $(trim_unique_sorted "${!MIGRATION_DIRS[@]}"); do
    migration_directory="${MIGRATION_DIR_OVERRIDES[$database_name]:-${MIGRATION_DIRS[$database_name]}}"
    if [[ -n "${REMOTE_DATABASE_IDS[$database_name]:-}" && -d "$migration_directory" ]]; then
        AVAILABLE_DATABASES+=("$database_name")
    fi
done

if [[ "$ALL_DATABASES" == true ]]; then
    DATABASES=("${AVAILABLE_DATABASES[@]}")
fi

if [[ ${#DATABASES[@]} -eq 0 && "$LIST_ONLY" != true && -t 0 && -t 1 ]]; then
    if [[ ${#AVAILABLE_DATABASES[@]} -eq 0 ]]; then
        die "No known database migration targets were found remotely and locally."
    fi

    echo "Available D1 migration targets:"
    for i in "${!AVAILABLE_DATABASES[@]}"; do
        database_name="${AVAILABLE_DATABASES[$i]}"
        migration_directory="${MIGRATION_DIR_OVERRIDES[$database_name]:-${MIGRATION_DIRS[$database_name]}}"
        migration_count=$(find "$migration_directory" -maxdepth 1 -type f -name '*.sql' | wc -l)
        printf '  %d) %s (%d SQL migration file(s))\n' "$((i + 1))" "$database_name" "$migration_count"
    done

    read -r -p "Select names or numbers, separated by commas or spaces (or all): " selection
    [[ -n "$selection" ]] || die "No databases selected."
    selection="${selection//,/ }"

    for selection_item in $selection; do
        if [[ "$selection_item" == "all" ]]; then
            DATABASES=("${AVAILABLE_DATABASES[@]}")
            break
        elif [[ "$selection_item" =~ ^[0-9]+$ ]] \
            && ((selection_item >= 1 && selection_item <= ${#AVAILABLE_DATABASES[@]})); then
            DATABASES+=("${AVAILABLE_DATABASES[$((selection_item - 1))]}")
        elif [[ -n "${REMOTE_DATABASE_IDS[$selection_item]:-}"
            && -d "${MIGRATION_DIR_OVERRIDES[$selection_item]:-${MIGRATION_DIRS[$selection_item]:-}}" ]]; then
            DATABASES+=("$selection_item")
        else
            die "Unknown database selection: $selection_item"
        fi
    done
fi

if [[ ${#DATABASES[@]} -eq 0 && "$LIST_ONLY" == true ]]; then
    echo "Remote D1 databases:"
    if [[ ${#REMOTE_DATABASE_IDS[@]} -eq 0 ]]; then
        echo "  none"
    else
        for database_name in $(trim_unique_sorted "${!REMOTE_DATABASE_IDS[@]}"); do
            echo "  $database_name: ${REMOTE_DATABASE_IDS[$database_name]}"
        done
    fi

    echo ""
    echo "Known local migration targets:"
    found_target=false
    for database_name in $(trim_unique_sorted "${!MIGRATION_DIRS[@]}"); do
        migration_directory="${MIGRATION_DIR_OVERRIDES[$database_name]:-${MIGRATION_DIRS[$database_name]}}"
        if [[ -d "$migration_directory" ]]; then
            found_target=true
            migration_count=$(find "$migration_directory" -maxdepth 1 -type f -name '*.sql' | wc -l)
            printf '  %s: %s (%d SQL migration file(s))\n' "$database_name" "$migration_directory" "$migration_count"
        fi
    done
    [[ "$found_target" == true ]] || echo "  none"
    exit 0
fi

if [[ ${#DATABASES[@]} -eq 0 && "$LIST_ONLY" != true ]]; then
    if [[ -t 0 && -t 1 ]]; then
        die "No databases selected."
    fi
    die "No databases specified. Use --database NAME or --all."
fi

if [[ "$LIST_ONLY" == true && ${#DATABASES[@]} -gt 0 ]]; then
    for database_name in $(trim_unique_sorted "${DATABASES[@]}"); do
        echo "$database_name:"
        migration_directory="${MIGRATION_DIR_OVERRIDES[$database_name]:-${MIGRATION_DIRS[$database_name]:-}}"
        if [[ -n "$migration_directory" && -d "$migration_directory" ]]; then
            find "$migration_directory" -maxdepth 1 -type f -name '*.sql' -printf '  %f\n' | sort
        else
            echo "  No known migration directory."
        fi
    done
    exit 0
fi

mapfile -t DATABASES < <(trim_unique_sorted "${DATABASES[@]}")

for database_name in "${DATABASES[@]}"; do
    migration_directory="${MIGRATION_DIR_OVERRIDES[$database_name]:-${MIGRATION_DIRS[$database_name]:-}}"
    [[ -n "$migration_directory" ]] || die "No migration directory is known for $database_name."
    [[ -d "$migration_directory" ]] || die "Migration directory not found for $database_name: $migration_directory"
    [[ -n "${REMOTE_DATABASE_IDS[$database_name]:-}" ]] || die "Remote D1 database not found: $database_name"

    sql_count=$(find "$migration_directory" -maxdepth 1 -type f -name '*.sql' | wc -l)
    [[ "$sql_count" -gt 0 ]] || die "No SQL migration files found in $migration_directory"

    binding="${MIGRATION_BINDINGS[$database_name]:-DB}"
    database_uuid="${REMOTE_DATABASE_IDS[$database_name]}"
    escaped_directory="${migration_directory//\\/\\\\}"
    escaped_directory="${escaped_directory//\"/\\\"}"

    temp_config="$WORK_DIR/${database_name}.toml"
    cat >"$temp_config" <<EOF
name = "xaostech-d1-migration"
compatibility_date = "2025-12-31"

[env.production]
name = "xaostech-d1-migration"

[[env.production.d1_databases]]
binding = "$binding"
database_name = "$database_name"
database_id = "$database_uuid"
migrations_dir = "$escaped_directory"
EOF

    echo ""
    echo "D1 database: $database_name"
    echo "Migration directory: $migration_directory"

    "${WRANGLER[@]}" d1 migrations list "$database_name" \
        --remote \
        --env production \
        --config "$temp_config"

    if [[ "$DRY_RUN" == true ]]; then
        continue
    fi

    apply_arguments=()
    if [[ "$FORCE" == true ]]; then
        apply_arguments+=(--force)
    fi

    "${WRANGLER[@]}" d1 migrations apply "$database_name" \
        --remote \
        --env production \
        --config "$temp_config" \
        "${apply_arguments[@]}"
done
