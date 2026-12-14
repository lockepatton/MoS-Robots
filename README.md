# Robot Environment Toolkit (`robot_env.sh`)

A lightweight Bash toolkit for managing, monitoring, and backing up **Sprout** and **G1 EDU** robots from a Windows 11 / WSL2 terminal.

Select a robot once per terminal session to export its target address, serial ID, SSH user, and `rclone` remote—then run `rssh`, `rping`, `rscp`, and `rbackup` without retyping connection details.

---

## Prerequisites

- **`rclone`** configured with remotes matching your `robots.csv` entries (e.g., `sproutBlue`, `g1eduRed`, and `dropbox`)

---

## Installation

1. Place `robot_env.sh` and `robots.csv` in your scripts directory (e.g., `~/scripts/`).
2. Add the following line to the bottom of your `~/.bashrc`:
   ```bash
   source ~/scripts/robot_env.sh
   ```
   *(Optional)* If you store `robots.csv` in a custom location, set `ROBOT_CSV` before sourcing:
   ```bash
   export ROBOT_CSV="/path/to/your/robots.csv"
   source ~/scripts/robot_env.sh
   ```
3. Reload your shell configuration:
   ```bash
   source ~/.bashrc
   ```

---

## Configuring `robots.csv`

Set up your `robots.csv` to populate your robot details.

```csv
name,id,ip,remote,user
Sprout (Ethernet),,<ETHERNET_IP>,sprout,fauna
Blue Sprout,<SERIAL_ID>,<ROBOT_IP>,sproutBlue,fauna
G1 EDU (Ethernet),,<ETHERNET_IP>,g1edu,unitree
Red G1 EDU,<SERIAL_ID>,<ROBOT_IP>,g1eduRed,unitree
Stompy,<SERIAL_ID>,,stompy,unitree
```

| Column | Description |
| :--- | :--- |
| `name` | Display name shown in menus (include `(Ethernet)` to always skip Wi-Fi checks). |
| `id` | Robot serial/asset ID (used in G1 backup log filenames; leave blank if none). |
| `ip` | Robot IPv4 address or hostname (leave blank if offline/unassigned). |
| `remote` | Matching `rclone` remote name configured on your machine. |
| `user` | SSH username (`fauna` for Sprout, `unitree` for G1 EDU). |

---

## Commands

| Command | Description |
| :--- | :--- |
| `rstatus` | Print a one-shot online/offline table for all robots (`*` marks the active robot). |
| `rstatus --live` | Continuously monitor robot status every 2 seconds (`q` or `Ctrl+C` to exit). |
| `pickrobot` | Open the live-updating selection menu and set the active robot for your session. |
| `rinfo` | Display the currently selected robot's name, ID, SSH target, and `rclone` remote. |
| `rssh [cmd]` | SSH into the active robot, or execute a single remote command. |
| `rping [flags]` | Ping the active robot. |
| `rscp <src> [dst]` | Copy files to/from the active robot (prefix the remote path with `r:`). |
| `rupdate` | Update the active robot's software (unzips latest `fauna-sdk-*.zip`, verifies `VERSION`, and runs `update.py`). |
| `rbackup` | Stream robot logs to Dropbox (`deploy_logs` for Sprout; `journalctl` boot logs for G1 EDU). |
| `rhelp` | Print a quick command summary in the terminal. |

---

## Usage Examples

### 1. Check Status & Select a Robot
```bash
rstatus
pickrobot
```

### 2. SSH & Run Remote Commands
```bash
rssh                  # Open interactive SSH session
rssh "uptime"         # Run a single command on the robot
```

### 3. Copy Files (`rscp`)
Prefix whichever path lives on the robot with `r:`:
```bash
# Upload local file to robot's home directory (~/)
rscp test.txt

# Upload local folder to a specific remote directory
rscp ./my_scripts/ r:scripts/

# Download a file from the robot to your current local directory
rscp r:logs/session.txt .

# Download a folder from the robot to a local backup directory
rscp r:deploy_logs/ ~/local_backups/
```

### 4. Backup Logs to Dropbox (`rbackup`)
```bash
rbackup
```
- **Sprout**: Streams `deploy_logs` directly to `dropbox:SproutLogs` using `--size-only` and `--fast-list` (with optional prompts for minimum file age, sort order, and dry runs).
- **G1 EDU**: Generates a timestamped `journalctl -b` log file on the robot (`~/G1_<ROBOT_ID>_YYYYMMDD_HHMM.txt`), runs an `rclone` dry run, and copies it to `dropbox:G1Logs`.

### 5. Update Robot Software (`rupdate`)
```bash
rupdate
```
- Asks user to downlaod newest Sprout SDK from [Fauna Robotics Releases](https://docs.faunarobotics.com/dev/releases/)
- Scans `~`, and Windows `Downloads` for `fauna-sdk-*.zip`.
- Prompts to replace any existing `~/fauna-sdk` directory with the fresh extraction.
- Reads and displays `~/fauna-sdk/VERSION` for confirmation before running `uv run scripts/update.py` against the active Sprout.
