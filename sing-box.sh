#!/usr/bin/env bash
set -euo pipefail

INSTALL_DIR="/etc/sing-box"
CLEANUP_PATHS=()

DEFAULT_SNIS=(
  "updates.cdn-apple.com"
  "swdist.apple.com"
  "itunes.apple.com"
  "learn.microsoft.com"
  "www.intel.com"
  "www.amd.com"
)

cleanup() {
  if [ "${#CLEANUP_PATHS[@]}" -gt 0 ]; then
    rm -rf "${CLEANUP_PATHS[@]}"
  fi
}
trap cleanup EXIT INT TERM

require_root() {
  if [ "$(id -u)" != "0" ]; then
    echo "❌ 请使用 root 权限运行该脚本" >&2
    exit 1
  fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

get_singbox_binary() {
  [ -x "$INSTALL_DIR/sing-box" ] && echo "$INSTALL_DIR/sing-box"
}

safe_curl() {
  curl -fsSL --connect-timeout 10 --max-time 300 --retry 3 "$@"
}

detect_architecture() {
  local uname_arch=""
  uname_arch=$(uname -m)
  case "$uname_arch" in
    x86_64) echo "amd64" ;;
    i386|i686) echo "386" ;;
    armv5*) echo "armv5" ;;
    armv6*) echo "armv6" ;;
    armv7l|armv7*) echo "armv7" ;;
    armv8*|aarch64|arm64) echo "arm64" ;;
    loongarch64) echo "loong64" ;;
    mips64el) echo "mips64le" ;;
    mips64) echo "mips64" ;;
    mipsel) echo "mipsle" ;;
    mips) echo "mips" ;;
    ppc64le) echo "ppc64le" ;;
    riscv64) echo "riscv64" ;;
    s390x) echo "s390x" ;;
    *) echo "❌ 不支持的架构: $uname_arch" >&2; return 1 ;;
  esac
}

is_alpine_system() {
  command_exists apk || { [ -f /etc/os-release ] && grep -qi 'alpine' /etc/os-release; }
}

is_musl_system() {
  is_alpine_system && return 0
  if command_exists ldd && ldd --version 2>&1 | grep -qi 'musl'; then
    return 0
  fi
  compgen -G '/lib/ld-musl-*.so.1' >/dev/null 2>&1
}

is_glibc_system() {
  is_musl_system && return 1
  if command_exists ldd && ldd --version 2>&1 | grep -qiE 'gnu libc|glibc'; then
    return 0
  fi
  command_exists getconf && getconf GNU_LIBC_VERSION >/dev/null 2>&1
}

get_service_type() {
  if [ -f /etc/init.d/sing-box ]; then echo "openrc"; return 0; fi
  if [ -f /etc/systemd/system/sing-box.service ]; then echo "systemd"; return 0; fi
  if command_exists systemctl; then echo "systemd"; return 0; fi
  if command_exists rc-service; then echo "openrc"; return 0; fi
  echo ""
}

get_nobody_group() {
  local grp=""
  grp=$(id -gn nobody 2>/dev/null || true)
  if [ -n "$grp" ]; then
    echo "$grp"
  elif grep -q '^nogroup:' /etc/group 2>/dev/null; then
    echo "nogroup"
  elif grep -q '^nobody:' /etc/group 2>/dev/null; then
    echo "nobody"
  else
    echo "root"
  fi
}

install_binary_atomic() {
  local src="$1"
  local dst="$2"
  local tmp_bin=""
  tmp_bin=$(mktemp "${dst}.tmp.XXXXXX")
  CLEANUP_PATHS+=("$tmp_bin")
  cp -af "$src" "$tmp_bin"
  chmod 755 "$tmp_bin"
  mv -f "$tmp_bin" "$dst"
}

apply_permissions() {
  local nobody_grp=""
  nobody_grp=$(get_nobody_group)

  chown root:root "$INSTALL_DIR"
  chmod 755 "$INSTALL_DIR"

  if [ -f "$INSTALL_DIR/sing-box" ]; then
    chown root:root "$INSTALL_DIR/sing-box"
    chmod 755 "$INSTALL_DIR/sing-box"
    if command_exists setcap; then
      setcap 'cap_net_bind_service=+ep' "$INSTALL_DIR/sing-box" 2>/dev/null || true
    fi
  fi

  if [ -f "$INSTALL_DIR/config.json" ]; then
    chown "root:${nobody_grp}" "$INSTALL_DIR/config.json"
    chmod 640 "$INSTALL_DIR/config.json"
  fi

  if [ -f "$INSTALL_DIR/public.key" ]; then
    chown root:root "$INSTALL_DIR/public.key"
    chmod 600 "$INSTALL_DIR/public.key"
  fi
}

