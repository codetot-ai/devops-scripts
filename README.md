# CODE TOT DevOps Scripts

Collection of shell scripts for CODE TOT infrastructure and WordPress operations.

## Scripts

| Script | Purpose |
|--------|---------|
| `lando-to-remote.sh` | Migrate WordPress sites from local Lando (Docker) to remote server via SSH. Interactive with human-permission gates for DB + uploads override. |

## Usage

```bash
# Make executable
chmod +x lando-to-remote.sh

# Full migration (interactive)
./lando-to-remote.sh <site>

# Quick code deploy (skip DB/uploads)
./lando-to-remote.sh <site> --code-only

# Dry run
./lando-to-remote.sh <site> --dry-run
```
