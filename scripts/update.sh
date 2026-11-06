#!/bin/bash
# update.sh - Advanced functional update & maintenance system
# Optimized with global error trapping and non-interactive automation.

clear
# --- Core Environment Import ---
# Minimal import: Variables come from .zshenv, functions from core.sh
DOTFILES_DIR="${DOTFILES_DIR:-$HOME/dotfiles}"
source "$DOTFILES_DIR/core.sh" || { echo "Core environment not found"; exit 1; }

# Global error counter to track failures across steps without stopping execution
ERROR_COUNT=0
typeset -a ERROR_LIST

# --- 🚨 Error Handling Strategy ---
# Global error trap & custom handler: Catches unhandled critical failures
# (e.g., syntax/runtime crashes, missing dependencies, or unexpected shell errors)
# and safely terminates the script with a systemd-compatible exit code.
_on_error() {
    local exit_code=$?
    local line_number=$1
    local command="$2"

    # Log the failure with technical details
    log_error "Critical failure in update script!"
    log_debug "Exit Code: $exit_code | Line: $line_number | Command: '$command'"

    # Send desktop notification via core.sh utility
    send_notification "Update Failed" "Error at line $line_number: $command" "critical"

    # Ensure the service signals failure to systemd
    exit 1
}

# Set trap to catch any command that returns a non-zero exit status
trap '_on_error ${LINENO} "$BASH_COMMAND"' ERR

# --- 0. Logging & Mode Setup ---
setup_env() {
    MODE="light"
    [[ "$1" == "--full" ]] && MODE="full"

    # 1. Create a unique timestamp for the file name (Year-Month-Day_Hour-Minute-Second)
    local timestamp=$(date +"%Y-%m-%d_%H-%M-%S")

    # 2. Build the dynamic log name
    local log_name="update-${timestamp}-${MODE}.log"

    # 3. Pass it to core.sh function as it is
    prepare_logging "updates" "$log_name"

    # Redirect all output (stdout & stderr) to this new unique file
    exec > >(tee -a "$CURRENT_LOG_FILE") 2>&1

    log_info "===== UPDATE STARTED AT $(date) [Mode: $MODE] ====="
    log_debug "Mode: $MODE | User: $REAL_USER | Home: $REAL_HOME"
}

# --- 🛡️ Pacman Lock Management ---
# Checks for existing pacman database locks and manages conflicts intelligently
handle_pacman_lock() {
    local lock_file="/var/lib/pacman/db.lck"

    if [[ -f "$lock_file" ]]; then
        log_warn "⚠️ Pacman lock file detected: $lock_file"

        # Identify the process ID (PID) holding the lock file
        local pid=$(sudo fuser "$lock_file" 2>/dev/null | awk '{print $NF}')

        if [[ -n "$pid" ]]; then
            # Get the command name of the blocking process
            local process_name=$(ps -p "$pid" -o comm=)

            # --- 🛡️ Yield Logic (Conflict Resolution) ---
            # If the full update service is active, we should yield without error.
            # This prevents two update processes from fighting over the database.
            if systemctl is-active -q update-full.service; then
                log_info "🛡️ Full update is currently in progress. Light update will exit to avoid conflict."
                send_notification "Update Deferred" "Light update skipped because a Full update is running. ⏳" "low"
                exit 0
            fi

            # --- 🛑 Forceful Takeover (System Updaters) ---
            # If the lock is held by generic system updaters (PackageKit, Discover, etc.)
            log_success "🛑 Found active system process '$process_name' (PID: $pid). Terminating to take control..."

            # Graceful termination first
            sudo kill -15 "$pid"
            sleep 2

            # Force kill if still alive
            if ps -p "$pid" > /dev/null; then
                log_debug "Process $pid still alive, forcing kill..."
                sudo kill -9 "$pid" 2>/dev/null
            fi
        fi

        # Remove the lock file to proceed with our controlled script execution
        log_info "🔓 Removing lock file to proceed with custom update script..."
        sudo rm -f "$lock_file"

        # Notify only if we had to forcibly kill a third-party system process
        if [[ "$process_name" != "pacman" && "$process_name" != "yay" ]]; then
            send_notification "Security Alert" "External process ($process_name) was terminated to prioritize your update script. 🛡️" "normal" "dialog-warning"
        fi
    fi
}