install_pkg() {
  local pkgs=("$@")
  if command_exists apk; then
    apk add --no-cache "${pkgs[@]}"
  elif command_exists apt-get; then
    apt-get update -qq
    apt-get install -y -qq "${pkgs[@]}"
  elif command_exists dnf; then
    dnf install -y -q "${pkgs[@]}"
  elif command_exists yum; then
    yum install -y -q "${pkgs[@]}"
  elif command_exists pacman; then
    pacman -Sy --noconfirm --needed "${pkgs[@]}"
  else
    return 1
  fi
}

ensure_dependencies() {
  local missing=()
  local cmd=""
  for cmd in curl jq tar; do
    command_exists "$cmd" || missing+=("$cmd")
  done

  if [ "${#missing[@]}" -gt 0 ]; then
    echo "📦 正在安装缺失依赖: ${missing[*]}" >&2
    install_pkg "${missing[@]}" || {
      echo "❌ 依赖安装失败，请手动安装: ${missing[*]}" >&2
      return 1
    }
  fi

  if is_alpine_system && ! command_exists setcap; then
    apk add --no-cache libcap-setcap >/dev/null 2>&1 || apk add --no-cache libcap >/dev/null 2>&1 || true
  fi
}

random_u16() {
  local val=""
  val=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d '[:space:]' || true)
  [ -z "$val" ] && val=$(date +%s)
  echo "$val"
}

random_port() {
  local r=""
  r=$(random_u16)
  echo $((1025 + (r % 64510)))
}

validate_port() {
  local input_port=""
  input_port=$(printf '%s' "$1" | tr -d '[:space:]')
  if [ -z "$input_port" ]; then
    random_port
    return 0
  fi

  case "$input_port" in
    *[!0-9]*)
      echo "⚠️ 非法端口 \"$input_port\"，将随机分配。" >&2
      random_port
      ;;
    *)
      local trimmed="${input_port#"${input_port%%[!0]*}"}"
      if [ -n "$trimmed" ] && [ "${#trimmed}" -le 5 ] && [ "$trimmed" -ge 1 ] && [ "$trimmed" -le 65535 ]; then
        echo "$trimmed"
      else
        echo "⚠️ 端口超出范围 (1–65535)，将随机分配。" >&2
        random_port
      fi
      ;;
  esac
}

warn_if_port_in_use() {
  local port="$1"
  if command_exists ss; then
    if ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\\])${port}$"; then
      echo "⚠️ 检测到端口 $port 可能已被占用，请确认是否冲突" >&2
    fi
  elif command_exists netstat; then
    if netstat -tln 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\\])${port}$"; then
      echo "⚠️ 检测到端口 $port 可能已被占用，请确认是否冲突" >&2
    fi
  fi
}

random_sni() {
  local count="${#DEFAULT_SNIS[@]}"
  local r=""
  r=$(random_u16)
  echo "${DEFAULT_SNIS[$((r % count))]}"
}

