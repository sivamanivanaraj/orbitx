#!/system/bin/sh

APP_ID="com.shiva2232.orbitx.headless"
WIFI_ACTION="com.shiva2232.orbitx.headless.CONFIGURE_WIFI"
WIFI_SCAN_ACTION="com.shiva2232.orbitx.headless.SCAN_WIFI"
WIFI_RESULTS_ACTION="com.shiva2232.orbitx.headless.GET_WIFI_SCAN_RESULTS"
VPN_ACTION="com.shiva2232.orbitx.headless.VPN"
CONFIG_FILE="/data/local/tmp/orbitx.config.sh"
LOCAL_CONFIG_FILE="/data/local/tmp/orbitx.local.config.sh"
ADB_CONFIG_FILE="/data/local/tmp/orbitx.adb.config.sh"
ADB_LOCAL_CONFIG_FILE="/data/local/tmp/orbitx.adb.local.config.sh"
IP_FORWARD_STATE_FILE="/data/local/tmp/orbitx.ip_forward.previous"
FORWARD_CHAIN="ORBX_HEADLESS_FWD"
NAT_CHAIN="ORBX_HEADLESS_NAT"
ALLOW_BROADCAST_ERRORS=false

if [ -r "$CONFIG_FILE" ]; then
    . "$CONFIG_FILE"
elif [ -r "$ADB_CONFIG_FILE" ]; then
    CONFIG_FILE="$ADB_CONFIG_FILE"
    . "$CONFIG_FILE"
fi
if [ -r "$LOCAL_CONFIG_FILE" ]; then
    . "$LOCAL_CONFIG_FILE"
elif [ -r "$ADB_LOCAL_CONFIG_FILE" ]; then
    LOCAL_CONFIG_FILE="$ADB_LOCAL_CONFIG_FILE"
    . "$LOCAL_CONFIG_FILE"
fi

fail() {
    echo "orbitx-cli: $*" >&2
    exit 1
}

if [ ! -x /system/bin/busybox ]; then
    fail "/system/bin/busybox is required to parse Windows config files"
fi

strip_trailing_cr() {
    /system/bin/busybox printf '%s' "$1" | /system/bin/busybox tr -d '\r'
}

ORBITX_UUID="$(strip_trailing_cr "${ORBITX_UUID:-}")"
ORBITX_PRESHARED_SECRET="$(strip_trailing_cr "${ORBITX_PRESHARED_SECRET:-}")"
ORBITX_WIFI_SSID="$(strip_trailing_cr "${ORBITX_WIFI_SSID:-}")"
ORBITX_WIFI_PASSWORD="$(strip_trailing_cr "${ORBITX_WIFI_PASSWORD:-}")"
ORBITX_WIFI_SECURITY="$(strip_trailing_cr "${ORBITX_WIFI_SECURITY:-}")"
ORBITX_WIFI_HIDDEN="$(strip_trailing_cr "${ORBITX_WIFI_HIDDEN:-}")"
ORBITX_UPLINK_MODE="$(strip_trailing_cr "${ORBITX_UPLINK_MODE:-}")"
ORBITX_ROLE="$(strip_trailing_cr "${ORBITX_ROLE:-}")"
ORBITX_RESTRICTED="$(strip_trailing_cr "${ORBITX_RESTRICTED:-false}")"

send_broadcast() {
    component="$1"
    shift
    action="$1"
    shift
    response="$(am broadcast -n "$APP_ID/$component" -a "$action" "$@" 2>&1)"
    broadcast_status=$?
    if [ "$broadcast_status" -ne 0 ]; then
        if [ "$ALLOW_BROADCAST_ERRORS" = "true" ]; then
            echo "$response"
            return "$broadcast_status"
        fi
        fail "$response"
    fi
    echo "$response"
    case "$response" in
        *'data="ERROR:'*)
            if [ "$ALLOW_BROADCAST_ERRORS" = "true" ]; then
                return 1
            fi
            fail "$response"
            ;;
    esac
}

send_vpn_broadcast() {
    action="$1"
    shift
    send_broadcast ".VpnControlReceiver" "$VPN_ACTION$action" "$@"
}

