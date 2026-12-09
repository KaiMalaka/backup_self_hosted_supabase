#!/bin/bash
set -eo pipefail

###############################################################################
# This script automates the process of restoring a Supabase instance from
# a specific backup or from the latest backup.
# mildly based on https://supabase.com/docs/guides/self-hosting/restore-from-platform
#
# USAGE:
# ./restore_supabase_from_backup.sh [backup_directory] [--keep-old-env]
#
# the backup_directory is a path to a specific backup. It can either be a .tar.gz or folder
#
# OPTIONS:
#   --keep-old-env    Keep the existing .env file and do not restore it from backup.
#                     Use this when the backup comes from a different instance,
#                     otherwise that instance's secrets and URLs replace your own.
#
# If no backup_directory is provided, the latest backup will be used.
#
# WARNING: This will overwrite the current database and storage data.
###############################################################################

print_section() { local n=$(( (57 - ${#1}) / 2 )); (( n > 0 )) && printf -v p '%*s' "$n" '' && p=${p// /-} && printf '\033[1;32m%s %b %s\033[0m\n' "$p" "$1" "$p"; }
print_error() { printf '\033[1;31mERROR\033[0m: %b\n' "$1"; }
print_warning() { printf '\033[1;33mWARNING\033[0m: %b\n' "$1"; }

####################### Configuration #########################
# Folder where the backups are stored
BACKUP_DIR=""
# location of the docker compose file for the supabase instance
SUPABASE_LOCATION=""
# name of the postgres db container (check with `docker ps`)
SUPABASE_DB_CONTAINER_NAME="supabase-db"

# the other configurations can stay the same

# File to write logs in. can be checked in case something failed
LOG_FILE="$BACKUP_DIR/restore_log"

DATE=$(date +%Y-%m-%d_%H%M)
# also matches backups named supabase_backup_dev_* by older versions of the backup script
BACKUP_FOLDER_NAME="supabase_backup_"

# make sure to have matching names here and in backup script
DB_BACKUP_NAME_ROLES="supabase_roles_"
DB_BACKUP_NAME_SCHEMA="supabase_schema_"
DB_BACKUP_NAME_DATA="supabase_data_"
DB_BACKUP_NAME_MIGRATIONS="supabase_migrations_"
STORAGE_BACKUP_NAME="supabase_storage_"
FUNCTIONS_BACKUP_NAME="supabase_functions_"
ENV_BACKUP_NAME="supabase_env_"
###############################################################################

if [ -z "$BACKUP_DIR" ] || [ -z "$SUPABASE_LOCATION" ]; then
    print_error "Set BACKUP_DIR and SUPABASE_LOCATION at the top of $0"
    exit 1
fi
if [ ! -d "$SUPABASE_LOCATION" ]; then
    print_error "SUPABASE_LOCATION '$SUPABASE_LOCATION' is not a directory"
    exit 1
fi

KEEP_OLD_ENV=false

# Determine backup source (either a .tar.gz archive or a folder)
BACKUP_ARG=""
if [ "$1" = "--keep-old-env" ]; then
    KEEP_OLD_ENV=true
else
    BACKUP_ARG="$1"
    if [ "$2" = "--keep-old-env" ]; then
        KEEP_OLD_ENV=true
    fi
fi

if [ -z "$BACKUP_ARG" ]; then
    # pick latest tar.gz in default backup dir
    BACKUP_PATH=$(ls -t "$BACKUP_DIR/$BACKUP_FOLDER_NAME"*.tar.gz 2>/dev/null | head -n 1 || true)
    if [ -z "$BACKUP_PATH" ]; then
        print_error "No backups found in $BACKUP_DIR"
        exit 1
    fi
else
    BACKUP_PATH="$BACKUP_ARG"
fi

# Determine whether we have an archive or a directory
if [ -f "$BACKUP_PATH" ] && [[ "$BACKUP_PATH" == *.tar.gz ]]; then
    IS_TAR=true
elif [ -d "$BACKUP_PATH" ]; then
    IS_TAR=false
else
    print_error "Backup path '$BACKUP_PATH' does not exist or is not a supported backup (directory or .tar.gz)."
    exit 1
fi

if [ "$KEEP_OLD_ENV" = true ] && [ ! -f "$SUPABASE_LOCATION/.env" ]; then
    print_error "--keep-old-env was given, but there is no .env file in $SUPABASE_LOCATION"
    exit 1
fi

# create log files
mkdir -p "$BACKUP_DIR"
touch "$LOG_FILE"-{roles,schema,data,migrations}.txt

####################### Confirm restore action #########################
print_warning "\033[1;31mThis will overwrite the current database and storage data! \033[0m"
echo -e "This will reset supabase including the storage. Consider creating a backup first using \033[1;33m./backup-supabase.sh\033[0m"
echo -e "Restoring supabase from: \033[1;33m$BACKUP_PATH\033[0m"
read -p "Do you want to continue? (y/N) " -n 1 -r
echo
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    exit 1
fi

cd "$SUPABASE_LOCATION"

####################### Extract backup files #########################
print_section "Preparing restore source"
RESTORE_DIR="$BACKUP_DIR/.tmp_restore"
mkdir -p "$RESTORE_DIR"
rm -rf "${RESTORE_DIR:?}"/*
if [ "$IS_TAR" = true ]; then
    echo "Extracting backup archive $BACKUP_PATH to temporary restore directory $RESTORE_DIR"
    # extract archive into a temporary restore directory
    if ! tar -xzf "$BACKUP_PATH" -C "$RESTORE_DIR" --strip-components=1; then
        print_error "Failed to extract archive $BACKUP_PATH"
        exit 1
    fi
else
    echo "Copying backup folder $BACKUP_PATH to temporary restore directory $RESTORE_DIR"
    cp -r "$BACKUP_PATH"/. "$RESTORE_DIR"/
fi

# find_backup_file <prefix> <extension>: path of the first matching file in the restore directory
find_backup_file() { find "$RESTORE_DIR" -maxdepth 1 -type f -name "$1*$2" -print -quit; }

DB_BACKUP_ROLES="$(find_backup_file "$DB_BACKUP_NAME_ROLES" .sql)"
DB_BACKUP_SCHEMA="$(find_backup_file "$DB_BACKUP_NAME_SCHEMA" .sql)"
DB_BACKUP_DATA="$(find_backup_file "$DB_BACKUP_NAME_DATA" .sql)"
DB_BACKUP_MIGRATIONS="$(find_backup_file "$DB_BACKUP_NAME_MIGRATIONS" .sql)"
STORAGE_TAR="$(find_backup_file "$STORAGE_BACKUP_NAME" .tar.gz)"
FUNCTIONS_BACKUP="$(find_backup_file "$FUNCTIONS_BACKUP_NAME" .tar.gz)"
ENV_FILE="$(find_backup_file "$ENV_BACKUP_NAME" .env)"

FILES_PRESENT=1
# verify that all required files are present (the migration history is optional: older backups do not have it)
if [ ! -r "$DB_BACKUP_ROLES" ]; then print_error "Failed to find ${DB_BACKUP_NAME_ROLES}*.sql in the backup."; FILES_PRESENT=0; fi
if [ ! -r "$DB_BACKUP_SCHEMA" ]; then print_error "Failed to find ${DB_BACKUP_NAME_SCHEMA}*.sql in the backup."; FILES_PRESENT=0; fi
if [ ! -r "$DB_BACKUP_DATA" ]; then print_error "Failed to find ${DB_BACKUP_NAME_DATA}*.sql in the backup."; FILES_PRESENT=0; fi
if [ ! -r "$STORAGE_TAR" ]; then print_error "Failed to find ${STORAGE_BACKUP_NAME}*.tar.gz in the backup."; FILES_PRESENT=0; fi
if [ ! -r "$FUNCTIONS_BACKUP" ]; then print_error "Failed to find ${FUNCTIONS_BACKUP_NAME}*.tar.gz in the backup."; FILES_PRESENT=0; fi
if [ ! -r "$ENV_FILE" ]; then print_error "Failed to find ${ENV_BACKUP_NAME}*.env in the backup."; FILES_PRESENT=0; fi
if [ "$FILES_PRESENT" -eq 0 ]; then exit 1; fi

echo "Extracted files:"
ls "$RESTORE_DIR"

####################### Preparing for restore  #########################
# Stop supabase
print_section "Preparing for restore"
echo "Stopping supabase services..."
docker compose down --remove-orphans

# Clear existing storage, functions and database data
echo "Clearing storage, functions and database data..."
sudo rm -rf "${SUPABASE_LOCATION:?}"/volumes/storage/*
sudo rm -rf "${SUPABASE_LOCATION:?}"/volumes/functions/*
sudo rm -rf "${SUPABASE_LOCATION:?}"/volumes/db/data/

# Ensure directories exist
sudo mkdir -p "$SUPABASE_LOCATION/volumes/storage"
sudo mkdir -p "$SUPABASE_LOCATION/volumes/functions"


# 0. Restore .env file
# The env file has to be restored before starting supabase for the first time
print_section "Restoring .env file from backup"
if [ "$KEEP_OLD_ENV" = true ]; then
    echo "Keeping existing .env file and skipping restore of .env from backup."
else
    if [ -f "$SUPABASE_LOCATION/.env" ] || [ -L "$SUPABASE_LOCATION/.env" ]; then
        echo "Renaming existing .env file to .env.old-$DATE"
        mv "$SUPABASE_LOCATION/.env" "$SUPABASE_LOCATION/.env.old-$DATE"
    fi

    cp "$ENV_FILE" "$SUPABASE_LOCATION/.env"
    echo ".env file restored to $SUPABASE_LOCATION/.env"
fi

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

# database name of the instance
POSTGRES_DB="$(env_value POSTGRES_DB)"
POSTGRES_DB="${POSTGRES_DB:-postgres}"

print_section "Starting supabase"
docker compose up -d

# At this stage we have created a fresh and empty supabase instance
# Optionally activate non default extensions here

####################### Restoring from backup #########################
docker compose down

# 1. Restore storage
print_section "Restoring storage from backup"
if ! sudo tar --xattrs --xattrs-include='*' -xzf "$STORAGE_TAR" -C "$SUPABASE_LOCATION/volumes/storage"; then
    print_error "Storage restore failed."
    exit 1
fi
echo "Storage restored to $SUPABASE_LOCATION/volumes/storage"

# 2. Restore edge functions
print_section "Restoring edge functions from backup"
if ! sudo tar -xzf "$FUNCTIONS_BACKUP" -C "$SUPABASE_LOCATION/volumes/functions"; then
    print_error "Edge functions restore failed."
    exit 1
fi
echo "Edge functions restored to $SUPABASE_LOCATION/volumes/functions"

cd "$SUPABASE_LOCATION"

# 3. Restore database
docker compose up -d db

WAITED=0
until [ "$(docker inspect -f '{{.State.Health.Status}}' "$SUPABASE_DB_CONTAINER_NAME" 2>/dev/null)" = "healthy" ]; do
    WAITED=$((WAITED + 2))
    if [ "$WAITED" -gt 300 ]; then
        print_error "Container '$SUPABASE_DB_CONTAINER_NAME' was not healthy after 300 seconds"
        exit 1
    fi
    sleep 2
done

# restore_sql <file> <name> <stop_on_error>
# With stop_on_error=true, psql stops at the first SQL error and the restore fails. Otherwise SQL
# errors are only shown as a warning.
restore_sql() {
    local file="$1" name="$2" log="$LOG_FILE-$2.txt"
    local psql_args=(-X -U supabase_admin -d postgres)
    if [ "$3" = true ]; then psql_args+=(-v ON_ERROR_STOP=1); fi

    if ! docker compose exec -T db psql "${psql_args[@]}" < "$file" > "$log" 2>&1; then
        print_error "Database $name restore failed. Log: $log"
        cat "$log"
        exit 1
    fi
    if grep -qi "ERROR" "$log"; then
        print_warning "SQL errors detected during restore of $name:"
        grep -i "ERROR" "$log"
    else
        echo -e "\033[1;32mNo SQL errors detected for $name.\033[0m"
    fi
}

print_section "Restore database"
# roles: errors are expected, the dump also contains roles that already exist in a fresh instance
restore_sql "$DB_BACKUP_ROLES" roles false
restore_sql "$DB_BACKUP_SCHEMA" schema true
restore_sql "$DB_BACKUP_DATA" data true

# 4. Restore migration history (table supabase_migrations.schema_migrations)
print_section "Restore migration history"
if [ -n "$DB_BACKUP_MIGRATIONS" ]; then
    if ! docker compose exec -T db psql -X -q -U supabase_admin -d postgres -v ON_ERROR_STOP=1 \
        -c "create schema if not exists supabase_migrations;" > /dev/null; then
        print_error "Could not create schema supabase_migrations."
        exit 1
    fi
    restore_sql "$DB_BACKUP_MIGRATIONS" migrations true
else
    print_warning "The backup contains no migration history. 'supabase migration up' will see all migrations as pending."
fi

####################### Finalizing restore  #########################
docker compose up -d

# Clean up temporary restore files
rm -rf "${RESTORE_DIR:?}"

# run ANALYZE after restoring:
# "Therefore, it is wise to run ANALYZE after restoring from a dump file to ensure optimal performance; see Section 25.1.3 and Section 25.1.6 for more information."
# https://www.postgresql.org/docs/15/app-pgdump.html
docker compose exec -T db psql -U supabase_admin -d "$POSTGRES_DB" -c "ANALYZE;"

print_section "Restore completed successfully"