normalize_sni() {
  local raw="$1"
  raw=$(printf '%s' "$raw" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  raw="${raw#https://}"
  raw="${raw#http://}"
  raw="${raw%%/*}"
  raw="${raw%%:*}"
  printf '%s' "$raw" | tr '[:upper:]' '[:lower:]'
}

is_valid_sni() {
  local domain="$1"
  [ -n "$domain" ] && [ "${#domain}" -le 253 ] || return 1
  printf '%s' "$domain" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'
}

select_sni() {
  local current_sni="${1:-}"
  local count="${#DEFAULT_SNIS[@]}"
  local i=0
  local chosen=""
  local input=""

  echo "🌐 常用 SNI 列表:" >&2
  for i in "${!DEFAULT_SNIS[@]}"; do
    printf "  %d. %s\n" "$((i + 1))" "${DEFAULT_SNIS[$i]}" >&2
  done

  while :; do
    if [ -n "$current_sni" ]; then
      printf "请输入编号 [1-%d]、自定义域名，回车保留当前 (%s)，或输入 r 随机: " "$count" "$current_sni" >&2
    else
      printf "请输入编号 [1-%d]、自定义域名，或直接回车随机选择: " "$count" >&2
    fi

    read -r input || input=""
    input=$(printf '%s' "$input" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')

    if [ -z "$input" ]; then
      if [ -n "$current_sni" ]; then
        echo "$current_sni"
      else
        chosen=$(random_sni)
        echo "🎲 已随机选择 SNI: $chosen" >&2
        echo "$chosen"
      fi
      return 0
    fi

    if [ "$input" = "r" ] || [ "$input" = "R" ]; then
      chosen=$(random_sni)
      echo "🎲 已随机选择 SNI: $chosen" >&2
      echo "$chosen"
      return 0
    fi

    if printf '%s' "$input" | grep -Eq '^[0-9]+$' && [ "$input" -ge 1 ] && [ "$input" -le "$count" ]; then
      echo "${DEFAULT_SNIS[$((input - 1))]}"
      return 0
    fi

    chosen=$(normalize_sni "$input")
    if is_valid_sni "$chosen"; then
      echo "$chosen"
      return 0
    fi

    echo "⚠️ 无效的编号或域名格式，请重新输入（例如 updates.cdn-apple.com）。" >&2
  done
}

sha256_file() {
  local file_path="$1"
  if command_exists sha256sum; then
    sha256sum "$file_path" | awk '{print $1}'
  elif command_exists shasum; then
    shasum -a 256 "$file_path" | awk '{print $1}'
  elif command_exists openssl; then
    openssl dgst -sha256 "$file_path" | awk '{print $NF}'
  else
    echo "❌ 未找到可用的 SHA256 校验命令" >&2
    return 1
  fi
}

fetch_latest_release_json() {
  local release_json=""
  echo "🔍 正在获取最新发行版信息..." >&2
  release_json=$(
    safe_curl -H "Accept: application/vnd.github+json" -H "User-Agent: curl/8" \
      https://api.github.com/repos/SagerNet/sing-box/releases/latest
  ) || {
    echo "❌ 无法获取最新版本信息，请检查网络或 GitHub API 限流状态" >&2
    return 1
  }

  local tag_name=""
  tag_name=$(printf '%s' "$release_json" | jq -r '.tag_name // empty' 2>/dev/null)
  if [ -z "$tag_name" ] || [ "$tag_name" = "null" ]; then
    echo "❌ GitHub API 返回无效（可能触发限流）" >&2
    return 1
  fi

  printf '%s' "$release_json"
}

parse_release_version() {
  local release_json="$1"
  local tag_name=""
  tag_name=$(printf '%s' "$release_json" | jq -r '.tag_name // empty' | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  printf '%s' "${tag_name#v}"
}

download_singbox() {
  local release_json="$1"
  local version="$2"
  local arch="$3"
  local dest_dir="$4"

  local candidates=()
  if is_glibc_system; then
    candidates=(
      "sing-box-${version}-linux-${arch}-glibc.tar.gz"
      "sing-box-${version}-linux-${arch}.tar.gz"
    )
  elif is_musl_system; then
    candidates=(
      "sing-box-${version}-linux-${arch}-musl.tar.gz"
      "sing-box-${version}-linux-${arch}.tar.gz"
    )
  else
    candidates=(
      "sing-box-${version}-linux-${arch}.tar.gz"
    )
  fi

  local cand=""
  for cand in "${candidates[@]}"; do
    local asset_line=""
    asset_line=$(printf '%s' "$release_json" | jq -r --arg name "$cand" \
      'first(.assets[]? | select(.name == $name)) | if . then "\(.name)\t\(.browser_download_url)\t\(.digest // "")" else empty end')
    [ -z "$asset_line" ] && continue

    local filename="" download_url="" expected_digest=""
    IFS=$'\t' read -r filename download_url expected_digest <<< "$asset_line"

    local work_dir=""
    work_dir=$(mktemp -d "${dest_dir}/.dl.XXXXXX")
    CLEANUP_PATHS+=("$work_dir")

    echo "⬇️  正在下载 ${filename}..." >&2
    if ! safe_curl -o "${work_dir}/${filename}" "$download_url" || [ ! -s "${work_dir}/${filename}" ]; then
      echo "❌ 下载失败: $download_url" >&2
      rm -rf "$work_dir"
      return 1
    fi

    case "$expected_digest" in
      sha256:*)
        local expected_sha256="${expected_digest#sha256:}"
        local actual_sha256=""
        actual_sha256=$(sha256_file "${work_dir}/${filename}") || { rm -rf "$work_dir"; return 1; }
        if [ "$actual_sha256" != "$expected_sha256" ]; then
          echo "❌ SHA256 校验失败 (期望: $expected_sha256 / 实际: $actual_sha256)" >&2
          rm -rf "$work_dir"
          return 1
        fi
        echo "✅ SHA256 校验通过" >&2
        ;;
      "")
        echo "❌ 未找到发行包 SHA256 校验信息，下载中止" >&2
        rm -rf "$work_dir"
        return 1
        ;;
      *)
        echo "❌ 不支持的摘要格式: $expected_digest" >&2
        rm -rf "$work_dir"
        return 1
        ;;
    esac

    tar -xzf "${work_dir}/${filename}" -C "$work_dir"
    local extracted_bin=""
    extracted_bin=$(find "$work_dir" -type f -name 'sing-box' | sed -n '1p')
    if [ -z "$extracted_bin" ] || [ ! -f "$extracted_bin" ]; then
      echo "❌ 发行包中未找到 sing-box 主程序" >&2
      rm -rf "$work_dir"
      return 1
    fi

    chmod 755 "$extracted_bin"
    if ! "$extracted_bin" version >/dev/null 2>&1; then
      echo "⚠️  ${filename} 无法在当前系统运行（可能 libc 版本不兼容），尝试回退其他构建..." >&2
      rm -rf "$work_dir"
      continue
    fi

    install_binary_atomic "$extracted_bin" "${dest_dir}/sing-box"
    rm -rf "$work_dir"
    echo "✅ sing-box 下载并验证完成 (${filename})" >&2
    return 0
  done

  echo "❌ 未找到可在当前系统运行的 sing-box 发行包 (arch=${arch})" >&2
  return 1
}