gateway_iptables() {
    if [ -x /system/bin/iptables ]; then
        /system/bin/iptables "$@"
    elif [ -x /system/xbin/iptables ]; then
        /system/xbin/iptables "$@"
    else
        fail "iptables is required for headless internet gateway mode"
    fi
}

clear_gateway_forwarding() {
    if [ "$(id -u)" != "0" ]; then
        [ ! -e "$IP_FORWARD_STATE_FILE" ] ||
            fail "root ADB shell is required to remove existing gateway forwarding"
        return
    fi
    if [ -x /system/bin/iptables ] || [ -x /system/xbin/iptables ]; then
        while gateway_iptables -D FORWARD -j "$FORWARD_CHAIN" 2>/dev/null; do :; done
        while gateway_iptables -t nat -D POSTROUTING -j "$NAT_CHAIN" 2>/dev/null; do :; done
        gateway_iptables -F "$FORWARD_CHAIN" 2>/dev/null || true
        gateway_iptables -X "$FORWARD_CHAIN" 2>/dev/null || true
        gateway_iptables -t nat -F "$NAT_CHAIN" 2>/dev/null || true
        gateway_iptables -t nat -X "$NAT_CHAIN" 2>/dev/null || true
    fi
    if [ -r "$IP_FORWARD_STATE_FILE" ]; then
        previous="$(cat "$IP_FORWARD_STATE_FILE")"
        printf '%s\n' "$previous" > /proc/sys/net/ipv4/ip_forward ||
            fail "could not restore the previous IPv4 forwarding state"
        rm -f "$IP_FORWARD_STATE_FILE"
    fi
}

route_device() {
    route="$1"
    set -- $route
    while [ "$#" -gt 1 ]; do
        if [ "$1" = "dev" ]; then
            echo "$2"
            return 0
        fi
        shift
    done
    return 1
}

find_vpn_interface() {
    links="$("/system/bin/ip" -o link show 2>/dev/null || true)"
    for link in $links; do
        name="${link%%@*}"
        name="${name%:}"
        case "$name" in
            tun*|wg*|vpn*)
                echo "$name"
                return 0
                ;;
        esac
    done
    return 1
}

