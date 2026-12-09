# backup_self_hosted_supabase

Two bash scripts to back up and restore a self-hosted Supabase instance that runs with Docker Compose,
as described in the [Supabase self-hosting guide](https://supabase.com/docs/guides/self-hosting/docker).

## What a backup contains

Each run creates one `.tar.gz` in `BACKUP_DIR` with:

- database roles, schema and data (`supabase db dump`)
- the migration history (`supabase_migrations.schema_migrations`), which `supabase db dump` does not include
- storage files (`volumes/storage`)
- edge functions (`volumes/functions`)
- the `.env` file

Backups contain secrets (keys and passwords from `.env`) and personal data (user accounts and app data).
Keep them private.

## Requirements

- Self-hosted Supabase with Docker Compose, including the pooler container
- Docker with the Compose plugin
- Node.js (`npx` runs the Supabase CLI)
- `sudo` for the restore, because the Docker volumes are owned by root

## Setup

Set these at the top of both scripts:

- `BACKUP_DIR`: folder for the backups
- `SUPABASE_LOCATION`: folder that contains `docker-compose.yml` and `.env`
- the container names, if yours differ (check with `docker ps`)

`SUPABASE_CLI_VERSION` in the backup script sets the major version of the Supabase CLI. It is `3`,
because the CLI announces that version 4 removes the `--db-url` option the script uses.

The scripts call `docker compose` without `-f`. If you use more than one compose file, set
`COMPOSE_FILE` in your `.env`.

Optional: changes your migrations make to Supabase's own schemas (`auth`, `storage`, ...) are not part
of `supabase db dump`. Put them in `SUPABASE_LOCATION/internal_schema_changes.sql` and the backup appends
them to the schema dump.

## Backup

```bash
./backup-supabase.sh
```

- Starts the instance if it is not running.
- Stops the storage service while the storage files are archived, then starts it again.
- Log: `BACKUP_DIR/backup_log.txt`

## Restore

```bash
./restore_supabase_from_backup.sh [backup] [--keep-old-env]
```

- `backup`: a backup `.tar.gz` or an extracted backup folder. Default: the newest backup in `BACKUP_DIR`.
- **Deletes the current database, storage files and edge functions** of the instance, then loads the backup.
  Asks for confirmation first.
- Replaces `.env` with the one from the backup and renames the current one to `.env.old-<date>`.
  Use `--keep-old-env` to keep the current `.env`, for example when the backup comes from another instance.
- Stops at the first SQL error in the schema, data or migration history. Errors in the roles are shown
  but do not stop the restore, because the dump contains roles that already exist in a fresh instance.
  After a stop the instance is incomplete: fix the cause and run the restore again.
- Backups without a migration history file are restored with a warning.
- Restore into the same Supabase version the backup was taken from.
- Right after the restore, the API can answer with `503` for one or two minutes while the services start.
- Logs: `BACKUP_DIR/restore_log-*.txt`

## Tested with

- Supabase self-hosting setup from the `supabase/supabase` repository, December 2026 (Postgres 17.6)
- Supabase CLI 3.5.0
- Rootless Podman 5.8 with Docker Compose 5.8 on Fedora 44

## License

MIT