get_current_version() {
  local bin_path=""
  if ! bin_path=$(get_singbox_binary); then
    echo "未安装"
    return 0
  fi
  local version=""
  version=$("$bin_path" version 2>/dev/null | sed -n '1p' | awk '{print $3}' | tr -d '\r' || true)
  echo "${version:-unknown}"
}

generate_vless_config() {
  local uuid="$1"
  local private_key="$2"
  local short_id="$3"
  local sni="$4"
  local port="$5"
  local output_file="$6"

  local tmp_file=""
  tmp_file=$(mktemp "${INSTALL_DIR}/.config.json.XXXXXX")
  CLEANUP_PATHS+=("$tmp_file")

  jq -n \
    --arg uuid "$uuid" \
    --arg private_key "$private_key" \
    --arg short_id "$short_id" \
    --arg sni "$sni" \
    --arg listen "::" \
    --argjson port "$port" \
    '{
      log: { level: "error" },
      inbounds: [
        {
          type: "vless",
          tag: "vless-reality",
          listen: $listen,
          listen_port: $port,
          users: [
            {
              uuid: $uuid,
              flow: "xtls-rprx-vision"
            }
          ],
          tls: {
            enabled: true,
            server_name: $sni,
            reality: {
              enabled: true,
              handshake: {
                server: $sni,
                server_port: 443
              },
              private_key: $private_key,
              short_id: [$short_id]
            }
          }
        }
      ],
      outbounds: [
        {
          type: "direct",
          tag: "direct"
        }
      ]
    }' > "$tmp_file"

  if ! "$INSTALL_DIR/sing-box" check -c "$tmp_file" >/dev/null 2>&1; then
    echo "❌ 生成的配置文件未通过 sing-box check 校验：" >&2
    "$INSTALL_DIR/sing-box" check -c "$tmp_file" >&2 || true
    rm -f "$tmp_file"
    return 1
  fi

  mv -f "$tmp_file" "$output_file"
}

detect_public_ip() {
  local raw4="" raw6=""
  echo "🔍 正在检测公网 IP 地址..." >&2

  raw4=$( (safe_curl -4 https://api.ipify.org 2>/dev/null || safe_curl -4 https://ipv4.icanhazip.com 2>/dev/null || true) | tr -d '\r\n' )
  raw6=$( (safe_curl -6 https://api64.ipify.org 2>/dev/null || safe_curl -6 https://ipv6.icanhazip.com 2>/dev/null || true) | tr -d '\r\n' )

  is_ipv4() {
    printf '%s' "$1" | grep -Eq \
      '^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$'
  }
  is_ipv6() {
    [ -n "$1" ] && printf '%s' "$1" | grep -Eq '^[0-9A-Fa-f:]+$' && printf '%s' "$1" | grep -q ':'
  }

  local ipv4="" ipv6=""
  is_ipv4 "$raw4" && ipv4="$raw4"
  is_ipv6 "$raw6" && ipv6="$raw6"

  echo "  IPv4: ${ipv4:-无}" >&2
  echo "  IPv6: ${ipv6:-无}" >&2

  if [ -n "$ipv6" ] && [ -n "$ipv4" ]; then
    local ip_choice=""
    while :; do
      printf "请选择使用的 IP 版本 [4/6] (默认 6): " >&2
      read -r ip_choice || ip_choice=""
      case "$ip_choice" in
        4) printf '%s' "$ipv4"; break ;;
        6|"") printf '%s' "$ipv6"; break ;;
        *) echo "⚠️ 请输入 4 或 6" >&2 ;;
      esac
    done
  elif [ -n "$ipv6" ]; then
    printf '%s' "$ipv6"
  elif [ -n "$ipv4" ]; then
    printf '%s' "$ipv4"
  else
    echo "⚠️ 无法检测到公网 IP，请手动替换链接中的地址" >&2
    printf '%s' "yourdomain.com"
  fi
}

generate_vless_url() {
  local uuid="$1"
  local ip="$2"
  local port="$3"
  local public_key="$4"
  local sni="$5"
  local short_id="$6"

  local formatted_ip="$ip"
  case "$ip" in
    *:*) formatted_ip="[$ip]" ;;
  esac

  local sid_param=""
  [ -n "$short_id" ] && sid_param="&sid=${short_id}"

  echo "vless://${uuid}@${formatted_ip}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=${public_key}${sid_param}#VLESS-REALITY"
}

