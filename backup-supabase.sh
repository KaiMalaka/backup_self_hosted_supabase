#!/bin/bash
set -euo pipefail

###############################################################################
# This script automates the process of backing up a self hosted Supabase
# instance, including the database and storage.
###############################################################################

error() { printf '\033[1;31mERROR\033[0m: %b\n' "$1"; printf '%s ERROR: %s\n' "$(date +%Y-%m-%d\ %H:%M:%S)" "$1" >> "$LOG_FILE"; exit 1;}
print_info() { printf '\033[1;33mINFO\033[0m: %b\n' "$1"; printf '%s INFO: %s\n' "$(date +%Y-%m-%d\ %H:%M:%S)" "$1" >> "$LOG_FILE";}

############################### Configuration #################################
# Folder where the backups are stored
BACKUP_DIR=""
# location of the docker compose file for the supabase instance
SUPABASE_LOCATION=""
# name of the pooler container (check with `docker ps`)
SUPABASE_POOLER_CONTAINER_NAME="supabase-pooler"
# major version of the Supabase CLI that creates the dumps (run with npx).
# The CLI announces that version 4 removes the --db-url option this script uses.
SUPABASE_CLI_VERSION="3"
# Optional SQL file that is appended to the schema backup. `supabase db dump` does not include
# Supabase's internal schemas (auth, storage, ...), so changes your migrations make to them have
# to be added here manually. If the file does not exist, nothing is appended.
INTERNAL_SCHEMA_CHANGES_FILE="$SUPABASE_LOCATION/internal_schema_changes.sql"

# the other configurations can stay the same

# File to write logs in. can be checked in case something failed
LOG_FILE="$BACKUP_DIR/backup_log.txt"

DATE=$(date +%Y-%m-%d_%H%M)
BACKUP_FOLDER_NAME="supabase_backup_$DATE"

# make sure to have matching names here and in restore script
DB_BACKUP_NAME_ROLES="supabase_roles_backup_$DATE"
DB_BACKUP_NAME_SCHEMA="supabase_schema_backup_$DATE"
DB_BACKUP_NAME_DATA="supabase_data_backup_$DATE"
DB_BACKUP_NAME_MIGRATIONS="supabase_migrations_backup_$DATE"
STORAGE_BACKUP_NAME="supabase_storage_backup_$DATE.tar.gz"
FUNCTIONS_BACKUP_NAME="supabase_functions_backup_$DATE.tar.gz"
ENV_BACKUP_NAME="supabase_env_backup_$DATE.env"
###############################################################################

if [ -z "$BACKUP_DIR" ] || [ -z "$SUPABASE_LOCATION" ]; then
    printf '\033[1;31mERROR\033[0m: %s\n' "Set BACKUP_DIR and SUPABASE_LOCATION at the top of $0"
    exit 1
fi
if [ ! -f "$SUPABASE_LOCATION/.env" ]; then
    printf '\033[1;31mERROR\033[0m: %s\n' "No .env file found in $SUPABASE_LOCATION"
    exit 1
fi

# Run the Supabase CLI with its own empty state directory. The CLI stores telemetry state in
# ~/.supabase/telemetry.json and rewrites it without truncating it, so two runs at the same time can
# corrupt the file. After that every supabase command fails with a JSON parse error.
supabase_cli() {
    local home rc=0
    home="$(mktemp -d)" || return 1
    SUPABASE_HOME="$home" SUPABASE_TELEMETRY_DISABLED=1 DO_NOT_TRACK=1 npx --yes "supabase@$SUPABASE_CLI_VERSION" "$@" || rc=$?
    rm -rf "$home"
    return "$rc"
}

# env_value <name>: value of <name> in the instance's .env. The file is read, not sourced, because
# Docker's .env format allows values (such as `Default Organization`) that are not valid bash.
env_value() {
    local line
    line="$(grep -E "^$1=" "$SUPABASE_LOCATION/.env" | tail -n 1 | tr -d '\r' || true)"
    line="${line#*=}"
    case "$line" in
        \"*\") line="${line#\"}"; line="${line%\"}" ;;
        \'*\') line="${line#\'}"; line="${line%\'}" ;;
        *) line="${line%% #*}" ;;
    esac
    printf '%s' "$line"
}

