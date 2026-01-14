# Server Backup Script (Full System Snapshot)

A robust, configurable Bash script designed to automate full system backups for Linux servers. Unlike standard "home-only" backup tools, this script creates a portable archive of the entire root filesystem, ensuring that system-wide configurations, service definitions, and application dependencies are preserved.

## The "Why"
I built this for my home server—a machine that hosts game servers (FoundryVTT), web proxies, streaming video and music, and various containerized apps. Over the years, this server has accumulated "configuration drift": unique tweaks to system files, firewall rules, and service optimizations that I likely wouldn't remember how to recreate from scratch.

Standard advice often suggests "just backing up `/home`." However, for a "Pet" server (one that is hand-reared and customized), losing `/etc`, `/opt`, or `/var` means losing the actual functionality of the server.

This script bridges that gap by creating a **recoverable, vendor-agnostic system image** using standard tools.

## Features

* **Full System Context:** Backs up `/` (root), preserving the entire OS state (excluding virtual filesystems like `/proc`, `/sys`, etc.).
* **Incremental Snapshots:** Uses GNU `tar`'s snapshot feature (`-g`) to only backup changed files, saving space and time.
* **Parallel Compression:** Automatically detects CPU core count and utilizes `pigz` for multi-threaded compression, while reserving specific cores to keep the server responsive during backups.
* **Smart Time Estimation:** Parses logs from previous successful runs to generate a "Time Remaining" calculation for the current active job.
* **Hybrid Workflow:** Prioritizes a local backup for fast recovery speed, with an optional post-backup sync to cloud storage (OneDrive, Google Drive, S3) via `rclone`.

## Prerequisites

* **Linux Environment** (Bash shell)
* **Root Privileges** (Required to access system files)
* **Dependencies:**
    * `tar` (GNU version)
    * `pigz` (Recommended for speed, script falls back to gzip if missing)
    * `rclone` (Optional, for offsite syncing)

## Installation

1.  Clone the repository:
    ```bash
    git clone [https://github.com/carycoursno/SystemBackup.git](https://github.com/carycourson`/SystemBackup.git)
    cd SystemBackup
    ```

2.  Make the script executable:
    ```bash
    chmod +x server_backup.sh
    ```

## Configuration

You can configure the script by editing the variables at the top of `server_backup.sh` or by passing flags at runtime.

### Key Defaults
* **Source:** `/` (The entire system)
* **Destination:** `/mnt/backup_drive/BootDriveBackups`
* **Retention:** 14 Days

### Runtime Flags

| Flag | Description | Default |
| :--- | :--- | :--- |
| `-S` | Source directory path | `/` |
| `-M` | Mount point to check | `/mnt/backup_drive` |
| `-D` | Destination folder | `BootDriveBackups` |
| `-c` | UI Checkpoint interval | `75000` |
| `-f` | CPU cores to leave free | `1` |
| `-v` | Verbose mode (File list) | `false` |
| `-t` | Test mode (Dry run) | `false` |

## Usage

**1. Test Configuration (Dry Run)**
Verify your paths and exclusion rules without touching files:
```bash
sudo ./server_backup.sh -t
```

**2. Standard Backup Performs an incremental backup. If no snapshot metadata exists, it automatically triggers a full backup.**

```bash
sudo ./server_backup.sh
```

**3. Force Full Backup Resets the snapshot chain and forces a complete backup:**

```bash
sudo ./server_backup.sh full
```

**4. Automation (Cron) To run daily at 3:00 AM, add to root's crontab (sudo crontab -e):**


`0 3 * * * /path/to/SystemBackup/server_backup.sh >> /var/log/backup.log 2>&1`

## Disaster Recovery
Because this uses standard tar formats, you do not need this script to restore.

To restore files to a live system:

```Bash
tar --use-compress-program=pigz -xvf /path/to/backup.tar.gz -C /path/to/restore
```

To restore a dead system (Bare Metal Restore):

* Boot from a Live Linux USB.
* Mount your target drive (e.g., to /mnt/target).
* Extract the archive:

```Bash
tar --use-compress-program=pigz -xvf /path/to/backup.tar.gz -C /mnt/target
```
* Reinstall your bootloader (e.g., GRUB).
* Reboot.

## License
MIT License