stop_service() {
  local stype=""
  stype=$(get_service_type)
  case "$stype" in
    systemd) systemctl stop sing-box ;;
    openrc) rc-service sing-box stop ;;
    *) return 1 ;;
  esac
}

start_service() {
  local stype=""
  stype=$(get_service_type)
  case "$stype" in
    systemd) systemctl start sing-box ;;
    openrc) rc-service sing-box start ;;
    *) return 1 ;;
  esac
}

restart_service() {
  local stype=""
  stype=$(get_service_type)
  case "$stype" in
    systemd)
      systemctl restart sing-box || return 1
      sleep 1
      systemctl is-active --quiet sing-box
      ;;
    openrc)
      rc-service sing-box restart || return 1
      sleep 1
      rc-service sing-box status >/dev/null 2>&1
      ;;
    *) return 2 ;;
  esac
}

is_service_active() {
  local stype=""
  stype=$(get_service_type)
  case "$stype" in
    systemd) systemctl is-active --quiet sing-box ;;
    openrc) rc-service sing-box status >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

ensure_service_started() {
  local stype=""
  stype=$(get_service_type)

  sleep 2
  if is_service_active; then
    return 0
  fi

  echo "❌ sing-box 服务启动失败，最近日志：" >&2
  case "$stype" in
    systemd)
      systemctl status sing-box --no-pager || true
      journalctl -u sing-box -n 20 --no-pager || true
      ;;
    openrc)
      rc-service sing-box status || true
      [ -f /var/log/sing-box.log ] && tail -n 20 /var/log/sing-box.log || true
      ;;
  esac
  return 1
}

validate_singbox_binary() {
  local bin_path="$1"
  local expected_version="$2"
  local config_file="$INSTALL_DIR/config.json"

  local detected_version=""
  detected_version=$("$bin_path" version 2>/dev/null | sed -n '1p' | awk '{print $3}' | tr -d '\r' || true)
  if [ "$detected_version" != "$expected_version" ]; then
    echo "❌ 版本校验失败：期望 $expected_version，实际 ${detected_version:-unknown}" >&2
    return 1
  fi

  if [ -f "$config_file" ]; then
    if ! "$bin_path" check -c "$config_file" >/dev/null 2>&1; then
      echo "❌ 配置校验失败：" >&2
      "$bin_path" check -c "$config_file" >&2 || true
      return 1
    fi
  fi

  return 0
}

rollback_singbox_binary() {
  local backup_bin="$1"
  stop_service 2>/dev/null || true
  if ! install_binary_atomic "$backup_bin" "$INSTALL_DIR/sing-box"; then
    echo "❌ 回滚失败：无法恢复旧主程序" >&2
    return 1
  fi
  apply_permissions
}

generate_reality_keypair() {
  local bin_path="$1"
  local key_output=""
  if ! key_output=$("$bin_path" generate reality-keypair 2>&1); then
    echo "❌ 生成 Reality 密钥失败" >&2
    [ -n "$key_output" ] && printf '%s\n' "$key_output" >&2
    return 1
  fi

  local private_key="" public_key=""
  private_key=$(printf '%s\n' "$key_output" | awk '/PrivateKey/ {print $2; exit}')
  public_key=$(printf '%s\n' "$key_output" | awk '/PublicKey/ {print $2; exit}')

  if [ -z "$private_key" ] || [ -z "$public_key" ]; then
    echo "❌ Reality 密钥解析失败" >&2
    return 1
  fi

  printf '%s\n%s\n' "$private_key" "$public_key"
}

setup_openrc_service() {
  local nobody_grp=""
  nobody_grp=$(get_nobody_group)

  echo "🔧 正在配置 OpenRC 服务..." >&2
  cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
description="sing-box service"
supervisor="supervise-daemon"
command="${INSTALL_DIR}/sing-box"
command_args="run -c ${INSTALL_DIR}/config.json"
command_user="nobody:${nobody_grp}"
capabilities="^cap_net_bind_service"
error_log="/var/log/sing-box.log"
pidfile="/run/\${RC_SVCNAME}.pid"

depend() {
  need net
  after firewall
}

start_pre() {
  checkpath -f -m 0640 -o "nobody:${nobody_grp}" "\$error_log"
}
EOF
  chmod 755 /etc/init.d/sing-box
  apply_permissions

  rc-update add sing-box default >/dev/null 2>&1 || true
  rc-service sing-box restart >/dev/null 2>&1 || rc-service sing-box start
}

setup_systemd_service() {
  local nobody_grp=""
  nobody_grp=$(get_nobody_group)

  echo "🔧 正在配置 systemd 服务..." >&2
  cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box service
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
ExecStart=${INSTALL_DIR}/sing-box run -c ${INSTALL_DIR}/config.json
Restart=on-failure
RestartSec=3s
User=nobody
Group=${nobody_grp}
LimitNOFILE=65535
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
ProtectControlGroups=true
ProtectKernelModules=true

[Install]
WantedBy=multi-user.target
EOF
  apply_permissions

  systemctl daemon-reload
  systemctl enable sing-box >/dev/null 2>&1
  systemctl restart sing-box
}