# --- 1. System Packages ---
update_os() {
    log_info ">>> [STEP 1] OS Update & Sync [Mode: $MODE]"

    # --- Network Guard ---
    log_debug "Validating internet connectivity..."
    if ! ping -c 1 8.8.8.8 &>/dev/null; then
        log_error "Network is unreachable. Skipping updates."
        _on_error ${LINENO} "NetworkCheck (No Internet)"
    fi

    # Check the db.lck file if exist remove it
    handle_pacman_lock

    if [[ "$MODE" == "full" ]]; then
        log_info "🌐 [PACMAN] Refreshing mirrors..."
        sudo pacman-mirrors --fasttrack 10
    fi

    # --- Pacman Upgrade ---
    log_info "📦 [PACMAN] Running system upgrade..."
    if sudo pacman -Syyu --noconfirm; then
        log_success "📦 [PACMAN] System packages updated."
    else
        log_error "❌ [PACMAN] System packages upgrade failed or package conflict detected!"
        ((ERROR_COUNT++))
        ERROR_LIST+=("1.1 System Packages (Pacman Upgrade)")
    fi

    # --- YAY / AUR Upgrade ---
    log_info "📦 [YAY] Running AUR upgrade (as user)..."
    # Using </dev/null to prevent hanging on interactive prompts (e.g. PGP keys)
    if run_as_user "yay -Syu --noconfirm --needed </dev/null"; then
        log_success "📦 [YAY] AUR Packages updated."
    else
        log_error "❌ [YAY] AUR packages upgrade failed!"
        ((ERROR_COUNT++))
        ERROR_LIST+=("1.2 AUR Packages (Yay Upgrade)")
    fi

    # --- Flatpak Upgrade ---
    if command -v flatpak >/dev/null 2>&1; then
        log_info "📦 [FLATPAK] Checking for updates..."
        if flatpak update -y; then
            log_success "📦 [FLATPAK] Runtimes updated."
        else
            log_error "❌ [FLATPAK] Flatpak runtimes upgrade failed!"
            ((ERROR_COUNT++))
            ERROR_LIST+=("1.3 Flatpak Runtimes")
        fi
    fi
}

# --- 2. Runtimes & Tooling ---
update_tooling() {
    log_info ">>> [STEP 2] Updating Runtimes & Tooling..."

    if command -v bun >/dev/null 2>&1; then
        log_info "🚀 [BUN] Upgrading..."
        if run_as_user "bun upgrade"; then
            log_success "🚀 [BUN] Runtime upgraded."
        else
            log_error "❌ [BUN] Runtime upgrade failed!"
            ((ERROR_COUNT++))
            ERROR_LIST+=("2.1 Tooling (Bun Upgrade)")
        fi
    fi

    if command -v pnpm >/dev/null 2>&1; then
        log_info "🟡 [PNPM] Upgrading binary and global packages..."
        if run_as_user "pnpm self-update && pnpm update -g && pnpm store prune"; then
            log_success "🟡 [PNPM] Binary and global packages upgraded."
        else
            log_error "❌ [PNPM] Binary and global packages upgrade failed!"
            ((ERROR_COUNT++))
            ERROR_LIST+=("2.2 Tooling (PNPM Update)")
        fi
    fi

    if command -v rustup >/dev/null 2>&1; then
        log_info "🦀 [RUST] Updating stable toolchain..."
        if run_as_user "rustup update stable"; then
            log_success "🦀 [RUST] Toolchain updated."
        else
            log_error "❌ [RUST] Toolchain update failed!"
            ((ERROR_COUNT++))
            ERROR_LIST+=("2.3 Tooling (Rustup Update)")
        fi
    fi

    if command -v fnm >/dev/null 2>&1 && command -v npm >/dev/null 2>&1; then
        # Dynamically detect current node version
        local current_node=$(run_as_user "eval \"\$(fnm env)\" && fnm current")
        log_info "🟢 [NPM/FNM] Updating global packages for $current_node..."

        # Export fnm path and evaluate environment variables inside a bash subshell
        if run_as_user bash -c "export PATH=\"\$HOME/.local/share/fnm:\$PATH\" && \
                    eval \"\$(fnm env)\" && \
                    npm update -g --no-audit --no-fund && \
                    npm cache verify"; then
            log_success "🟢 [NPM/FNM] Global NPM packages updated successfully for $current_node."
        else
            log_error "❌ [NPM/FNM] Global NPM packages update failed for $current_node!"
            ((ERROR_COUNT++))
            ERROR_LIST+=("2.4 Tooling (NPM/FNM Global Packages)")
        fi
    fi
}