configure_gateway_forwarding() {
    peer_ip="$1"
    [ "$(id -u)" = "0" ] || {
        echo "root ADB shell is required for IPv4 forwarding" >&2
        return 1
    }
    ip_command="/system/bin/ip"
    [ -x "$ip_command" ] || {
        echo "Android ip command is unavailable" >&2
        return 1
    }
    { [ -x /system/bin/iptables ] || [ -x /system/xbin/iptables ]; } || {
        echo "iptables is required for internet gateway mode" >&2
        return 1
    }

    vpn_interface=""
    attempt=0
    while [ "$attempt" -lt 30 ]; do
        peer_route="$("$ip_command" -4 route get "$peer_ip" 2>/dev/null || true)"
        vpn_interface="$(route_device "$peer_route" 2>/dev/null || true)"
        [ -n "$vpn_interface" ] && break
        sleep 1
        attempt=$((attempt + 1))
    done
    if [ -z "$vpn_interface" ]; then
        vpn_interface="$(find_vpn_interface 2>/dev/null || true)"
    fi
    [ -n "$vpn_interface" ] || {
        echo "could not find the VPN interface route to peer $peer_ip" >&2
        return 1
    }

    uplink_route="$("$ip_command" -4 route get 1.1.1.1 2>/dev/null || true)"
    uplink_interface="$(route_device "$uplink_route" 2>/dev/null || true)"
    [ -n "$uplink_interface" ] || {
        echo "could not find the IPv4 internet uplink interface" >&2
        return 1
    }
    [ "$vpn_interface" != "$uplink_interface" ] || {
        echo "route lookup selected the VPN interface as the uplink" >&2
        return 1
    }

    clear_gateway_forwarding
    previous_forwarding="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" || {
        echo "could not read the previous IPv4 forwarding state" >&2
        return 1
    }
    printf '%s\n' "$previous_forwarding" > "$IP_FORWARD_STATE_FILE" || {
        echo "could not save the previous IPv4 forwarding state" >&2
        return 1
    }
    chmod 600 "$IP_FORWARD_STATE_FILE" || {
        echo "could not protect the saved IPv4 forwarding state" >&2
        return 1
    }
    printf '1\n' > /proc/sys/net/ipv4/ip_forward || {
        echo "could not enable IPv4 forwarding" >&2
        return 1
    }

    gateway_iptables -N "$FORWARD_CHAIN" 2>/dev/null ||
        gateway_iptables -F "$FORWARD_CHAIN" ||
        { echo "could not create the OrbitX forwarding chain" >&2; return 1; }
    gateway_iptables -t nat -N "$NAT_CHAIN" 2>/dev/null ||
        gateway_iptables -t nat -F "$NAT_CHAIN" ||
        { echo "could not create the OrbitX NAT chain" >&2; return 1; }
    gateway_iptables -I FORWARD 1 -j "$FORWARD_CHAIN" ||
        { echo "could not attach the OrbitX forwarding chain" >&2; return 1; }
    gateway_iptables -t nat -I POSTROUTING 1 -j "$NAT_CHAIN" ||
        { echo "could not attach the OrbitX NAT chain" >&2; return 1; }
    gateway_iptables -A "$FORWARD_CHAIN" \
        -i "$vpn_interface" -o "$uplink_interface" \
        -s "$peer_ip/32" -j ACCEPT ||
        { echo "could not allow peer traffic to the internet uplink" >&2; return 1; }
    gateway_iptables -A "$FORWARD_CHAIN" \
        -i "$uplink_interface" -o "$vpn_interface" \
        -d "$peer_ip/32" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT ||
        { echo "could not allow established peer return traffic" >&2; return 1; }
    gateway_iptables -t nat -A "$NAT_CHAIN" \
        -s "$peer_ip/32" -o "$uplink_interface" -j MASQUERADE ||
        { echo "could not enable NAT for peer internet traffic" >&2; return 1; }

    echo "OrbitX internet forwarding enabled: $vpn_interface -> $uplink_interface"
}

set_gateway_capability() {
    response="$(am broadcast -n "$APP_ID/.VpnControlReceiver" \
        -a "${VPN_ACTION}_GATEWAY" --ez internetGateway "$1" 2>&1)"
    [ $? -eq 0 ] || return 1
    case "$response" in *'data="ERROR:'*) return 1 ;; esac
    echo "$response"
}

send_wifi_broadcast() {
    action="$1"
    shift
    send_broadcast ".WifiNetworkReceiver" "$action" "$@"
}

configure_wifi() {
    ssid="${1:-}"
    security="${2:-wpa2}"
    password="${3:-}"
    hidden="${4:-false}"
    [ -n "$ssid" ] || fail "usage: wifi <ssid> <open|wep|wpa2|wpa3|owe> [password] [hidden]"

    if [ -x /system/bin/cmd ] && /system/bin/cmd wifi help 2>&1 | grep -q "connect-network"; then
        help="$(/system/bin/cmd wifi help 2>&1)"
        set -- "$ssid" "$security"
        case "$security" in
            open|owe) ;;
            wpa2|wpa3) set -- "$@" "$password" ;;
            *) fail "Android cmd wifi supports open/owe/wpa2/wpa3" ;;
        esac
        if [ "$hidden" = "true" ]; then
            echo "$help" | grep -q -- '-d' || fail "this firmware's cmd wifi cannot configure hidden networks"
            set -- "$@" -d
        fi
        /system/bin/cmd wifi connect-network "$@"
        return $?
    fi

    case "$security" in
        open|wep|wpa2) ;;
        *) fail "$security requires a newer Android Wi-Fi shell" ;;
    esac
    send_wifi_broadcast "$WIFI_ACTION" \
        --es ssid "$ssid" \
        --es security "$security" \
        --es password "$password" \
        --ez hidden "$hidden"
}

configure_wifi_for_autostart() {
    ALLOW_BROADCAST_ERRORS=true
    configure_wifi "$@"
    result=$?
    ALLOW_BROADCAST_ERRORS=false
    return "$result"
}

