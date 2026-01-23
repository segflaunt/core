#!/bin/bash
# ASB Autopilot - Dynamic Pricing + Rebalance Alerts
# Monitors inventory and adjusts spread automatically

set -euo pipefail

# ============ CONFIGURATION ============
ASB_BIN="/home/core/projects/crypto-tools/eigenwallet/target/release/asb"
CONFIG="/home/core/.config/asb/mainnet/config.toml"
DATA_DIR="/home/core/.local/share/asb/mainnet"
LOG_FILE="$DATA_DIR/autopilot.log"
STATE_FILE="$DATA_DIR/autopilot.state"

# Your addresses
ASB_XMR_ADDRESS="42odU7SEPCxB6ULFaDu2osQQfAWCBcAp2b1rhqtgnBAm3sbSzweTjSVhRo6RYPoRz17vz2yxF7wixQNB8bQT2wgfAicaFa6"
BTC_PAYOUT_ADDRESS="bc1q0wk2sn7jq4h6gzel4jqmvgfu92jwam28kfjt2q"

# Inventory thresholds (XMR)
XMR_CRITICAL="0.5"      # Critical low - max spread, alert
XMR_LOW="2.0"           # Low - high spread
XMR_NORMAL="5.0"        # Normal - standard spread
XMR_HIGH="15.0"         # High - low spread to move inventory

# Dynamic spread tiers
SPREAD_CRITICAL="0.05"  # 5% - inventory critical
SPREAD_HIGH="0.035"     # 3.5% - inventory low
SPREAD_NORMAL="0.025"   # 2.5% - inventory normal
SPREAD_LOW="0.015"      # 1.5% - inventory high, compete for volume

# Profitability settings
MIN_PROFIT_SPREAD="0.01"        # 1% absolute floor - never go below this
SURVIVAL_SPREAD="0.005"         # 0.5% survival mode - only when rebalancing needed
BTC_FEE_SATS_PER_VB="20"        # Conservative fee estimate (sat/vB)
SWAP_TX_VBYTES="250"            # Approximate swap tx size
MIN_SWAP_XMR="0.1"              # Minimum XMR per swap

# Trading mode: "profit" (normal) or "survival" (rebalancing, accept lower margins)
TRADING_MODE="profit"

# ============ FUNCTIONS ============

log() {
    echo "[$(date -Iseconds)] $*" | tee -a "$LOG_FILE"
}

alert() {
    log "ALERT: $*"
    # Add your notification method here:
    # - Desktop notification: notify-send "ASB Alert" "$*"
    # - Telegram: curl -s "https://api.telegram.org/bot$TOKEN/sendMessage?chat_id=$CHAT&text=$*"
    # - Email: echo "$*" | mail -s "ASB Alert" you@example.com
}

is_asb_running() {
    pgrep -f "asb.*start" > /dev/null 2>&1
}

get_xmr_balance() {
    # Get unlocked XMR balance (spendable) from logs
    # New format: {"message":"Monero wallet balance","total":"X XMR","unlocked":"Y XMR"}
    # Old format: {"message":"Unlocked Monero balance is X, total balance is","total":"Y XMR"}
    local balance
    # Try new format first (has "unlocked" field)
    balance=$(grep '"unlocked":' "$DATA_DIR/logs/swap-all.log" 2>/dev/null | \
        tail -1 | grep -oP '"unlocked":"\K[0-9.]+' || echo "")
    # Fallback to old format
    if [ -z "$balance" ]; then
        balance=$(grep "Unlocked Monero balance is" "$DATA_DIR/logs/swap-all.log" 2>/dev/null | \
            tail -1 | grep -oP '"message":"Unlocked Monero balance is \K[0-9.]+' || echo "0")
    fi
    echo "${balance:-0}"
}

get_xmr_total() {
    # Get total XMR balance (includes locked) from logs
    local balance
    balance=$(grep '"total":' "$DATA_DIR/logs/swap-all.log" 2>/dev/null | \
        tail -1 | grep -oP '"total":"\K[0-9.]+' || echo "0")
    echo "${balance:-0}"
}