# --- 3. Deep Maintenance & Cleanup ---
run_maintenance() {
    log_info ">>> [STEP 3] Maintenance & Cleanup..."
    if [[ "$MODE" != "full" ]]; then
        log_debug "Skipping deep maintenance in light mode."
        return
    fi

    log_info "🧹 [CLEANUP] Removing old caches and orphaned packages..."

    # Cache & Space
    sudo paccache -rk 2

    # Orphaned Packages
    local orphans=$(pacman -Qdtq)
    [[ -n "$orphans" ]] && sudo pacman --noconfirm -Rs $orphans </dev/null
    log_success "✅ System package cache and orphans cleaned."

    log_info "🧹 [CLEANUP] Removing node_modules in Projects..."
    # Node Modules Cleanup (Desktop/Projects)
    PROJECTS_DIR="$REAL_HOME/Desktop/Projects"
    if [ -d "$PROJECTS_DIR" ] && command -v fd >/dev/null 2>&1; then
        log_debug "Scanning $PROJECTS_DIR for node_modules to delete..."
        run_as_user fd -H -t d node_modules "$PROJECTS_DIR" --changed-before 7d -X rm -rf
        log_success "✅ Old node_modules directories purged from projects."
    fi

    log_success "✅ Deep maintenance cycle finished successfully."
}

# --- 4. Health & Security Controls ---
check_health() {
    log_info ">>> Security & Health Checks"

    # Security
    systemctl is-active -q ufw && log_success "  ✅ UFW active"
    systemctl is-active -q usbguard && log_success "  ✅ USBGuard active$"

    # Space Check
    local root_available=$(df -h / | awk 'NR==2 {print $4}')
    log_info "🗂️  Available space on '/': ${GREEN}$root_available${NC}"

    # Failed Services
    local failed_system=$(systemctl --failed --no-legend)
    if [[ -n "$failed_system" ]]; then
        log_error "❌ Failed SYSTEM services:\n$failed_system"
        sudo systemctl reset-failed
    else
        log_debug "No failed system services found."
    fi
}

# --- Main Logic ---
main() {
    setup_env "$1"

    update_os
    update_tooling
    run_maintenance
    check_health

    # Final Evaluation & Error Summary Report
    if [[ $ERROR_COUNT -eq 0 ]]; then
        log_success "===== UPDATE COMPLETED SUCCESSFULLY AT $(date) ====="
        log_info "Log location: ${YELLOW}$CURRENT_LOG_FILE${NC}"
        send_notification "Update Complete" "System maintenance ($MODE mode) finished successfully! ✅" "normal" "emblem-ok"
    else
        log_error "⚠️ ===== UPDATE COMPLETED WITH $ERROR_COUNT ERROR(S) AT $(date) ====="
        log_error "Failed Sections / Components Summary:"

        local idx=1
        for err in "${ERROR_LIST[@]}"; do
            log_error "  $idx. $err"
            ((idx++))
        done

        log_info "Log location: ${YELLOW}$CURRENT_LOG_FILE${NC}"
        send_notification "Update Finished with Errors" "Finished with $ERROR_COUNT error(s). Check logs! ⚠️" "normal" "dialog-warning"
    fi
}

main "$@"