scan_wifi() {
    send_wifi_broadcast "$WIFI_SCAN_ACTION"
    sleep 5
    send_wifi_broadcast "$WIFI_SCAN_ACTION"
    sleep 3
    send_wifi_broadcast "$WIFI_RESULTS_ACTION"
}

show_vpn_status() {
    response="$(am broadcast -n "$APP_ID/.VpnControlReceiver" -a "${VPN_ACTION}_STATUS" 2>&1)" ||
        fail "$response"
    echo "$response"
    case "$response" in
        *'data="ERROR:'*) fail "$response" ;;
    esac
    case "$response" in
        *'"state":"CONNECTED"'*) echo "Peer connection: CONNECTED (recent WireGuard handshake)" ;;
        *'"state":"CONNECTING"'*) echo "Peer connection: NOT CONNECTED (no recent handshake)" ;;
        *'"state":"TUN_READY"'*) echo "VPN interface is ready; engine has not started" ;;
        *'"state":"DISCONNECTED"'*) echo "VPN engine is disconnected" ;;
        *) echo "Peer connection: status unavailable or unknown" ;;
    esac
    echo "Android Wi-Fi:"
    dumpsys wifi | grep -E "Wi-Fi is|mWifiInfo SSID|Supplicant status" ||
        echo "Wi-Fi status unavailable"
    echo "Routes:"
    ip route | grep -E '(^default|dev tun|10\.0\.0\.0/24)' ||
        echo "No default or OrbitX TUN route found"
}

set_uplink_mode() {
    mode="${1:-}"
    case "$mode" in
        auto)
            if ! dumpsys wifi | grep -q "Wi-Fi is enabled"; then
                svc wifi enable || fail "could not enable Wi-Fi"
            fi
            if [ "$(settings get global mobile_data)" != "1" ]; then
                svc data enable || fail "could not enable mobile data"
            fi
            ;;
        wifi-only)
            if [ "$(settings get global mobile_data)" = "1" ]; then
                svc data disable || fail "could not disable mobile data"
            fi
            if ! dumpsys wifi | grep -q "Wi-Fi is enabled"; then
                svc wifi enable || fail "could not enable Wi-Fi"
            fi
            ;;
        mobile-only)
            if dumpsys wifi | grep -q "Wi-Fi is enabled"; then
                svc wifi disable || fail "could not disable Wi-Fi"
            fi
            if [ "$(settings get global mobile_data)" != "1" ]; then
                svc data enable || fail "could not enable mobile data"
            fi
            ;;
        *)
            fail "usage: uplink <auto|wifi-only|mobile-only>"
            ;;
    esac
}