get_btc_balance() {
    # Get BTC balance from logs
    # Format: {"message":"Bitcoin wallet balance","bitcoin_balance":"X BTC"}
    local balance
    balance=$(grep '"bitcoin_balance":' "$DATA_DIR/logs/swap-all.log" 2>/dev/null | \
        tail -1 | grep -oP '"bitcoin_balance":"\K[0-9.]+' || echo "0")
    echo "${balance:-0}"
}

get_current_spread() {
    grep "^ask_spread" "$CONFIG" | sed 's/.*= *//'
}

get_completed_swaps() {
    # Count completed swaps from database
    sqlite3 "$DATA_DIR/sqlite" "SELECT COUNT(*) FROM swap_states WHERE state LIKE '%redeemed%';" 2>/dev/null || echo "0"
}

get_btc_fee_rate() {
    # Try to get current fee rate from mempool.space API, fallback to conservative default
    local fee_rate
    fee_rate=$(curl -sf --max-time 5 "https://mempool.space/api/v1/fees/recommended" 2>/dev/null | \
        grep -oP '"halfHourFee":\K[0-9]+' || echo "$BTC_FEE_SATS_PER_VB")
    echo "${fee_rate:-$BTC_FEE_SATS_PER_VB}"
}

estimate_swap_cost_percent() {
    # Estimate total cost of a swap as percentage of swap value
    # Costs: BTC tx fees (lock + redeem), XMR tx fee (negligible)
    local swap_btc="$1"
    local fee_rate
    fee_rate=$(get_btc_fee_rate)

    # ~2 BTC transactions per swap (lock + redeem), ~250 vbytes each
    local total_fee_sats=$((fee_rate * SWAP_TX_VBYTES * 2))
    local total_fee_btc=$(echo "scale=8; $total_fee_sats / 100000000" | bc)

    # Cost as percentage of swap value
    if (( $(echo "$swap_btc > 0" | bc -l) )); then
        echo "scale=4; $total_fee_btc / $swap_btc" | bc
    else
        echo "0.01"  # Default 1% if we can't calculate
    fi
}

is_profitable() {
    # Check if trading at current spread would be profitable
    local spread="$1"
    local min_spread

    if [ "$TRADING_MODE" = "survival" ]; then
        min_spread="$SURVIVAL_SPREAD"
    else
        min_spread="$MIN_PROFIT_SPREAD"
    fi

    # Spread must exceed minimum profit threshold
    if (( $(echo "$spread >= $min_spread" | bc -l) )); then
        return 0  # Profitable
    else
        return 1  # Not profitable
    fi
}

set_trading_mode() {
    local mode="$1"
    TRADING_MODE="$mode"
    log "Trading mode set to: $mode"
}

calculate_spread() {
    local xmr="$1"
    local base_spread min_allowed

    # Determine base spread from inventory level
    if (( $(echo "$xmr < $XMR_CRITICAL" | bc -l) )); then
        base_spread="$SPREAD_CRITICAL"
    elif (( $(echo "$xmr < $XMR_LOW" | bc -l) )); then
        base_spread="$SPREAD_HIGH"
    elif (( $(echo "$xmr < $XMR_NORMAL" | bc -l) )); then
        base_spread="$SPREAD_NORMAL"
    else
        base_spread="$SPREAD_LOW"
    fi

    # Enforce minimum profit spread (unless survival mode)
    if [ "$TRADING_MODE" = "survival" ]; then
        min_allowed="$SURVIVAL_SPREAD"
    else
        min_allowed="$MIN_PROFIT_SPREAD"
    fi

    # Never go below minimum profitable spread
    if (( $(echo "$base_spread < $min_allowed" | bc -l) )); then
        echo "$min_allowed"
    else
        echo "$base_spread"
    fi
}