run_install() {
  require_root
  local libc_type="unknown"
  if is_glibc_system; then
    libc_type="glibc"
  elif is_musl_system; then
    libc_type="musl"
  fi
  echo "🧭 环境识别: $(is_alpine_system && echo "Alpine/OpenRC" || echo "Linux/systemd") | libc: ${libc_type}"
  echo "---------------------------------------"

  if [ -f /etc/init.d/sing-box ] || [ -f /etc/systemd/system/sing-box.service ]; then
    local choice=""
    printf "⚠️ sing-box 服务已存在，是否覆盖重装？[y/N] "
    read -r choice || choice=""
    if [ "$choice" != "y" ] && [ "$choice" != "Y" ]; then
      exit 0
    fi
    stop_service 2>/dev/null || true
  fi

  ensure_dependencies || exit 1

  local input_port=""
  printf "🔢 请输入本地监听端口（支持 443 等低端口，留空随机 1025–65535）: "
  read -r input_port || input_port=""
  local port=""
  port=$(validate_port "$input_port")
  warn_if_port_in_use "$port"

  local selected_sni=""
  selected_sni=$(select_sni)

  local arch="" release_json="" version=""
  arch=$(detect_architecture) || exit 1
  release_json=$(fetch_latest_release_json) || exit 1
  version=$(parse_release_version "$release_json")

  mkdir -p "$INSTALL_DIR"
  download_singbox "$release_json" "$version" "$arch" "$INSTALL_DIR" || exit 1

  echo "🔐 正在生成 UUID、Reality 密钥对与 short_id..." >&2
  local keys="" private_key="" public_key="" uuid="" short_id=""
  keys=$(generate_reality_keypair "$INSTALL_DIR/sing-box") || exit 1
  private_key=$(printf '%s\n' "$keys" | sed -n '1p')
  public_key=$(printf '%s\n' "$keys" | sed -n '2p')
  uuid=$("$INSTALL_DIR/sing-box" generate uuid)
  short_id=$("$INSTALL_DIR/sing-box" generate rand --hex 4)

  echo "⚙️  正在生成并校验配置文件..." >&2
  generate_vless_config "$uuid" "$private_key" "$short_id" "$selected_sni" "$port" "$INSTALL_DIR/config.json" || exit 1
  printf '%s\n' "$public_key" > "$INSTALL_DIR/public.key"

  local service_hint="" log_hint=""
  if is_alpine_system; then
    setup_openrc_service
    service_hint="rc-service sing-box [start|stop|restart|status]"
    log_hint="📊 查看日志: tail -f /var/log/sing-box.log"
  else
    if ! command_exists systemctl; then
      echo "❌ 未检测到 systemd，无法自动配置服务" >&2
      exit 1
    fi
    setup_systemd_service
    service_hint="systemctl [start|stop|restart|status] sing-box"
    log_hint="📊 查看日志: journalctl -u sing-box -f"
  fi

  ensure_service_started || exit 1

  local domain_or_ip="" vless_url=""
  echo "" >&2
  echo "==========================================" >&2
  domain_or_ip=$(detect_public_ip)
  vless_url=$(generate_vless_url "$uuid" "$domain_or_ip" "$port" "$public_key" "$selected_sni" "$short_id")

  echo "==========================================" >&2
  echo "✅ sing-box 安装并运行成功！" >&2
  echo "==========================================" >&2
  echo "📦 当前版本: $(get_current_version)" >&2
  echo "🌐 伪装 SNI: $selected_sni" >&2
  echo "🔌 监听端口: $port" >&2
  echo "🆔 Short ID: $short_id" >&2
  echo "" >&2
  echo "📋 VLESS 链接：" >&2
  echo "$vless_url"
  echo "" >&2
  echo "💾 配置文件: $INSTALL_DIR/config.json" >&2
  echo "🔧 服务管理: $service_hint" >&2
  echo "$log_hint" >&2
  echo "==========================================" >&2
} 2>&1