# urlencode <text>: percent-encode everything except unreserved characters, for use in a URL
urlencode() {
    local LC_ALL=C s="$1" out="" c i
    for (( i = 0; i < ${#s}; i++ )); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
        esac
    done
    printf '%s' "$out"
}

# read the values needed to access the supabase database
POOLER_TENANT_ID="$(env_value POOLER_TENANT_ID)"
POSTGRES_PASSWORD="$(env_value POSTGRES_PASSWORD)"
POSTGRES_PORT="$(env_value POSTGRES_PORT)"
POSTGRES_DB="$(env_value POSTGRES_DB)"
for VAR in POOLER_TENANT_ID POSTGRES_PASSWORD POSTGRES_PORT POSTGRES_DB; do
    if [ -z "${!VAR}" ]; then
        printf '\033[1;31mERROR\033[0m: %s\n' "$VAR is not set in $SUPABASE_LOCATION/.env"
        exit 1
    fi
done
DB_URL="postgres://postgres.$POOLER_TENANT_ID:$(urlencode "$POSTGRES_PASSWORD")@localhost:$POSTGRES_PORT/$POSTGRES_DB?sslmode=disable"

mkdir -p "$BACKUP_DIR/$BACKUP_FOLDER_NAME"
touch "$LOG_FILE"
echo "" >> "$LOG_FILE"
print_info "Backup started"

cd "$SUPABASE_LOCATION"
docker compose up -d
echo "Waiting for pooler to be ready..."
WAITED=0
until [ "$(docker inspect -f '{{.State.Health.Status}}' "$SUPABASE_POOLER_CONTAINER_NAME" 2>/dev/null)" = "healthy" ]; do
    WAITED=$((WAITED + 1))
    [ "$WAITED" -le 300 ] || error "Container '$SUPABASE_POOLER_CONTAINER_NAME' was not healthy after 300 seconds"
    sleep 1
done

###################### Backup roles #######################
if ! supabase_cli db dump --db-url "$DB_URL" --role-only --keep-comments > "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$DB_BACKUP_NAME_ROLES.sql"; then
    error "Database roles backup failed"
fi
print_info "Database roles backup completed"

###################### Backup schema ######################
# the "RESET ALL" is commented out and readded to the end of the file later
if ! supabase_cli db dump --db-url "$DB_URL" --keep-comments | sed -E 's/^RESET ALL;/-- &/' \
    > "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$DB_BACKUP_NAME_SCHEMA.sql" ; then
    error "Database schema backup failed"
fi
if [ -f "$INTERNAL_SCHEMA_CHANGES_FILE" ]; then
    {
        echo "-- Supabase internal schemas (auth, storage ...) are not included in the backup but recreated by supabase,"
        echo "-- therefore changes made to them in the migrations are added here from $(basename "$INTERNAL_SCHEMA_CHANGES_FILE")."
        cat "$INTERNAL_SCHEMA_CHANGES_FILE"
    } >> "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$DB_BACKUP_NAME_SCHEMA.sql"
    print_info "Added $INTERNAL_SCHEMA_CHANGES_FILE to the schema backup"
fi
echo "RESET ALL;" >> "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$DB_BACKUP_NAME_SCHEMA.sql"

print_info "Database schema backup completed"

####################### Backup data ########################
if ! supabase_cli db dump --db-url "$DB_URL" --data-only --use-copy \
    | sed -E 's/^SET transaction_timeout/-- &/'> "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$DB_BACKUP_NAME_DATA.sql"; then
    error "Database data-only backup failed"
fi
print_info "Database data-only backup completed"

################# Backup migration history #################
# `supabase db dump` does not include the supabase_migrations schema. Without its table a restored
# instance has an empty migration history, and `supabase migration up` sees every migration as pending.
if ! HAS_MIGRATIONS_TABLE="$(docker compose exec -T db psql -X -q -U supabase_admin -d "$POSTGRES_DB" -At \
    -c "select to_regclass('supabase_migrations.schema_migrations') is not null")"; then
    error "Could not check for the migration history table"
fi
if [ "$HAS_MIGRATIONS_TABLE" = "t" ]; then
    if ! docker compose exec -T db pg_dump -U supabase_admin -d "$POSTGRES_DB" --clean --if-exists \
        --table=supabase_migrations.schema_migrations > "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$DB_BACKUP_NAME_MIGRATIONS.sql"; then
        error "Migration history backup failed"
    fi
    print_info "Migration history backup completed"
else
    echo "-- The instance had no supabase_migrations.schema_migrations table when this backup was taken." \
        > "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$DB_BACKUP_NAME_MIGRATIONS.sql"
    print_info "No migration history table found, nothing to back up"
fi

################## Backup edge functions ###################
if ! tar -czf "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$FUNCTIONS_BACKUP_NAME" -C "$SUPABASE_LOCATION/volumes/functions" .; then
    error "Functions backup failed."
fi
print_info "Functions backup completed"

##################### backup env file ######################
if ! cp "$SUPABASE_LOCATION/.env" "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$ENV_BACKUP_NAME" ; then
    error ".env backup failed."
fi
print_info ".env backup completed"

###################### Backup storage ######################
docker compose stop storage
if ! tar --xattrs --xattrs-include='*' -czf "$BACKUP_DIR/$BACKUP_FOLDER_NAME/$STORAGE_BACKUP_NAME" -C "$SUPABASE_LOCATION/volumes/storage" .; then
    docker compose up -d
    error "Storage backup failed"
fi
print_info "Storage backup completed"
docker compose up -d

########## Create final compressed backup archive ##########
print_info "Creating final .tar.gz , this may take a moment"
tar -czf "$BACKUP_DIR/$BACKUP_FOLDER_NAME.tar.gz" -C "$BACKUP_DIR" "$BACKUP_FOLDER_NAME"
rm -rf "${BACKUP_DIR:?}/${BACKUP_FOLDER_NAME:?}"

# Verify backup creation
if [ -f "$BACKUP_DIR/$BACKUP_FOLDER_NAME.tar.gz" ]; then
    print_info "Backup completed successfully: $(ls -lah "$BACKUP_DIR/$BACKUP_FOLDER_NAME.tar.gz")"
    exit 0
else
    error "Final archive could not be found"
fi