update_spread() {
    local new_spread="$1"
    local current_spread
    current_spread=$(get_current_spread)

    if [ "$current_spread" = "$new_spread" ]; then
        return 0
    fi

    log "Adjusting spread: $current_spread -> $new_spread"
    sed -i "s/^ask_spread = .*/ask_spread = $new_spread/" "$CONFIG"

    if is_asb_running; then
        log "Restarting ASB to apply new spread..."
        pkill -f "asb.*start" || true
        sleep 3
        nohup "$ASB_BIN" --config "$CONFIG" start >> "$DATA_DIR/asb.out" 2>&1 &
        sleep 5
        if is_asb_running; then
            log "ASB restarted successfully"
        else
            alert "ASB failed to restart!"
        fi
    fi
}

check_inventory() {
    local xmr xmr_total btc spread_needed fee_rate

    xmr=$(get_xmr_balance)
    xmr_total=$(get_xmr_total)
    btc=$(get_btc_balance)
    fee_rate=$(get_btc_fee_rate)

    log "Inventory check - XMR: $xmr unlocked ($xmr_total total), BTC: $btc, Fee: ${fee_rate} sat/vB, Mode: $TRADING_MODE"

    # === TRADING MODE MANAGEMENT ===

    # Check if we need to enter survival mode (rebalancing)
    # Survival mode: we have BTC to convert back to XMR, accept lower margins
    if (( $(echo "$btc > 0.01" | bc -l) )) && (( $(echo "$xmr < $XMR_LOW" | bc -l) )); then
        if [ "$TRADING_MODE" != "survival" ]; then
            set_trading_mode "survival"
            alert "Entering SURVIVAL mode - BTC accumulated ($btc), XMR low ($xmr) - rebalance needed!"
        fi
    # Exit survival mode when inventory is healthy
    elif (( $(echo "$xmr >= $XMR_LOW" | bc -l) )) && [ "$TRADING_MODE" = "survival" ]; then
        set_trading_mode "profit"
        log "Exiting survival mode - inventory healthy"
    fi

    # === INVENTORY ALERTS ===

    if (( $(echo "$xmr < $XMR_CRITICAL" | bc -l) )); then
        if (( $(echo "$xmr_total > $xmr" | bc -l) )); then
            log "XMR unlocked is low ($xmr) but $xmr_total total - funds pending unlock"
        else
            alert "XMR inventory CRITICAL ($xmr XMR) - rebalance urgently!"
        fi
    elif (( $(echo "$xmr < $XMR_LOW" | bc -l) )); then
        log "XMR inventory low ($xmr XMR) - consider rebalancing"
    fi

    if (( $(echo "$btc > 0.01" | bc -l) )); then
        log "BTC accumulated ($btc BTC) - ready for rebalance to XMR"
    fi

    # === PROFITABILITY CHECK ===

    spread_needed=$(calculate_spread "$xmr")

    # Check if we can trade profitably
    if ! is_profitable "$spread_needed"; then
        log "WARNING: Spread $spread_needed below minimum profit threshold"
        if [ "$TRADING_MODE" = "survival" ]; then
            log "Survival mode active - accepting lower margins for rebalancing"
        else
            # In profit mode, enforce minimum
            spread_needed="$MIN_PROFIT_SPREAD"
            log "Enforcing minimum profit spread: $spread_needed"
        fi
    fi

    # === CHECK LOG FRESHNESS ===
    # If ASB logs are stale, the data above is unreliable
    local log_age_seconds
    log_age_seconds=$(( $(date +%s) - $(stat -c %Y "$DATA_DIR/logs/swap-all.log" 2>/dev/null || echo 0) ))

    if (( log_age_seconds > 600 )); then  # 10 minutes
        log "WARNING: ASB logs are ${log_age_seconds}s old - ASB may have crashed"
        if ! is_asb_running; then
            alert "ASB is dead (logs stale ${log_age_seconds}s) - restarting via systemctl"
            systemctl --user restart asb.service 2>/dev/null || true
            sleep 10
        fi
        return 0  # Skip further checks until fresh data
    fi

    # === NO INVENTORY = NO TRADING ===
    # Note: We no longer kill ASB - systemd manages it. Just alert.

    if (( $(echo "$xmr < $MIN_SWAP_XMR" | bc -l) )); then
        log "Insufficient XMR to trade ($xmr < $MIN_SWAP_XMR)"
        alert "Low inventory warning - only $xmr XMR available"
        return 0
    fi

    # === APPLY SPREAD ===

    update_spread "$spread_needed"

    # Ensure ASB is running if we have inventory (via systemd)
    if ! is_asb_running; then
        log "ASB not running but we have inventory - starting via systemctl..."
        systemctl --user start asb.service 2>/dev/null || {
            # Fallback to direct start if systemd not available
            nohup "$ASB_BIN" --config "$CONFIG" start >> "$DATA_DIR/asb.out" 2>&1 &
        }
        sleep 5
        is_asb_running && log "ASB started" || alert "ASB failed to start!"
    fi
}