run_update() {
  require_root
  echo "⬆️  正在检查 sing-box 更新..."
  ensure_dependencies || exit 1

  if ! get_singbox_binary >/dev/null 2>&1; then
    echo "❌ 未找到 sing-box，请先安装"
    exit 1
  fi

  local stype=""
  stype=$(get_service_type)
  if [ -z "$stype" ]; then
    echo "❌ 未找到 sing-box 服务配置"
    exit 1
  fi

  local current_version="" release_json="" latest_version=""
  current_version=$(get_current_version)
  release_json=$(fetch_latest_release_json) || exit 1
  latest_version=$(parse_release_version "$release_json")
  echo "📋 当前版本: $current_version | 最新版本: $latest_version"

  if [ "$current_version" = "$latest_version" ]; then
    echo "✅ 已是最新版本，无需更新"
    exit 0
  fi

  local arch="" stage_dir="" backup_dir=""
  arch=$(detect_architecture) || exit 1
  stage_dir=$(mktemp -d /tmp/sing-box-update.XXXXXX)
  backup_dir=$(mktemp -d /tmp/sing-box-backup.XXXXXX)
  CLEANUP_PATHS+=("$stage_dir" "$backup_dir")

  echo "⬇️  下载并预校验新版本..."
  if ! download_singbox "$release_json" "$latest_version" "$arch" "$stage_dir"; then
    echo "❌ 下载失败，更新中止（当前服务保持运行）"
    exit 1
  fi

  if ! validate_singbox_binary "$stage_dir/sing-box" "$latest_version"; then
    echo "❌ 新程序预校验失败，更新中止（当前服务保持运行）"
    exit 1
  fi

  echo "⏹️  停止 sing-box 服务..."
  if ! stop_service; then
    echo "❌ 停止服务失败，更新中止"
    exit 1
  fi

  echo "🔁 正在替换主程序..."
  if ! cp -af "$INSTALL_DIR/sing-box" "$backup_dir/sing-box"; then
    echo "❌ 备份旧程序失败，正在恢复服务..."
    start_service || true
    exit 1
  fi

  if ! install_binary_atomic "$stage_dir/sing-box" "$INSTALL_DIR/sing-box"; then
    echo "❌ 替换主程序失败，正在回滚..."
    rollback_singbox_binary "$backup_dir/sing-box" || true
    start_service || true
    exit 1
  fi

  apply_permissions

  if ! validate_singbox_binary "$INSTALL_DIR/sing-box" "$latest_version" || ! start_service || ! ensure_service_started; then
    echo "❌ 新版本启动失败，正在回滚旧程序..."
    if rollback_singbox_binary "$backup_dir/sing-box" && start_service && ensure_service_started; then
      echo "✅ 已回滚到旧版本 ($current_version) 并恢复服务"
    else
      echo "❌ 回滚后服务恢复失败，请手动检查"
    fi
    exit 1
  fi

  echo ""
  echo "🎉 sing-box 更新完成：$current_version → $latest_version"
} 2>&1

run_update_config() {
  require_root
  echo "🛠️  正在更新配置（保留 UUID / 端口 / 私钥 / Short ID）..."
  ensure_dependencies || exit 1

  local config_file="$INSTALL_DIR/config.json"
  if [ ! -f "$config_file" ]; then
    echo "❌ 未找到配置文件: $config_file"
    exit 1
  fi

  local uuid="" port="" private_key="" current_sni="" short_id=""
  uuid=$(jq -r '.inbounds[0].users[0].uuid // empty' "$config_file")
  port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file")
  private_key=$(jq -r '.inbounds[0].tls.reality.private_key // empty' "$config_file")
  current_sni=$(jq -r '.inbounds[0].tls.server_name // .inbounds[0].tls.reality.handshake.server // empty' "$config_file")
  short_id=$(jq -r '(.inbounds[0].tls.reality.short_id // []) | if type=="array" then (.[0] // "") else . end' "$config_file")

  if [ -z "$uuid" ] || [ -z "$port" ] || [ -z "$private_key" ]; then
    echo "❌ 配置中缺少必要字段（uuid/port/private_key）"
    exit 1
  fi

  local target_sni=""
  target_sni=$(select_sni "$current_sni")

  echo "⚙️  正在生成并校验新配置..."
  generate_vless_config "$uuid" "$private_key" "$short_id" "$target_sni" "$port" "$config_file" || exit 1
  apply_permissions

  echo "ℹ️  UUID、端口与密钥保持不变，当前 SNI: $target_sni"
  if restart_service; then
    echo "✅ 配置已更新并成功重启"
  else
    local st=$?
    if [ "$st" -eq 2 ]; then
      echo "⚠️  未检测到服务管理器，请手动重启 sing-box"
    else
      echo "❌ 服务重启失败，请检查状态"
      exit 1
    fi
  fi
} 2>&1

