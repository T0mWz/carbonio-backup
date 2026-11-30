# carbonio-backup

Backup and restore script for **Carbonio CE**: a single Bash script, `carbonio-backup.sh`. It makes full and incremental backups and restores them onto the same server or onto a new Carbonio server.

## What is backed up

For each account:

- all mailbox data (mail, contacts, calendars, tasks, briefcase), saved as `.tgz`
- the full LDAP account entry: attributes, preferences, filters, forwarding, password hash, COS, quota, ...
- aliases
- signatures (identities and data sources are saved too, but only for reference)

For each domain:

- distribution lists with their attributes, members and aliases
- the domain entry (for reference)

### Not covered

Use a VM snapshot or a cold copy of `/opt/zextras` for these:

- Carbonio Files (Drive) and Chats
- server configuration, certificates, DKIM keys
- dynamic groups (saved for reference only, not restored automatically)
- calendar resources
- sharing and delegation rights (`zimbraACE`)

## Requirements

- Run as the **`zextras`** user (`su - zextras`).
- Bash 4 or newer (the default on Linux).
- `zmprov`, `zmmailbox`, `zmlocalconfig` and `ldapsearch` (from `/opt/zextras/common/bin`). The script reads the LDAP settings itself through `zmlocalconfig`.
- `BACKUP_ROOT` should be on **another disk or a NAS**, not on the mail server's data disk.

## Configuration

Every setting can be set with an environment variable or a command-line option.

| Variable      | Default                  | Option       | Description                              |
|---------------|--------------------------|--------------|------------------------------------------|
| `BACKUP_ROOT` | `/backup/carbonio`       | `--dest`     | Folder where backups are stored          |
| `REST_URL`    | `http://127.0.0.1:8080`  | `--rest-url` | Mailbox REST endpoint                    |
| `KEEP_DAYS`   | `14`                     | `--keep`     | Retention in days (`0` = never delete)   |
| `LOCK_FILE`   | `/tmp/carbonio-backup.lock` | –         | Stops two backups or restores running at once |

## Backup

```bash
carbonio-backup.sh backup                         # full backup (default)
carbonio-backup.sh backup --full                  # same, stated explicitly
carbonio-backup.sh backup --incremental           # incremental backup (or -i)
carbonio-backup.sh backup -a user@example.com     # only these account(s); can be repeated
carbonio-backup.sh backup --no-mail               # LDAP data only (accounts, aliases, DLs), no mail
```

Each run creates a folder named `BACKUP_ROOT/YYYY-mm-dd_HHMMSS`. It ends with a `COMPLETE` marker, or with `PARTIAL` if there were errors; check `backup.log` in that case. The exit code is `0` only when there were no errors.

Distribution lists are always saved, including in backups of selected accounts.

### Full and incremental backups

| Type            | LDAP data (accounts, aliases, DLs) | Mailbox data                                        |
|-----------------|------------------------------------|-----------------------------------------------------|
| **full**        | complete                           | complete export of every account                    |
| **incremental** | complete (it is small)             | only items newer than the account's last export     |

An incremental always builds on the **newest complete full backup**. That full backup and its incrementals form a **chain**.

- For each account, the script looks up the time of the last successful mailbox export in the chain (stored in `mailbox.ts`). It then exports only items after that date, using `query=after:MM/DD/YYYY`.
- `after:` only works per day and leaves out the day itself, so the script goes back one extra day. The few duplicate items this causes are skipped on restore.
- Accounts with no new items get no `mailbox.tgz`, but are still marked as done.
- Accounts that aren't in the chain yet (new accounts) get a complete export.
- If there is no complete full backup yet, the script makes a **full** backup instead and logs a warning.
- Backups of selected accounts only (`-a`) are never used as the base of a chain.

> **Limitation:** an incremental only captures new or newer items. Deletions, moves and flag changes on **old** items are not captured. Run a full backup regularly.

### Example schedule (crontab of user `zextras`)