show_status() {
    local xmr xmr_total btc spread swaps fee_rate

    xmr=$(get_xmr_balance)
    xmr_total=$(get_xmr_total)
    btc=$(get_btc_balance)
    spread=$(get_current_spread)
    swaps=$(get_completed_swaps)
    fee_rate=$(get_btc_fee_rate)

    echo ""
    echo "╔═══════════════════════════════════════════════════╗"
    echo "║            ASB AUTOPILOT STATUS                   ║"
    echo "╠═══════════════════════════════════════════════════╣"
    printf "║  ASB Status:     %-31s ║\n" "$(is_asb_running && echo 'RUNNING' || echo 'STOPPED')"
    printf "║  Trading Mode:   %-31s ║\n" "$TRADING_MODE"
    printf "║  XMR Unlocked:   %-31s ║\n" "$xmr XMR"
    printf "║  XMR Total:      %-31s ║\n" "$xmr_total XMR"
    printf "║  BTC Balance:    %-31s ║\n" "$btc BTC"
    printf "║  Current Spread: %-31s ║\n" "$spread ($(echo "$spread * 100" | bc)%)"
    printf "║  BTC Fee Rate:   %-31s ║\n" "${fee_rate} sat/vB"
    printf "║  Completed Swaps: %-30s ║\n" "$swaps"
    echo "╠═══════════════════════════════════════════════════╣"
    echo "║  PROFITABILITY:                                   ║"
    printf "║    Min Profit Spread: %-26s ║\n" "$MIN_PROFIT_SPREAD ($(echo "$MIN_PROFIT_SPREAD * 100" | bc)%)"
    printf "║    Survival Spread:   %-26s ║\n" "$SURVIVAL_SPREAD ($(echo "$SURVIVAL_SPREAD * 100" | bc)%)"
    printf "║    Min Swap Size:     %-26s ║\n" "$MIN_SWAP_XMR XMR"
    echo "╠═══════════════════════════════════════════════════╣"
    echo "║  SPREAD TIERS (auto-adjusted by inventory):       ║"
    printf "║    XMR < %-5s → %s (critical)                  ║\n" "$XMR_CRITICAL" "$SPREAD_CRITICAL"
    printf "║    XMR < %-5s → %s (low)                       ║\n" "$XMR_LOW" "$SPREAD_HIGH"
    printf "║    XMR < %-5s → %s (normal)                    ║\n" "$XMR_NORMAL" "$SPREAD_NORMAL"
    printf "║    XMR > %-5s → %s (high inventory)            ║\n" "$XMR_NORMAL" "$SPREAD_LOW"
    echo "╚═══════════════════════════════════════════════════╝"
    echo ""
}