run_show_config() {
  require_root
  local config_file="$INSTALL_DIR/config.json"
  if [ ! -f "$config_file" ]; then
    echo "❌ 未找到配置文件: $config_file"
    exit 1
  fi

  ensure_dependencies || exit 1

  local uuid="" port="" private_key="" sni="" short_id=""
  uuid=$(jq -r '.inbounds[0].users[0].uuid // empty' "$config_file")
  port=$(jq -r '.inbounds[0].listen_port // empty' "$config_file")
  private_key=$(jq -r '.inbounds[0].tls.reality.private_key // empty' "$config_file")
  sni=$(jq -r '.inbounds[0].tls.server_name // .inbounds[0].tls.reality.handshake.server // empty' "$config_file")
  short_id=$(jq -r '(.inbounds[0].tls.reality.short_id // []) | if type=="array" then (.[0] // "") else . end' "$config_file")

  if [ -z "$uuid" ] || [ -z "$port" ] || [ -z "$private_key" ]; then
    echo "❌ 配置文件格式不正确"
    exit 1
  fi

  local public_key=""
  if [ -f "$INSTALL_DIR/public.key" ]; then
    public_key=$(tr -d '\r\n' < "$INSTALL_DIR/public.key" 2>/dev/null || true)
  fi
  [ -z "$public_key" ] && public_key="<公钥已丢失>"

  echo "==========================================" >&2
  echo "📋 sing-box 配置信息" >&2
  echo "==========================================" >&2
  echo "🔢 版本: $(get_current_version)" >&2
  echo "🔑 UUID: $uuid" >&2
  echo "🔌 端口: $port" >&2
  echo "🌐 SNI : ${sni:-未设置}" >&2
  echo "🆔 SID : ${short_id:-无}" >&2
  echo "🔐 私钥: $private_key" >&2
  echo "🔓 公钥: $public_key" >&2
  echo "" >&2

  local domain_or_ip="" vless_url=""
  domain_or_ip=$(detect_public_ip)
  vless_url=$(generate_vless_url "$uuid" "$domain_or_ip" "$port" "$public_key" "$sni" "$short_id")

  echo "" >&2
  echo "📋 VLESS 链接：" >&2
  echo "$vless_url"
  echo "" >&2
  echo "💾 配置文件: $config_file" >&2
  echo "==========================================" >&2
} 2>&1

run_show_status() {
  if ! get_singbox_binary >/dev/null 2>&1; then
    echo "❌ sing-box 未安装"
    exit 1
  fi

  local stype=""
  stype=$(get_service_type)
  if [ -z "$stype" ]; then
    echo "❌ 未找到 sing-box 服务配置"
    exit 1
  fi

  echo "=========================================="
  echo "📊 sing-box 服务状态"
  echo "=========================================="
  echo "🔢 版本: $(get_current_version)"
  echo "🔧 服务类型: $stype"
  echo ""

  case "$stype" in
    systemd) systemctl status sing-box --no-pager ;;
    openrc) rc-service sing-box status ;;
  esac
}

run_uninstall() {
  require_root
  echo "=========================================="
  echo "⚠️  即将卸载 sing-box（删除程序、配置及系统服务）"
  echo "=========================================="

  local confirm=""
  printf "确认卸载？[y/N] "
  read -r confirm || confirm=""
  if [ "$confirm" != "y" ] && [ "$confirm" != "Y" ]; then
    echo "已取消卸载"
    exit 0
  fi

  local stype=""
  stype=$(get_service_type)
  if [ -n "$stype" ]; then
    echo "⏹️  停止并移除服务..."
    case "$stype" in
      systemd)
        systemctl stop sing-box 2>/dev/null || true
        systemctl disable sing-box 2>/dev/null || true
        rm -f /etc/systemd/system/sing-box.service
        systemctl daemon-reload
        ;;
      openrc)
        rc-service sing-box stop 2>/dev/null || true
        rc-update del sing-box default 2>/dev/null || true
        rm -f /etc/init.d/sing-box /var/log/sing-box.log
        ;;
    esac
  fi

  rm -rf "$INSTALL_DIR"
  echo "✅ sing-box 已完全卸载"
}

main_menu() {
  echo "=========================================="
  echo "  sing-box 管理脚本"
  echo "=========================================="
  echo "1. 安装 sing-box"
  echo "2. 更新 sing-box"
  echo "3. 更新配置 / 更换 SNI"
  echo "4. 查看配置信息"
  echo "5. 查看服务状态"
  echo "6. 卸载 sing-box"
  echo "q. 退出"
  echo "=========================================="
  printf "请选择 [1-6/q]: "
  local choice=""
  read -r choice || choice="q"

  case "$choice" in
    1) run_install ;;
    2) run_update ;;
    3) run_update_config ;;
    4) run_show_config ;;
    5) run_show_status ;;
    6) run_uninstall ;;
    q|Q) echo "已退出。"; exit 0 ;;
    *) echo "无效选择"; exit 2 ;;
  esac
}

main() {
  case "${1:-}" in
    install|i) run_install ;;
    update|u) run_update ;;
    config|c) run_update_config ;;
    info) run_show_config ;;
    status|s) run_show_status ;;
    uninstall) run_uninstall ;;
    "") main_menu ;;
    *)
      echo "未知参数: $1"
      echo "可用参数: install(i) | update(u) | config(c) | info | status(s) | uninstall"
      exit 1
      ;;
  esac
}

main "$@"
