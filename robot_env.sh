# ~/scripts/robot_env.sh
# Source this file in ~/.bashrc:  source ~/scripts/robot_env.sh

# ==========================================
# 1. QUICK REFERENCE HELP
# ==========================================
# Displays all available robot toolkit commands in the terminal
rhelp() {
    echo "Robot Toolkit Commands:"
    echo "  rstatus [--live]         - Check online/offline status of all robots."
    echo "  pickrobot                - Live-scan and select active robot. 'selectrobot' and 'rselect' do the same."
    echo "  rinfo                    - Show currently selected robot details"
    echo "  rssh [cmd]               - SSH into active robot (or run remote command)"
    echo "  rping [flags]            - Ping active robot"
    echo "  rscp <src> [dst]         - Copy files (prefix remote path with r:)"
    echo "  rbackup                  - Backup logs to Dropbox (auto-detects Sprout vs G1)"
    echo "  rupdate                  - Update active robot software (Sprout SDK)"
    echo "  rprofile                 - Sync .bash_profile_sprout to selected Sprout(s)"
    echo "  rreasoner                - Stage latest reasoner_main_v*.py and sync MoS-Reasoner to Sprout(s)"
    echo "  rstartreasoner           - Start MoS-Reasoner on active Sprout (Ctrl+C to stop)"
        }

# ==========================================
# 2. SHARED ROBOT ROSTER & STATUS SCANNER
# ==========================================
# Always look for robots.csv in the same directory as robot_env.sh
_ROBOT_ENV_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
export ROBOT_CSV="$_ROBOT_ENV_DIR/robots.csv"