show_rebalance_guide() {
    local btc
    btc=$(get_btc_balance)

    echo ""
    echo "╔═══════════════════════════════════════════════════╗"
    echo "║            REBALANCE GUIDE                        ║"
    echo "╠═══════════════════════════════════════════════════╣"
    echo "║  Your BTC payout address:                         ║"
    echo "║  $BTC_PAYOUT_ADDRESS    ║"
    echo "║                                                   ║"
    echo "║  Your ASB XMR address:                            ║"
    echo "║  42odU7SEPCxB...Fa6                               ║"
    echo "╠═══════════════════════════════════════════════════╣"
    echo "║  TO REBALANCE (BTC -> XMR):                       ║"
    echo "║                                                   ║"
    echo "║  Option 1: Use eigenwallet GUI                    ║"
    echo "║    - Open eigenwallet desktop app                 ║"
    echo "║    - Buy XMR with BTC from your payout wallet     ║"
    echo "║    - Set receive address to ASB XMR address       ║"
    echo "║                                                   ║"
    echo "║  Option 2: Another atomic swap service            ║"
    echo "║    - Use any XMR-BTC swap service                 ║"
    echo "║    - Send XMR to your ASB address                 ║"
    echo "║                                                   ║"
    echo "║  Option 3: P2P / OTC                              ║"
    echo "║    - LocalMonero, etc.                            ║"
    echo "╚═══════════════════════════════════════════════════╝"
    echo ""
}

daemon_loop() {
    log "Autopilot daemon starting (interval: 5 min)"
    log "Min profit spread: $MIN_PROFIT_SPREAD, Survival spread: $SURVIVAL_SPREAD"

    while true; do
        check_inventory  # Handles ASB start/stop, spread, and alerts
        sleep 300
    done
}

# ============ MAIN ============

mkdir -p "$DATA_DIR"

case "${1:-status}" in
    daemon)
        daemon_loop
        ;;
    check)
        check_inventory
        ;;
    status)
        show_status
        ;;
    rebalance)
        show_rebalance_guide
        ;;
    spread)
        if [ -n "${2:-}" ]; then
            update_spread "$2"
            echo "Spread updated to $2"
        else
            echo "Current spread: $(get_current_spread)"
            echo "Usage: $0 spread <value>  (e.g., $0 spread 0.02)"
        fi
        ;;
    mode)
        if [ -n "${2:-}" ]; then
            case "$2" in
                profit|survival)
                    set_trading_mode "$2"
                    echo "Trading mode set to: $2"
                    ;;
                *)
                    echo "Invalid mode. Use: profit, survival"
                    ;;
            esac
        else
            echo "Current mode: $TRADING_MODE"
            echo "Usage: $0 mode <profit|survival>"
            echo "  profit   - Normal trading, enforce minimum profit spread"
            echo "  survival - Rebalancing, accept lower margins"
        fi
        ;;
    start)
        if is_asb_running; then
            echo "ASB already running"
        else
            log "Starting ASB..."
            nohup "$ASB_BIN" --config "$CONFIG" start >> "$DATA_DIR/asb.out" 2>&1 &
            sleep 5
            is_asb_running && echo "ASB started" || echo "ASB failed to start"
        fi
        ;;
    stop)
        if is_asb_running; then
            log "Stopping ASB..."
            pkill -f "asb.*start"
            echo "ASB stopped"
        else
            echo "ASB not running"
        fi
        ;;
    restart)
        $0 stop
        sleep 2
        $0 start
        ;;
    logs)
        tail -f "$DATA_DIR/logs/swap-all.log"
        ;;
    *)
        echo "ASB Autopilot - Dynamic Pricing + Profitability Guard"
        echo ""
        echo "Usage: $0 <command>"
        echo ""
        echo "Commands:"
        echo "  status     Show current status (default)"
        echo "  daemon     Run autopilot daemon (background monitoring)"
        echo "  check      Run single inventory check"
        echo "  rebalance  Show rebalancing guide"
        echo "  spread     View/set spread manually"
        echo "  mode       View/set trading mode (profit|survival)"
        echo "  start      Start ASB"
        echo "  stop       Stop ASB"
        echo "  restart    Restart ASB"
        echo "  logs       Tail ASB logs"
        echo ""
        echo "Trading modes:"
        echo "  profit   - Only trade when spread >= $MIN_PROFIT_SPREAD ($(echo "$MIN_PROFIT_SPREAD * 100" | bc)%)"
        echo "  survival - Accept lower margins (>= $SURVIVAL_SPREAD) when rebalancing"
        echo ""
        ;;
esac