```cron
# full backup on Sunday, incremental Monday to Saturday
0 2 * * 0    /opt/scripts/carbonio-backup.sh backup --full
0 2 * * 1-6  /opt/scripts/carbonio-backup.sh backup --incremental
```

### Retention

Retention runs only after a successful backup of all accounts (no `-a`, no errors). Backups are deleted **per chain**: a chain is deleted only when its newest backup is older than `KEEP_DAYS`. A full backup is therefore never deleted while an incremental still depends on it.

## Restore

```bash
carbonio-backup.sh restore <backup-dir> [options]
```

`<backup-dir>` can be a full path or just the folder name inside `BACKUP_ROOT`.

| Option                                   | Description                                                                  |
|------------------------------------------|------------------------------------------------------------------------------|
| `-a user@dom` (can be repeated)          | Only these accounts. They are also added back to the distribution lists they were in. |
| `--dry-run`                              | Shows what would happen without changing anything.                           |
| `--resolve skip\|modify\|replace\|reset` | What to do with items already in the mailbox (default `skip`). `reset` empties the mailbox first and also needs `--yes`. |
| `--overwrite`                            | Also overwrites attributes and passwords of accounts and DLs that already exist. |
| `--skip-mail`, `--skip-dls`, `--skip-accounts` | Skip that part of the restore.                                          |
| `--rest-url URL`                         | Mailbox REST URL.                                                            |

### Restore order

1. Domains that don't exist yet are created (alias domains are not; create those yourself).
2. COS IDs are matched **by name** on the target server. If a COS is missing, the account gets the default COS.
3. Accounts are created, then their attributes, password hash, signatures (with the default and reply signature IDs updated) and aliases are restored.
4. Distribution lists are created, followed by their members and aliases. Members are added only after all lists exist, so nested lists work.
5. Mailbox data is imported.

### Restoring an incremental backup

When `<backup-dir>` is an incremental, the script automatically:

- restores the LDAP data (accounts, aliases, DLs) from **that** incremental, which always holds the complete set
- imports the mailbox data from the **full backup and every incremental up to the chosen one**, in order

With `--resolve reset`, only the first import empties the mailbox; the later imports use `modify`.

### Passwords

The original password hash is restored when possible. If that fails for a newly created account, a temporary password is written to `BACKUP_ROOT/restore-<timestamp>-passwords.txt` (mode 600). The log file is `BACKUP_ROOT/restore-<timestamp>.log`.

### Examples

```bash
# check first what would happen
carbonio-backup.sh restore 2026-11-30_020000 --dry-run

# restore one account onto the existing server
carbonio-backup.sh restore 2026-11-30_020000 -a user@example.com

# complete restore onto a new server
carbonio-backup.sh restore /backup/carbonio/2026-11-30_020000
```

## Other commands

```bash
carbonio-backup.sh list                  # list backups (type, status, size, accounts, base)
carbonio-backup.sh verify <backup-dir>   # check that the mailbox archives are intact
carbonio-backup.sh help
```

In `list`, a `*` after the type means the backup contains only selected accounts. For an incremental, `verify` also checks that its full backup still exists.

## Folder layout

```
BACKUP_ROOT/
└── 2026-11-30_020000/
    ├── COMPLETE | PARTIAL
    ├── backup.log
    ├── meta/
    │   ├── info.txt          # host, version, type, number of accounts, errors, size
    │   ├── type              # full | incremental
    │   ├── base              # (incremental only) name of the full backup
    │   ├── selective         # (only with -a)
    │   ├── cos.ldif
    │   └── domains.txt
    ├── domains/<domain>.ldif
    ├── accounts/<address>/
    │   ├── account.ldif
    │   ├── children.ldif     # signatures, identities, data sources
    │   ├── mailbox.tgz       # missing in an incremental when there were no new items
    │   └── mailbox.ts        # time of the last successful export (epoch)
    └── dls/<domain>/dl*.ldif
```

Backups made before version 1.1 have no `meta/type` and are treated as full backups.
