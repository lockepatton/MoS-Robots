# ~/scripts/robot_env.sh
# Source this file in ~/.bashrc:  source ~/scripts/robot_env.sh

# ==========================================
# 1. QUICK REFERENCE HELP
# ==========================================
# Displays all available robot toolkit commands in the terminal
rhelp() {
    echo "Robot Toolkit Commands:"
    echo "  rstatus [--live]         - Check online/offline status of all robots"
    echo "  pickrobot                - Live-scan and select active robot"
    echo "  rinfo                    - Show currently selected robot details"
    echo "  rssh [cmd]               - SSH into active robot (or run remote command)"
    echo "  rping [flags]            - Ping active robot"
    echo "  rscp <src> [dst]         - Copy files (prefix remote path with r:)"
    echo "  rbackup                  - Backup logs to Dropbox (auto-detects Sprout vs G1)"
}

# ==========================================
# 2. SHARED ROBOT ROSTER & STATUS SCANNER
# ==========================================
# Populates global arrays with names, serial IDs, IPs, rclone remotes, and SSH users
# Path to external robot roster CSV
export ROBOT_CSV="${ROBOT_CSV:-$HOME/scripts/robots.csv}"

# Reads robot definitions from ROBOT_CSV into aligned global arrays
_load_robot_roster() {
    ROBOT_NAMES=()
    ROBOT_IDS=()
    ROBOT_IPS=()
    ROBOT_REMOTES=()
    ROBOT_USERS=()

    if [[ ! -f "$ROBOT_CSV" ]]; then
        echo "Error: Robot CSV file not found at '$ROBOT_CSV'."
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
# Routes backup workflow based on whether active robot is a Sprout or G1 EDU
rbackup() {
    _check_robot || return 1

    if [[ "$SELECTED_ROBOT" == *"Sprout"* ]]; then
        _backup_sprout
    elif [[ "$SELECTED_ROBOT" == *"G1"* || "$SELECTED_ROBOT" == "Stompy" ]]; then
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
    ssh -o ConnectTimeout=5 "$SELECTED_TARGET" "sudo journalctl -b --no-pager -o short-iso > ~/$log_filename" || {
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