run_vpn() {
    operation="${1:-}"
    if [ "$#" -gt 0 ]; then shift; fi

    case "$operation" in
        start)
            restricted="${ORBITX_RESTRICTED:-false}"
            if [ "${1:-}" = "-r" ]; then
                restricted=true
                shift
            fi
            mode="${1:-${ORBITX_ROLE:-server}}"
            [ "$#" -eq 0 ] || shift
            uuid="${1:-${ORBITX_UUID:-}}"
            [ "$#" -eq 0 ] || shift
            secret="${1:-${ORBITX_PRESHARED_SECRET:-}}"
            case "$mode" in server|client) ;; *) fail "VPN mode must be server or client" ;; esac
            [ -n "$uuid" ] || fail "pairing hash is required"
            [ -n "$secret" ] || fail "pre-shared secret is required"
            gateway=false
            if [ "$mode" = "server" ] && [ "$restricted" != "true" ] && [ "$restricted" != "1" ]; then
                gateway=true
                [ "$(id -u)" = "0" ] ||
                    fail "headless internet gateway mode requires a root ADB shell (adb root); use vpn start -r for P2P-only mode"
            fi
            set_gateway_capability false >/dev/null 2>&1 || true
            clear_gateway_forwarding
            send_vpn_broadcast "_START" \
                --es pairingHash "$uuid" \
                --es role "$mode" \
                --es presharedSecret "$secret"
            if [ "$gateway" = "true" ]; then
                peer_ip="10.70.70.251"
                configure_gateway_forwarding "$peer_ip" || {
                    clear_gateway_forwarding
                    send_vpn_broadcast "_STOP" >/dev/null 2>&1 || true
                    fail "internet gateway forwarding setup failed"
                }
                if ! set_gateway_capability true; then
                    clear_gateway_forwarding
                    send_vpn_broadcast "_STOP" >/dev/null 2>&1 || true
                    fail "could not advertise internet gateway readiness to the peer"
                fi
            fi
            ;;
        autostart)
            uplink_mode="${ORBITX_UPLINK_MODE:-auto}"
            case "$uplink_mode" in
                auto)
                    [ -n "${ORBITX_WIFI_SSID:-}" ] || fail "ORBITX_WIFI_SSID is missing; check $LOCAL_CONFIG_FILE"
                    if ! configure_wifi_for_autostart \
                        "$ORBITX_WIFI_SSID" \
                        "${ORBITX_WIFI_SECURITY:-wpa2}" \
                        "${ORBITX_WIFI_PASSWORD:-}" \
                        "${ORBITX_WIFI_HIDDEN:-false}"; then
                        echo "WARNING: Wi-Fi setup failed; continuing with mobile data only."
                        uplink_mode="mobile-only"
                    fi
                    ;;
                wifi-only)
                    [ -n "${ORBITX_WIFI_SSID:-}" ] || fail "ORBITX_WIFI_SSID is missing; check $LOCAL_CONFIG_FILE"
                    configure_wifi \
                        "$ORBITX_WIFI_SSID" \
                        "${ORBITX_WIFI_SECURITY:-wpa2}" \
                        "${ORBITX_WIFI_PASSWORD:-}" \
                        "${ORBITX_WIFI_HIDDEN:-false}"
                    ;;
                mobile-only) ;;
                *) fail "ORBITX_UPLINK_MODE must be auto, wifi-only, or mobile-only" ;;
            esac
            set_uplink_mode "$uplink_mode"
            if [ "$ORBITX_RESTRICTED" = "true" ] || [ "$ORBITX_RESTRICTED" = "1" ]; then
                run_vpn start -r "${ORBITX_ROLE:-server}" "${ORBITX_UUID:-}" "${ORBITX_PRESHARED_SECRET:-}"
            else
                run_vpn start "${ORBITX_ROLE:-server}" "${ORBITX_UUID:-}" "${ORBITX_PRESHARED_SECRET:-}"
            fi
            ;;
        stop)
            set_gateway_capability false >/dev/null 2>&1 || true
            send_vpn_broadcast "_STOP"
            clear_gateway_forwarding
            ;;
        status)
            show_vpn_status
            ;;
        logs)
            logcat -d -v time -s OrbitXHeadlessVpn OrbitXHeadlessWifi OrbitXHeadlessBoot OrbitXGo
            ;;
        *)
            fail "usage: vpn <start server|client <pairing-hash> <secret>|stop|status|logs>"
            ;;
    esac
}

command="${1:-}"
if [ "$#" -gt 0 ]; then shift; fi
case "$command" in
    wifi) configure_wifi "$@" ;;
    wifi-scan) scan_wifi ;;
    uplink) set_uplink_mode "$@" ;;
    start|continue|resume) run_vpn autostart ;;
    stop|status|logs) run_vpn "$command" ;;
    vpn) run_vpn "$@" ;;
    *)
        echo "Usage:"
        echo "  orbitx-headless.sh <start|continue|stop|status|logs>"
        echo "  orbitx-headless.sh wifi <ssid> <open|wep|wpa2|wpa3|owe> [password] [hidden]"
        echo "  orbitx-headless.sh wifi-scan"
        echo "  orbitx-headless.sh uplink <auto|wifi-only|mobile-only>"
        echo "  orbitx-headless.sh vpn autostart"
        echo "  orbitx-headless.sh vpn start [-r] [server|client] [pairing-hash] [secret]"
        echo "  orbitx-headless.sh vpn <stop|status|logs>"
        exit 2
        ;;
esac