# Reads robot definitions from ROBOT_CSV into aligned global arrays
_load_robot_roster() {
    ROBOT_NAMES=()
    ROBOT_IDS=()
    ROBOT_IPS=()
    ROBOT_REMOTES=()
    ROBOT_USERS=()

    if [[ ! -f "$ROBOT_CSV" ]]; then
        echo "Error: Robot CSV file not found at '$ROBOT_CSV'."
        echo "Tip: Copy 'robots.example.csv' to '$ROBOT_CSV' and add your robot details."
        return 1
    fi

    local name id ip remote user
    local is_first_row=true

    while IFS=',' read -r name id ip remote user || [[ -n "$name" ]]; do
        # Strip Windows carriage returns (\r) in case edited in Excel
        name="${name//$'\r'/}"
        id="${id//$'\r'/}"
        ip="${ip//$'\r'/}"
        remote="${remote//$'\r'/}"
        user="${user//$'\r'/}"

        # Skip blank lines and '#' comments
        [[ -z "${name// /}" || "$name" =~ ^[[:space:]]*# ]] && continue

        # Skip the header row (name,id,ip,remote,user)
        if $is_first_row; then
            is_first_row=false
            [[ "${name,,}" == "name" ]] && continue
        fi

        # Trim leading/trailing whitespace without breaking parentheses in names
        name="${name#"${name%%[![:space:]]*}"}"
        name="${name%"${name##*[![:space:]]}"}"
        id="$(echo "$id" | xargs)"
        ip="$(echo "$ip" | xargs)"
        remote="$(echo "$remote" | xargs)"
        user="$(echo "$user" | xargs)"

        ROBOT_NAMES+=("$name")
        ROBOT_IDS+=("$id")
        ROBOT_IPS+=("$ip")
        ROBOT_REMOTES+=("$remote")
        ROBOT_USERS+=("$user")
    done < "$ROBOT_CSV"

    if (( ${#ROBOT_NAMES[@]} == 0 )); then
        echo "Error: No robots found in '$ROBOT_CSV' (file is empty or header-only)."
        return 1
    fi
}

# Runs parallel TCP port 22 checks and prints an aligned status table
_render_status_table() {
    local pids=()
    local tmp_dir=$(mktemp -d)
    local GREEN='\033[0;32m'
    local RED='\033[0;31m'
    local CYAN='\033[0;36m'
    local YELLOW='\033[1;33m'
    local NC='\033[0m'

    # Scan all robots in parallel inside a subshell to suppress job-control messages
    (
        for i in "${!ROBOT_NAMES[@]}"; do
            (
                if [[ -n "${ROBOT_IPS[$i]}" ]] && timeout 1 bash -c "</dev/tcp/${ROBOT_IPS[$i]}/22" &> /dev/null; then
                    echo "ONLINE" > "$tmp_dir/$i"
                else
                    echo "OFFLINE" > "$tmp_dir/$i"
                fi
            ) &
            pids+=($!)
        done
        wait "${pids[@]}"
    )

    printf "${CYAN}=== ROBOT STATUS (Updated: %s) ===${NC}\033[K\n" "$(date +%H:%M:%S)"

    # Format each robot row with aligned columns and active-selection marker
    for i in "${!ROBOT_NAMES[@]}"; do
        local status="${RED}[OFFLINE]${NC}"
        [[ $(<"$tmp_dir/$i") == "ONLINE" ]] && status="${GREEN}[ONLINE]${NC}"
        local ip_display="${ROBOT_IPS[$i]:-N/A}"
        local num=$((i + 1))

        # Mark the currently selected robot with a yellow asterisk
        local active_mark=" "
        if [[ "${ROBOT_NAMES[$i]}" == "$SELECTED_ROBOT" ]]; then
            active_mark="${YELLOW}*${NC}"
        fi

        printf "%b%2d) %-20s %-14s %-16s %b\033[K\n" "$active_mark" "$num" "${ROBOT_NAMES[$i]}" "${ROBOT_IDS[$i]}" "$ip_display" "$status"
    done

    rm -rf "$tmp_dir"
}

# Prints a one-shot status snapshot, or polls every 2 seconds with --live / -l
rstatus() {
    SELECTED_ROBOT="" _check_wifi || return 1
    _load_robot_roster

    if [[ "$1" == "--live" || "$1" == "-l" ]]; then
        clear
        while true; do
            local menu_buffer
            menu_buffer=$(_render_status_table)
            printf "\033[H%b\nPress 'q' or Ctrl+C to exit live view.\033[K" "$menu_buffer"

            local key=""
            IFS= read -rsn1 -t 2 key
            if [[ "$key" == "q" || "$key" == "Q" ]]; then
                echo
                return 0
            fi
        done
    else
        _render_status_table
    fi
}

# ==========================================
# 3. INTERACTIVE LIVE ROBOT SELECTOR
# ==========================================
# Live-scans robots every 2 seconds without erasing partially typed input

# Aliases for pickrobot
alias selectrobot='pickrobot'
alias rselect='pickrobot'

pickrobot() {
    SELECTED_ROBOT="" _check_wifi || return 1
    _load_robot_roster

    local total_robots=${#ROBOT_NAMES[@]}
    local RED='\033[0;31m'
    local NC='\033[0m'
    local status_msg=""
    local choice=""
    local last_scan=0

    clear

    while true; do
        # Refresh status table every 2 seconds in place
        if (( SECONDS - last_scan >= 2 )); then
            local menu_buffer
            menu_buffer=$(_render_status_table)
            last_scan=$SECONDS

            printf "\033[H%b" "$menu_buffer"
            if [[ -n "$status_msg" ]]; then
                printf "${RED}%s${NC}\033[K\n" "$status_msg"
            else
                printf "\033[K\n"
            fi
            printf "Select a robot (1-${total_robots}, or 'q' to quit): %s\033[K" "$choice"
        fi

        # Poll 1 character at a time so typed digits persist across table refreshes
        local char=""
        IFS= read -rsn1 -t 0.1 char
        local read_status=$?

        if (( read_status == 0 )); then
            # Enter key pressed: validate and export selected robot variables
            if [[ -z "$char" ]]; then
                echo
                if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
                    echo "Selection cancelled."
                    return 0
                elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= total_robots )); then
                    local idx=$((choice - 1))
                    export SELECTED_ROBOT="${ROBOT_NAMES[$idx]}"
                    export SELECTED_ROBOTID="${ROBOT_IDS[$idx]}"
                    export SELECTED_IP="${ROBOT_IPS[$idx]}"
                    export SELECTED_REMOTE="${ROBOT_REMOTES[$idx]}"
                    export SELECTED_SSHID="${ROBOT_USERS[$idx]}"
                    export SELECTED_TARGET="${SELECTED_SSHID}@${SELECTED_IP}"
                    rinfo
                    return 0
                else
                    status_msg="Invalid selection '$choice'. Enter 1-${total_robots}."
                    choice=""
                    last_scan=0
                fi
            # Backspace / Delete key pressed: remove last character from buffer
            elif [[ "$char" == $'\x7f' || "$char" == $'\b' ]]; then
                if [[ -n "$choice" ]]; then
                    choice="${choice%?}"
                    printf "\b \b"
                fi
            # Regular character typed: append to buffer and echo to screen
            else
                choice+="$char"
                printf "%s" "$char"
            fi
        fi
    done
}


# ==========================================
# 4. NETWORK & ROBOT VALIDATION HELPERS
# ==========================================
# Verifies Windows host is on ProgramDevices Wi-Fi via netsh.exe (WSL2 compatible)
_check_wifi() {
    local target_ssid="ProgramDevices"

    # Skip Wi-Fi check if the selected robot explicitly uses Ethernet
    if [[ "$SELECTED_ROBOT" == *"(Ethernet)"* ]]; then
        return 0
    fi

    if command -v netsh.exe &> /dev/null; then
        # Skip Wi-Fi check if Windows has an active Ethernet adapter connected
        if netsh.exe interface show interface | tr -d '\r' | grep -qiE "Enabled\s+Connected\s+Dedicated\s+.*Ethernet"; then
            return 0
        fi

        local current_ssid
        current_ssid=$(netsh.exe wlan show interfaces | tr -d '\r' | awk -F': ' '/^\s*SSID\s*:/ {print $2; exit}')

        if [[ "$current_ssid" != "$target_ssid" ]]; then
            echo "Warning: Windows is currently on Wi-Fi '${current_ssid:-None}' instead of '$target_ssid'."
            read -e -p "Would you like to connect to '$target_ssid' now? (y/n): " -i "y" switch_wifi

            if [[ "$switch_wifi" =~ ^[Yy] ]]; then
                echo "Connecting to $target_ssid..."
                if netsh.exe wlan connect name="$target_ssid" > /dev/null; then
                    local attempts=0
                    while (( attempts < 8 )); do
                        sleep 1
                        current_ssid=$(netsh.exe wlan show interfaces | tr -d '\r' | awk -F': ' '/^\s*SSID\s*:/ {print $2; exit}')
                        [[ "$current_ssid" == "$target_ssid" ]] && break
                        ((attempts++))
                    done

                    if [[ "$current_ssid" == "$target_ssid" ]]; then
                        echo "Connected to $target_ssid!"
                    else
                        echo "Warning: Switch initiated, but Windows has not confirmed '$target_ssid' yet."
                    fi
                else
                    echo "Error: Failed to connect to $target_ssid. Ensure a saved profile exists in Windows."
                    return 1
                fi
            else
                read -e -p "Continue anyway on '${current_ssid:-None}'? (y/n): " -i "n" force_continue
                [[ "$force_continue" =~ ^[Yy] ]] || return 1
            fi
        fi
    fi
}

# Ensures a robot is selected and the network is ready before running commands
_check_robot() {
    if [[ -z "$SELECTED_IP" ]]; then
        echo "No active robot IP selected. Run 'pickrobot' first."
        return 1
    fi

    _check_wifi || return 1
}


# ==========================================
# 5. CORE ROBOT COMMANDS
# ==========================================
# Displays the currently exported robot target details
rinfo() {
    echo "-----------------------------------"
    echo "Active Robot: ${SELECTED_ROBOT:-None}"
    echo "Robot ID:     ${SELECTED_ROBOTID:-N/A}"
    echo "Target:       ${SELECTED_TARGET:-N/A}"
    echo "Remote:       ${SELECTED_REMOTE:-N/A}"
    echo "-----------------------------------"
}

# Opens an SSH session (or runs a single remote command) with a 5s timeout
rssh() {
    _check_robot || return 1
    ssh -o ConnectTimeout=5 "$SELECTED_TARGET" "$@"
}

# Pings the active robot IP
rping() {
    _check_robot || return 1
    ping "$SELECTED_IP" "$@"
}

# Copies files to or from the active robot (prefix remote path with r:)
rscp() {
    _check_robot || return 1

    if [[ -z "$1" ]]; then
        echo "Usage: rscp <source> [destination]  (prefix remote path with r:)"
        return 1
    fi

    local src="$1"
    local dest="$2"

    # Download FROM robot (source starts with r:)
    if [[ "$src" == r:* ]]; then
        src="${src#r:}"
        src="${src/#$HOME/\~}"
        scp -o ConnectTimeout=5 -r "${SELECTED_TARGET}:${src:-~/}" "${dest:-.}"
    # Upload TO robot (default)
    else
        dest="${dest#r:}"
        dest="${dest/#$HOME/\~}"
        scp -o ConnectTimeout=5 -r "$src" "${SELECTED_TARGET}:${dest:-~/}"
    fi
}

# ==========================================
# 6. BACKUP ROBOT LOGS (DIRECT TO DROPBOX)
# ==========================================
# Routes backup workflow based on whether active robot is a Sprout or G1 EDU or GO2 or R1
rbackup() {
    _check_robot || return 1

    if [[ "$SELECTED_ROBOT" == *"Sprout"* ]]; then
        _backup_sprout
    elif [[ "$SELECTED_ROBOT" == *"G1"* || "$SELECTED_ROBOT" == *"Go2"* || "$SELECTED_ROBOT" == *"R1"* || "$SELECTED_ROBOT" == "Stompy" ]]; then
        _backup_g1
    else
        echo "Unknown robot type: $SELECTED_ROBOT"
        return 1
    fi
}

# Waits up to 30 seconds for the active robot to respond to ping
_wait_for_robot() {
    local WAITTIME=30
    read -p "Are you ready to connect to $SELECTED_ROBOT? Press Enter to continue (or Ctrl+C to cancel)."

    local start_time=$SECONDS
    until ping -c 1 -W 1 "$SELECTED_IP" > /dev/null 2>&1; do
        if (( SECONDS - start_time >= WAITTIME )); then
            echo "Error: Failed to reach $SELECTED_IP after ${WAITTIME}s."
            return 1
        fi
        sleep 1
    done

    echo "Found $SELECTED_ROBOT in $((SECONDS - start_time)) seconds!"
    echo
}

# Streams Sprout deploy_logs directly to Dropbox via rclone
_backup_sprout() {
    echo "This will stream $SELECTED_ROBOT ($SELECTED_REMOTE) logs directly to Dropbox."
    rinfo

    _wait_for_robot || return 1

    local MIN_AGE="1h"
    local EXTRA_FLAGS=(--order-by "name,asc")

    read -e -p "Do you want to change anything away from defaults? (y/n): " -i "n" responseExtraQs

    if [[ "$responseExtraQs" =~ ^[Yy] ]]; then
        read -e -p "What is the minimum age you want files to be? (1h): " -i "1h" MIN_AGE

        read -e -p "Do you want your files to sync newest to oldest? (n): " -i "n" responseNEW_TO_OLD
        if [[ "$responseNEW_TO_OLD" =~ ^[Yy] ]]; then
            EXTRA_FLAGS=(--order-by "name,desc")
        fi

        read -e -p "Do you want to run a dry run of the syncing process? (y/n): " -i "y" responseDryRun
        if [[ "$responseDryRun" =~ ^[Yy] ]]; then
            rclone copy "${SELECTED_REMOTE}:deploy_logs" "dropbox:SproutLogs" \
                --size-only --fast-list --no-traverse --transfers=4 --checkers=8 \
                --dry-run --min-age "$MIN_AGE" "${EXTRA_FLAGS[@]}" -P
        fi
    fi

    read -e -p "Would you like to continue and copy log files from $SELECTED_ROBOT to Dropbox? (y/n): " responseGoNogo

    case "$responseGoNogo" in
        [yY][eE][sS]|[yY])
            rclone copy "${SELECTED_REMOTE}:deploy_logs" "dropbox:SproutLogs" \
                --size-only --fast-list --no-traverse --transfers=4 --checkers=8 \
                --min-age "$MIN_AGE" "${EXTRA_FLAGS[@]}" -P
            echo
            echo "Syncing has finished."
            ;;
        *)
            echo "Cancelling sync."
            return 0
            ;;
    esac
}

# Generates journalctl boot log on G1 EDU and streams it to Dropbox via rclone
_backup_g1() {
    echo "This will create and stream $SELECTED_ROBOT ($SELECTED_REMOTE) network logs directly to Dropbox."
    rinfo

    _wait_for_robot || return 1

    local id_tag="${SELECTED_ROBOTID:-ETHERNET}"
    local log_filename="G1_${id_tag}_$(date +%Y%m%d_%H%M).txt"

    echo "Creating log file on G1: ~/$log_filename"
    ssh -t -o ConnectTimeout=5 "$SELECTED_TARGET" "sudo journalctl -b --no-pager -o short-iso > ~/$log_filename" || {
        echo "Error: Failed to generate journalctl log on $SELECTED_ROBOT."
        return 1
    }

    read -p "Running a dry run of the syncing process. Press Enter to continue."
    rclone copy "${SELECTED_REMOTE}:" "dropbox:G1Logs" \
        --include "G1_${id_tag}_*" --fast-list --no-traverse --dry-run -P -v

    echo
    read -e -p "Would you like to sync these files and run rclone? (y/n): " responseGoNogo

    case "$responseGoNogo" in
        [yY][eE][sS]|[yY])
            read -p "Proceeding to copy log files using rclone; press Enter to continue."
            echo
            rclone copy "${SELECTED_REMOTE}:" "dropbox:G1Logs" \
                --include "G1_${id_tag}_*" --fast-list --no-traverse -P -v
            echo
            echo "Syncing has finished."
            ;;
        *)
            echo "Cancelling sync."
            return 0
            ;;
    esac
}

# ==========================================
# 7. UPDATE ROBOT SOFTWARE
# ==========================================
# Routes update workflow based on whether active robot is a Sprout or G1 EDU or GO2 or R1
rupdate() {
    _check_robot || return 1

    if [[ "$SELECTED_ROBOT" == *"Sprout"* ]]; then
        _updateSprout
    elif [[ "$SELECTED_ROBOT" == *"G1"* || "$SELECTED_ROBOT" == *"Go2"* || "$SELECTED_ROBOT" == *"R1"* || "$SELECTED_ROBOT" == "Stompy" ]]; then
        _updateG1
    else
        echo "Unknown robot type: $SELECTED_ROBOT"
        return 1
    fi
}

# Searches for fauna-sdk-*.zip, replaces existing ~/fauna-sdk folder, verifies VERSION, and runs update.py
_updateSprout() {
    local sdk_dir="$HOME/fauna-sdk"
    local search_paths=("$HOME")

    read -p "Download the newest Sprout SDK at https://faunarobotics.com. Press Enter when download is complete or CTRL C to cancel."

    if command -v cmd.exe &> /dev/null; then
        local win_user
        win_user=$(cmd.exe /c "echo %USERNAME%" 2>/dev/null | tr -d '\r')
        [[ -d "/mnt/c/Users/$win_user/Downloads" ]] && search_paths+=("/mnt/c/Users/$win_user/Downloads")
    fi

    # 1. Find all fauna-sdk-*.zip archives across $HOME and Windows Downloads
    local zips=()
    while IFS= read -r z; do
        zips+=("$z")
    done < <(find "${search_paths[@]}" -maxdepth 1 -type f -iname "fauna-sdk-*.zip" 2>/dev/null | sort -V)

    local selected_zip=""
    if (( ${#zips[@]} == 1 )); then
        selected_zip="${zips[0]}"
    elif (( ${#zips[@]} > 1 )); then
        local latest_idx=${#zips[@]}
        echo "Multiple SDK zip archives found:"
        for i in "${!zips[@]}"; do
            printf "  %d) %s\n" "$((i + 1))" "${zips[$i]}"
        done

        while true; do
            read -e -p "Select archive to unzip (1-${latest_idx}) [${latest_idx}]: " -i "$latest_idx" zip_choice
            if [[ "$zip_choice" =~ ^[0-9]+$ ]] && (( zip_choice >= 1 && zip_choice <= latest_idx )); then
                selected_zip="${zips[$((zip_choice - 1))]}"
                break
            fi
            echo "Invalid selection. Enter a number between 1 and ${latest_idx}."
        done
    else
        read -e -p "No fauna-sdk zip found. Enter path to zip (or press Enter to use existing ~/fauna-sdk): " manual_zip
        selected_zip="${manual_zip/#\~/$HOME}"
    fi

    # 2. Remove existing ~/fauna-sdk folder and unzip the fresh archive
    if [[ -n "$selected_zip" ]]; then
        if [[ ! -f "$selected_zip" ]]; then
            echo "Error: Archive '$selected_zip' not found."
            return 1
        fi

        echo "Archive ready: $selected_zip"
        if [[ -d "$sdk_dir" ]]; then
            read -e -p "Existing '$sdk_dir' found. Delete it and unzip fresh copy? (y/n): " -i "y" confirm_replace
            if [[ "$confirm_replace" =~ ^[Yy] ]]; then
                rm -rf "$sdk_dir"
                unzip -q "$selected_zip" -d "$HOME" || {
                    echo "Error: Failed to unzip '$selected_zip'."
                    return 1
                }
                echo "Extracted fresh SDK to '$sdk_dir'."
            else
                echo "Keeping existing '$sdk_dir' folder."
            fi
        else
            unzip -q "$selected_zip" -d "$HOME" || {
                echo "Error: Failed to unzip '$selected_zip'."
                return 1
            }
            echo "Extracted SDK to '$sdk_dir'."
        fi
    fi

    # 3. Verify ~/fauna-sdk and VERSION file exist
    if [[ ! -d "$sdk_dir" ]]; then
        echo "Error: Directory '$sdk_dir' does not exist."
        return 1
    fi

    local version_file="$sdk_dir/VERSION"
    if [[ ! -f "$version_file" ]]; then
        echo "Error: VERSION file not found inside '$sdk_dir'."
        return 1
    fi

    local sdk_version
    sdk_version=$(tr -d '\r\n' < "$version_file")

    # 4. Confirm target robot and SDK version before running update
    echo "-----------------------------------"
    echo "Target Robot: $SELECTED_ROBOT ($SELECTED_IP)"
    echo "SDK Path:     $sdk_dir"
    echo "SDK Version:  $sdk_version"
    echo "-----------------------------------"

    read -e -p "Proceed with updating $SELECTED_ROBOT to v${sdk_version}? (y/n): " -i "y" confirm_update
    if [[ ! "$confirm_update" =~ ^[Yy] ]]; then
        echo "Update cancelled."
        return 0
    fi

    # 5. Run uv update inside a subshell so current directory stays unchanged
    (
        cd "$sdk_dir" || exit 1
        uv run scripts/update.py "$SELECTED_IP"
    )
}

# Placeholder for future G1 EDU update workflow
_updateG1() {
    echo "G1 EDU update is not configured yet (Active: $SELECTED_ROBOT)."
    return 1
}


# ==========================================
# 8. DEPLOY SPROUT .BASH_PROFILE
# ==========================================
# Helper to pick one or multiple Sprouts (defaults to active $SELECTED_ROBOT)
_select_target_sprouts() {
    TARGET_INDICES=()
    _load_robot_roster || return 1

    # If an active Sprout is already selected, offer to use it or pick specific Sprouts
    if [[ -n "$SELECTED_ROBOT" && "$SELECTED_ROBOT" == *"Sprout"* ]]; then
        read -e -p "Deploy to active robot '$SELECTED_ROBOT' only? (y = active robot, n = pick specific Sprouts): " -i "y" use_active
        if [[ "$use_active" =~ ^[Yy] ]]; then
            for i in "${!ROBOT_NAMES[@]}"; do
                if [[ "${ROBOT_NAMES[$i]}" == "$SELECTED_ROBOT" ]]; then
                    TARGET_INDICES+=("$i")
                    return 0
                fi
            done
        fi
    fi

    # Otherwise list all Sprouts with configured IPs
    echo "Available Sprouts:"
    for i in "${!ROBOT_NAMES[@]}"; do
        [[ "${ROBOT_NAMES[$i]}" != *"Sprout"* ]] && continue
        [[ -z "${ROBOT_IPS[$i]}" ]] && continue
        printf "  %2d) %-20s (%s)\n" "$((i + 1))" "${ROBOT_NAMES[$i]}" "${ROBOT_IPS[$i]}"
    done

    read -e -p "Enter Sprout numbers separated by spaces (e.g., '2 3 4'): " selections
    for num in $selections; do
        if [[ "$num" =~ ^[0-9]+$ ]] && (( num >= 1 && num <= ${#ROBOT_NAMES[@]} )); then
            local idx=$((num - 1))
            if [[ "${ROBOT_NAMES[$idx]}" != *"Sprout"* ]]; then
                echo "Skipping #${num} (${ROBOT_NAMES[$idx]} - not a Sprout)."
            elif [[ -z "${ROBOT_IPS[$idx]}" ]]; then
                echo "Skipping #${num} (${ROBOT_NAMES[$idx]} - no IP configured)."
            else
                TARGET_INDICES+=("$idx")
            fi
        else
            echo "Skipping invalid selection: $num"
        fi
    done

    (( ${#TARGET_INDICES[@]} > 0 )) || { echo "No valid Sprouts selected."; return 1; }
}

# Syncs ~/MoS-Robots/.bash_profile_sprout to ~/.bash_profile on selected Sprout(s)
rprofile() {
    local local_profile="$_ROBOT_ENV_DIR/.bash_profile_sprout"
    if [[ ! -f "$local_profile" ]]; then
        echo "Error: Local profile not found at '$local_profile'."
        return 1
    fi

    local TARGET_INDICES=()
    _select_target_sprouts || return 1

    for idx in "${TARGET_INDICES[@]}"; do
        local r_name="${ROBOT_NAMES[$idx]}"
        local r_target="${ROBOT_USERS[$idx]}@${ROBOT_IPS[$idx]}"

        SELECTED_ROBOT="$r_name" _check_wifi || continue

        echo "-----------------------------------"
        echo "Deploying .bash_profile_sprout -> $r_name ($r_target)"
        scp -o ConnectTimeout=5 "$local_profile" "${r_target}:~/.bash_profile" && \
            echo "Success: Updated ~/.bash_profile on $r_name." || \
            echo "Error: Failed to update $r_name."
    done
}


# ==========================================
# 9. DEPLOY MOS-REASONER TO SPROUT(S)
# ==========================================
# Defaults to deploying the highest version from MoS-Reasoner-Versions/, or shows other options if declined
rreasoner() {
    local reasoner_dir="$_ROBOT_ENV_DIR/MoS-Reasoner"
    local versions_dir="$_ROBOT_ENV_DIR/MoS-Reasoner-Versions"

    if [[ ! -d "$reasoner_dir" ]]; then
        echo "Error: 'MoS-Reasoner' folder not found at '$reasoner_dir'."
        return 1
    fi

    # 1. Scan MoS-Reasoner-Versions/ for versioned files sorted lowest -> highest
    local versions=()
    if [[ -d "$versions_dir" ]]; then
        while IFS= read -r f; do
            versions+=("$f")
        done < <(find "$versions_dir" -maxdepth 1 -type f -name "reasoner_main_v*.py" 2>/dev/null | sort -V)
    fi

    if (( ${#versions[@]} > 0 )); then
        local max_idx=${#versions[@]}
        local latest_file="${versions[$((max_idx - 1))]}"
        local latest_name
        latest_name=$(basename "$latest_file")

        # Prompt to deploy the newest version by default
        read -e -p "Deploy newest version '$latest_name'? (y = yes, n = choose different version): " -i "y" use_latest

        if [[ "$use_latest" =~ ^[Yy] ]]; then
            cp "$latest_file" "$reasoner_dir/reasoner_main.py" || {
                echo "Error: Failed to copy '$latest_name' into MoS-Reasoner/reasoner_main.py."
                return 1
            }
            echo "Updated MoS-Reasoner/reasoner_main.py <- $latest_name"
        else
            # Show all options if user chooses 'n'
            echo "Available reasoner versions in 'MoS-Reasoner-Versions/':"
            echo "  0) Keep current MoS-Reasoner/reasoner_main.py as-is"
            for i in "${!versions[@]}"; do
                printf "  %d) %s\n" "$((i + 1))" "$(basename "${versions[$i]}")"
            done

            while true; do
                read -e -p "Select version to deploy (0 to keep current, or 1-${max_idx}): " choice
                if [[ "$choice" == "0" ]]; then
                    if [[ ! -f "$reasoner_dir/reasoner_main.py" ]]; then
                        echo "Error: No existing 'reasoner_main.py' found in '$reasoner_dir'."
                        continue
                    fi
                    echo "Keeping existing MoS-Reasoner/reasoner_main.py as-is."
                    break
                elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= max_idx )); then
                    local selected_file="${versions[$((choice - 1))]}"
                    local chosen_name
                    chosen_name=$(basename "$selected_file")
                    cp "$selected_file" "$reasoner_dir/reasoner_main.py" || {
                        echo "Error: Failed to copy '$chosen_name' into MoS-Reasoner/reasoner_main.py."
                        return 1
                    }
                    echo "Updated MoS-Reasoner/reasoner_main.py <- $chosen_name"
                    break
                fi
                echo "Invalid selection. Enter 0 or a number between 1 and ${max_idx}."
            done
        fi
    else
        if [[ ! -f "$reasoner_dir/reasoner_main.py" ]]; then
            echo "Error: No 'reasoner_main.py' found in '$reasoner_dir' and no versions in '$versions_dir'."
            return 1
        fi
        echo "No versioned files in 'MoS-Reasoner-Versions/'; deploying existing MoS-Reasoner/reasoner_main.py."
    fi

    # 2. Pick target Sprout(s) using the shared multi-select helper
    local TARGET_INDICES=()
    _select_target_sprouts || return 1

    # 3. Sync clean MoS-Reasoner folder directly to ~/MoS-Reasoner on each selected Sprout
    for idx in "${TARGET_INDICES[@]}"; do
        local r_name="${ROBOT_NAMES[$idx]}"
        local r_target="${ROBOT_USERS[$idx]}@${ROBOT_IPS[$idx]}"

        SELECTED_ROBOT="$r_name" _check_wifi || continue

        echo "-----------------------------------"
        echo "Syncing MoS-Reasoner -> $r_name (${r_target}:~/MoS-Reasoner/)"
        rsync -avz --delete --progress \
            --exclude=".venv/" \
            --exclude="__pycache__/" \
            --exclude=".git/" \
            -e "ssh -o ConnectTimeout=5" \
            "${reasoner_dir}/" "${r_target}:~/MoS-Reasoner/" && \
            echo "Success: Deployed MoS-Reasoner to $r_name!" || \
            echo "Error: Failed to sync MoS-Reasoner to $r_name."
    done
}


# ==========================================
# 10. RUN REASONER ON ACTIVE SPROUT
# ==========================================
# Starts MoS-Reasoner interactively on the active Sprout, logs output locally, and stops on Ctrl+C
rstartreasoner() {
    _check_robot || return 1

    if [[ "$SELECTED_ROBOT" != *"Sprout"* ]]; then
        echo "Error: 'rstartreasoner' is only configured for Sprout robots (Active: $SELECTED_ROBOT)."
        return 1
    fi

    local base_dir="${_ROBOT_ENV_DIR:-$HOME/MoS-Robots}"
    local log_dir="$base_dir/reasoner_logs"
    mkdir -p "$log_dir"

    # Sanitize robot name (e.g., "Blue Sprout" -> "Blue_Sprout", "Sprout (Ethernet)" -> "Sprout_Ethernet")
    local robot_name_clean="${SELECTED_ROBOT// /_}"
    robot_name_clean="${robot_name_clean//[()]/}"

    # Build filename: Logs_Reasoner_<RobotName>_<ID>_YYYYMMDD_HHMMSS.log
    local id_part="${SELECTED_ROBOTID:+_ID${SELECTED_ROBOTID}}"
    local log_file="$log_dir/Logs_Reasoner_${robot_name_clean}${id_part}_DATE$(date +%Y%m%d_%H%M%S).log"

    rinfo
    echo "Starting MoS-Reasoner on $SELECTED_ROBOT... (Press Ctrl+C to stop)"
    echo "Saving log to: $log_file"
    echo "-----------------------------------"

    # -t: TTY for Ctrl+C | bash -lic: load ROS2 profile | tee: print live & save to local log
    ssh -t -o ConnectTimeout=5 "$SELECTED_TARGET" "bash -lic 'cd ~/MoS-Reasoner && uv run --no-project reasoner_main.py'" 2>&1 | tee "$log_file"

    echo
    echo "-----------------------------------"
    echo "Stopped MoS-Reasoner on $SELECTED_ROBOT."
    echo "Log saved: $log_file"
}
