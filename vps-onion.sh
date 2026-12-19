#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

ELECTRUM_VERSION="4.8.4"
ELECTRUM_FPR="6694D8DE7BE8EE5631BED9502BD5824B7F9470E6"
MONERO_FPR="81AC591FE9C4B65C5806AFC3F0AF4D462A0BDF92"
MONERO_VERSION_DEFAULT="0.18.4.4"
APP_DIR="/var/www/air-raptor"
NETWORK="testnet"
ZIP="./AIR Raptor.zip"
SHA_FILE=""
RENDER_ONLY=""
APP_SRC=""
ELECTRUM_SERVER=""
MONERO_NODE=""
MONERO_VERSION="$MONERO_VERSION_DEFAULT"
ENV_FILE=""
SSH_ONION=0
CLOSE_PUBLIC_SSH=0
SSH_CLIENT_KEY=""
BTC_MODE="hot"
BTC_XPUB=""
USE_VANGUARDS=1
ONLY_SSH=0

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
say() { printf '==> %s\n' "$*"; }

usage() {
  cat <<'USAGE'
usage: vps-onion.sh [options]
  --zip FILE                 project archive (default ./AIR Raptor.zip)
  --sha256 FILE              checksum file (default FILE.sha256)
  --network testnet|mainnet  wallet networks to run (default testnet)
  --electrum-server H:P:s    trusted Electrum server, onion preferred (required)
  --monero-node H:P          remote Monero node, onion preferred (required)
  --monero-version V         Monero release to install
  --btc-mode hot|watchonly   hot signs on this server; watchonly needs --btc-xpub
  --btc-xpub KEY             account public key for watch-only mode
  --env-file FILE            KEY=VALUE secrets to merge (COINGECKO_API_KEY ...)
  --ssh-onion                expose SSH as a second hidden service
  --ssh-client-key KEY       x25519 public key (base32) allowed on the SSH service
  --close-public-ssh         close public port 22 (only after the onion SSH was tested)
  --no-vanguards             skip the vanguards add-on
  --only-ssh                 after a first deployment: apply only the SSH/firewall change (use with --close-public-ssh)
  --render-only DIR          write every generated config under DIR and exit
  --app-src DIR              unpacked project (render-only, skips the archive)
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --zip) ZIP="$2"; shift 2 ;;
    --sha256) SHA_FILE="$2"; shift 2 ;;
    --network) NETWORK="$2"; shift 2 ;;
    --electrum-server) ELECTRUM_SERVER="$2"; shift 2 ;;
    --monero-node) MONERO_NODE="$2"; shift 2 ;;
    --monero-version) MONERO_VERSION="$2"; shift 2 ;;
    --btc-mode) BTC_MODE="$2"; shift 2 ;;
    --btc-xpub) BTC_XPUB="$2"; shift 2 ;;
    --env-file) ENV_FILE="$2"; shift 2 ;;
    --ssh-onion) SSH_ONION=1; shift ;;
    --ssh-client-key) SSH_CLIENT_KEY="$2"; shift 2 ;;
    --close-public-ssh) CLOSE_PUBLIC_SSH=1; shift ;;
    --no-vanguards) USE_VANGUARDS=0; shift ;;
    --only-ssh) ONLY_SSH=1; shift ;;
    --render-only) RENDER_ONLY="$2"; shift 2 ;;
    --app-src) APP_SRC="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown option $1" ;;
  esac
done

case "$NETWORK" in testnet|mainnet) ;; *) die "--network must be testnet or mainnet" ;; esac
case "$BTC_MODE" in hot|watchonly) ;; *) die "--btc-mode must be hot or watchonly" ;; esac
[ "$BTC_MODE" = "watchonly" ] && [ -z "$BTC_XPUB" ] && [ -z "$RENDER_ONLY" ] && die "--btc-mode watchonly needs --btc-xpub"
[ "$CLOSE_PUBLIC_SSH" = 1 ] && SSH_ONION=1
[ -z "$SHA_FILE" ] && SHA_FILE="${ZIP}.sha256"

if [ "$NETWORK" = "mainnet" ]; then
  ELECTRUM_NET_FLAG=""; ELECTRUM_SOCK_PORT=7777; MONERO_NET_FLAG=""; MONERO_NETTYPE="mainnet"
else
  ELECTRUM_NET_FLAG="--testnet"; ELECTRUM_SOCK_PORT=7777; MONERO_NET_FLAG="--stagenet"; MONERO_NETTYPE="stagenet"
fi

valid_hostport() { [[ "$1" =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}(:[st])?$ ]]; }

ROOT=""
DB_PASS="__DB_PASSWORD__"
REDIS_PASS="__REDIS_PASSWORD__"
ONION_HOST="__ONION_ADDRESS__"

put() {
  local target="${ROOT}$1" mode="${2:-644}"
  mkdir -p "$(dirname "$target")"
  cat >"$target"
  chmod "$mode" "$target"
}

render_torrc() {
  put /etc/tor/torrc 644 <<EOF
ClientOnly 1
SafeLogging 1
Log notice syslog
AvoidDiskWrites 1
SocksPort 127.0.0.1:9050
SocksPort 127.0.0.1:9051
SocksPort 127.0.0.1:9052
HTTPTunnelPort 127.0.0.1:9053
SocksPolicy accept 127.0.0.1
SocksPolicy accept6 [::1]
SocksPolicy reject *
HiddenServiceDir /var/lib/tor/air-raptor
HiddenServiceVersion 3
HiddenServicePort 80 127.0.0.1:8080
HiddenServiceExportCircuitID haproxy
HiddenServiceEnableIntroDoSDefense 1
HiddenServiceEnableIntroDoSRatePerSec 25
HiddenServiceEnableIntroDoSBurstPerSec 200
HiddenServicePoWDefensesEnabled 1
HiddenServicePoWQueueRate 250
HiddenServicePoWQueueBurst 2500
EOF
  if [ "$USE_VANGUARDS" = 1 ]; then
    cat >>"${ROOT}/etc/tor/torrc" <<EOF
ControlSocket /run/tor/control GroupWritable RelaxDirModeCheck
ControlSocketsGroupWritable 1
CookieAuthentication 1
CookieAuthFile /run/tor/control.authcookie
CookieAuthFileGroupReadable 1
EOF
  fi
  if [ "$SSH_ONION" = 1 ]; then
    cat >>"${ROOT}/etc/tor/torrc" <<EOF
HiddenServiceDir /var/lib/tor/air-raptor-ssh
HiddenServiceVersion 3
HiddenServicePort 22 127.0.0.1:22
EOF
  fi
}

render_nginx() {
  put /etc/nginx/nginx.conf 644 <<'EOF'
user www-data;
worker_processes auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log crit;
events { worker_connections 2048; }
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log off;
    sendfile on;
    tcp_nopush on;
    server_tokens off;
    types_hash_max_size 2048;
    include /etc/nginx/conf.d/*.conf;
}
EOF
  put /etc/nginx/conf.d/air-raptor.conf 644 <<'EOF'
map $request_method $login_post_key { default ""; POST $binary_remote_addr; }
map $request_method $write_key { default ""; POST $binary_remote_addr; PUT $binary_remote_addr; PATCH $binary_remote_addr; DELETE $binary_remote_addr; }

limit_req_zone $login_post_key      zone=login_limit:10m   rate=10r/m;
limit_req_zone $write_key           zone=write_limit:10m   rate=40r/m;
limit_req_zone $binary_remote_addr  zone=gate_limit:10m    rate=30r/m;
limit_req_zone $binary_remote_addr  zone=search_limit:10m  rate=3r/s;
limit_req_zone $binary_remote_addr  zone=global_limit:20m  rate=20r/s;
limit_req_zone $server_name         zone=server_limit:1m   rate=400r/s;
limit_req_zone $binary_remote_addr  zone=static_limit:10m  rate=100r/s;
limit_req_zone $server_name         zone=search_server:1m  rate=25r/s;
map $arg_page $deep_key { default ""; ~^([3-9]|[1-9][0-9]+)$ $binary_remote_addr; }
limit_req_zone $deep_key            zone=deep_limit:10m    rate=1r/s;
limit_conn_zone $binary_remote_addr zone=conn_limit:10m;
limit_conn_zone $server_name        zone=server_conn:1m;

fastcgi_cache_path /var/cache/nginx/yr levels=1:2 keys_zone=yr_cache:20m max_size=200m inactive=10m use_temp_path=off;
map $http_cookie $has_session { default 0; ~*_session= 1; }
map $request_method $cache_skip_method { default 1; GET 0; HEAD 0; }
map "" $gate_enforced { default 1; }
map "$gate_enforced|$http_cookie|$request_uri" $gate_open {
    default 0;
    "~^0\|" 1;
    "~*^1\|([^|]*[; ])?vp=" 1;
    "~*^1\|[^|]*_session=" 1;
    "~^1\|[^|]*\|/(gate|verify|up)(/|\?|$)" 1;
}

map $http_x_forwarded_proto $fastcgi_https { default off; https on; }

upstream fpm_general  { server unix:/run/php/air-general.sock; }
upstream fpm_critical { server unix:/run/php/air-critical.sock; }
map $request_uri $php_upstream {
    default fpm_general;
    ~^/(login|register|2fa|recover|logout|wallet|checkout|confirmation|order|orders|dashboard|disputes)(/|\?|$) fpm_critical;
}

server {
    listen 127.0.0.1:8080 proxy_protocol;
    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;
    access_log off;
    absolute_redirect off;
    port_in_redirect off;
    error_log /var/log/nginx/error.log crit;
    server_name _;
    root /var/www/air-raptor/public;
    index index.php;

    server_tokens off;
    charset utf-8;

    client_max_body_size 1m;
    client_body_buffer_size 16k;
    client_header_buffer_size 2k;
    large_client_header_buffers 4 8k;
    client_body_timeout 10s;
    client_header_timeout 10s;
    keepalive_timeout 20s;
    keepalive_requests 200;
    send_timeout 15s;
    reset_timedout_connection on;

    limit_req_status 429;
    limit_conn_status 429;
    limit_conn conn_limit 20;
    limit_conn server_conn 1500;
    limit_req zone=global_limit burst=60 nodelay;

    error_page 429 /429.html;
    location = /429.html { internal; add_header Retry-After 30 always; add_header Cache-Control "no-store" always; }

    gzip on;
    gzip_comp_level 4;
    gzip_types text/plain text/css application/json application/javascript image/svg+xml;

    if ($request_method !~ ^(GET|HEAD|POST)$) { return 405; }

    location ~* ^/(wp-admin|wp-login|wp-content|xmlrpc\.php|phpmyadmin|pma|adminer|cgi-bin|vendor/phpunit|\.git|\.env|\.svn|boot\.ini|etc/passwd) { return 444; }
    location ~ /\.(?!well-known) { return 444; }
    location ~* ^/(composer\.(json|lock)|package(-lock)?\.json|artisan|phpunit\.xml)$ { return 444; }
    location ~* ^/storage/.*\.(php|phtml|phar|sh|pl|py)$ { return 444; }

    location ~ ^/(gate|verify)(/|$) {
        limit_req zone=gate_limit burst=10 nodelay;
        try_files $uri /index.php?$query_string;
    }

    location ~ ^/(login|register|2fa/verify|recover.*)$ {
        limit_req zone=login_limit burst=5 nodelay;
        limit_req zone=server_limit burst=200 nodelay;
        try_files $uri /index.php?$query_string;
    }

    location = /search {
        limit_req zone=search_limit burst=8 nodelay;
        limit_req zone=deep_limit burst=3 nodelay;
        limit_req zone=search_server burst=30 nodelay;
        limit_req zone=server_limit burst=200 nodelay;
        try_files $uri /index.php?$query_string;
    }

    location ~ ^/(seller/products|profile/avatar|disputes|support|messages|orders)(/|$) {
        client_max_body_size 12m;
        limit_req zone=write_limit burst=10 nodelay;
        limit_req zone=server_limit burst=200 nodelay;
        try_files $uri /index.php?$query_string;
    }

    location ~ ^/livewire/livewire\.min\.js(?:\.map)?$ {
        limit_req zone=static_limit burst=300 nodelay;
        try_files $uri /index.php?$query_string;
    }

    location ~* \.(?:css|js|woff2?|png|jpe?g|gif|svg|ico|webp)$ {
        expires 7d;
        add_header Cache-Control "public";
        try_files $uri =404;
        limit_req zone=static_limit burst=300 nodelay;
    }

    location / {
        limit_req zone=write_limit burst=10 nodelay;
        limit_req zone=server_limit burst=200 nodelay;
        try_files $uri $uri/ /index.php?$query_string;
    }

    location ~ \.php$ {
        fastcgi_pass $php_upstream;
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        fastcgi_param HTTPS $fastcgi_https;
        include fastcgi_params;
        fastcgi_read_timeout 30s;
        fastcgi_send_timeout 30s;
        fastcgi_connect_timeout 5s;
        fastcgi_buffers 16 16k;
        fastcgi_buffer_size 32k;

        if ($gate_open = 0) { return 303 /gate; }

        set $cacheable 0;
        if ($uri = /index.php) { set $cacheable 1; }
        set $skip_cache 0;
        if ($has_session) { set $skip_cache 1; }
        if ($cache_skip_method) { set $skip_cache 1; }
        if ($request_uri !~ ^/(\?.*)?$|^/(special-offers|rules|support|search)(\?.*)?$) { set $skip_cache 1; }

        fastcgi_cache yr_cache;
        fastcgi_cache_key "$scheme$host$request_uri";
        fastcgi_cache_valid 200 60s;
        fastcgi_cache_lock on;
        fastcgi_cache_lock_timeout 5s;
        fastcgi_cache_use_stale error timeout updating http_500 http_503;
        fastcgi_cache_background_update on;
        fastcgi_cache_bypass $skip_cache;
        fastcgi_no_cache $skip_cache;
        fastcgi_ignore_headers Cache-Control Expires;
        add_header X-Cache $upstream_cache_status always;
    }
}
EOF
}

render_php() {
  put /etc/php/8.3/fpm/pool.d/air-general.conf 644 <<'EOF'
[air-general]
user = airapp
group = airapp
listen = /run/php/air-general.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0660
listen.backlog = 511
pm = dynamic
pm.max_children = 24
pm.start_servers = 6
pm.min_spare_servers = 4
pm.max_spare_servers = 10
pm.max_requests = 500
pm.process_idle_timeout = 20s
request_terminate_timeout = 30s
clear_env = yes
catch_workers_output = no
php_admin_value[error_log] = /var/lib/air-raptor/php-error.log
php_admin_flag[log_errors] = on
php_admin_flag[display_errors] = off
php_admin_value[open_basedir] = /var/www/air-raptor/:/var/lib/air-raptor/tmp/:/usr/bin/gpg:/usr/local/bin/gpg:/bin/gpg
php_admin_value[sys_temp_dir] = /var/lib/air-raptor/tmp
php_admin_value[upload_tmp_dir] = /var/lib/air-raptor/tmp
php_admin_value[session.save_path] = /var/lib/air-raptor/tmp
php_admin_value[upload_max_filesize] = 6M
php_admin_value[post_max_size] = 12M
php_admin_value[memory_limit] = 256M
php_admin_value[max_execution_time] = 30
php_admin_value[max_input_time] = 20
php_admin_value[max_input_vars] = 500
php_admin_value[max_file_uploads] = 6
php_admin_value[disable_functions] = exec,passthru,shell_exec,system,popen,pcntl_exec,pcntl_fork,pcntl_alarm,pcntl_signal,posix_kill,posix_setuid,posix_setgid,posix_mkfifo,fsockopen,pfsockopen,mail,dl,symlink,link,show_source,highlight_file,phpinfo,ini_alter,socket_create,socket_connect,socket_create_listen
EOF
  sed -e 's/^\[air-general\]/[air-critical]/' -e 's#air-general.sock#air-critical.sock#' \
      -e 's/^pm.max_children = 24/pm.max_children = 12/' -e 's/^pm.start_servers = 6/pm.start_servers = 4/' \
      -e 's/^pm.min_spare_servers = 4/pm.min_spare_servers = 2/' -e 's/^pm.max_spare_servers = 10/pm.max_spare_servers = 6/' \
      -e 's/^listen.backlog = 511/listen.backlog = 255/' \
      "${ROOT}/etc/php/8.3/fpm/pool.d/air-general.conf" >"${ROOT}/etc/php/8.3/fpm/pool.d/air-critical.conf"
  chmod 644 "${ROOT}/etc/php/8.3/fpm/pool.d/air-critical.conf"
  put /etc/php/8.3/fpm/conf.d/90-air.ini 644 <<'EOF'
expose_php = Off
date.timezone = UTC
allow_url_fopen = Off
allow_url_include = Off
session.use_strict_mode = 1
session.cookie_httponly = 1
opcache.enable = 1
opcache.validate_timestamps = 0
opcache.save_comments = 1
EOF
  put /etc/php/8.3/cli/conf.d/90-air.ini 644 <<'EOF'
expose_php = Off
date.timezone = UTC
allow_url_include = Off
memory_limit = 512M
EOF
}

render_systemd() {
  local hard="NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=no
SystemCallArchitectures=native
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6"

  put /etc/systemd/system/php8.3-fpm.service.d/10-air.conf 644 <<EOF
[Service]
$hard
ProtectSystem=strict
ReadWritePaths=/var/www/air-raptor /var/lib/air-raptor /run/php /var/log /var/lib/php
EOF
  put /etc/systemd/system/nginx.service.d/10-air.conf 644 <<EOF
[Service]
$hard
ProtectSystem=strict
ReadWritePaths=/var/log/nginx /var/cache/nginx /run
EOF
  put /etc/systemd/system/redis-server.service.d/10-air.conf 644 <<EOF
[Service]
$hard
ProtectSystem=strict
ReadWritePaths=/var/lib/redis /var/log/redis /run/redis
EOF
  put /etc/systemd/system/mariadb.service.d/10-air.conf 644 <<EOF
[Service]
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictRealtime=yes
LockPersonality=yes
SystemCallArchitectures=native
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
EOF

  put /etc/systemd/system/air-queue.service 644 <<EOF
[Unit]
Description=AIR Raptor queue worker
After=mariadb.service redis-server.service tor.service
Requires=mariadb.service redis-server.service

[Service]
User=airapp
Group=airapp
WorkingDirectory=/var/www/air-raptor
ExecStart=/usr/bin/php artisan queue:work --sleep=3 --tries=3 --max-time=3600
Restart=always
RestartSec=5
$hard
ProtectSystem=strict
ReadWritePaths=/var/www/air-raptor/storage /var/www/air-raptor/bootstrap/cache /var/lib/air-raptor

[Install]
WantedBy=multi-user.target
EOF
  put /etc/systemd/system/air-scheduler.service 644 <<EOF
[Unit]
Description=AIR Raptor scheduler tick
After=mariadb.service redis-server.service tor.service

[Service]
Type=oneshot
User=airapp
Group=airapp
WorkingDirectory=/var/www/air-raptor
ExecStart=/usr/bin/php artisan schedule:run --no-interaction
$hard
ProtectSystem=strict
ReadWritePaths=/var/www/air-raptor/storage /var/www/air-raptor/bootstrap/cache /var/lib/air-raptor
EOF
  put /etc/systemd/system/air-scheduler.timer 644 <<'EOF'
[Unit]
Description=AIR Raptor scheduler every minute

[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF
  put /etc/systemd/system/air-backup.service 644 <<EOF
[Unit]
Description=AIR Raptor encrypted backup

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/air-backup
PrivateTmp=yes
ProtectHome=yes
NoNewPrivileges=yes
EOF
  put /etc/systemd/system/air-backup.timer 644 <<'EOF'
[Unit]
Description=AIR Raptor backup every 6 hours

[Timer]
OnCalendar=*-*-* 00,06,12,18:17:00
RandomizedDelaySec=600
Persistent=true

[Install]
WantedBy=timers.target
EOF
  put /etc/systemd/system/electrum.service 644 <<EOF
[Unit]
Description=Electrum daemon (BTC) over Tor
After=tor.service
Requires=tor.service

[Service]
User=deploybtc
Group=deploybtc
Environment=HOME=/var/lib/deploybtc
ExecStart=/opt/electrum/venv/bin/python /opt/electrum/run_electrum ${ELECTRUM_NET_FLAG} --dir /var/lib/deploybtc/electrum --proxy socks5:127.0.0.1:9051 --server ${ELECTRUM_SERVER:-__ELECTRUM_SERVER__} --oneserver daemon
ExecStartPost=/usr/local/sbin/air-electrum-load
Restart=on-failure
RestartSec=10
$hard
ProtectSystem=strict
ReadWritePaths=/var/lib/deploybtc
EOF
  put /etc/systemd/system/monero-wallet-rpc.service 644 <<EOF
[Unit]
Description=monero-wallet-rpc over Tor
After=tor.service
Requires=tor.service

[Service]
User=deployxmr
Group=deployxmr
Environment=HOME=/var/lib/deployxmr
ExecStart=/opt/monero/monero-wallet-rpc ${MONERO_NET_FLAG} --config-file /etc/air-raptor/monero-wallet-rpc.conf
Restart=on-failure
RestartSec=10
$hard
ProtectSystem=strict
ReadWritePaths=/var/lib/deployxmr
EOF
  put /etc/air-raptor/monero-wallet-rpc.conf 640 <<EOF
daemon-address=${MONERO_NODE:-__MONERO_NODE__}
untrusted-daemon=1
proxy=127.0.0.1:9052
rpc-bind-ip=127.0.0.1
rpc-bind-port=18083
rpc-login=__XMR_RPC_USER__:__XMR_RPC_PASSWORD__
wallet-file=/var/lib/deployxmr/wallets/air
password-file=/etc/air-raptor/xmr-wallet.pass
log-file=/dev/null
log-level=0
max-concurrency=2
non-interactive=1
EOF
}

nft_user_rule() {
  local user="$1" rule="$2"
  if [ -n "$RENDER_ONLY" ] || getent passwd "$user" >/dev/null 2>&1; then
    printf '    meta skuid "%s" %s\n' "$user" "$rule"
  fi
}

render_nft() {
  local ssh_rule="" user_rules
  [ "$CLOSE_PUBLIC_SSH" = 1 ] || ssh_rule='tcp dport 22 ct state new limit rate 6/minute burst 6 packets accept'
  user_rules="$(
    nft_user_rule debian-tor accept
    nft_user_rule _apt 'tcp dport { 80, 443 } accept'
    nft_user_rule systemd-resolve 'meta l4proto { tcp, udp } th dport 53 accept'
    nft_user_rule systemd-timesync 'udp dport 123 accept'
    nft_user_rule systemd-network 'udp dport { 67, 547 } accept'
  )"
  [ -n "$RENDER_ONLY" ] || getent passwd debian-tor >/dev/null 2>&1 || die "the debian-tor user does not exist; install tor first"
  put /etc/nftables.conf 644 <<EOF
#!/usr/sbin/nft -f
flush ruleset

table inet airraptor {
  chain input {
    type filter hook input priority 0; policy drop;
    iif lo accept
    ct state established,related accept
    ct state invalid drop
    ip protocol icmp icmp type { echo-request, destination-unreachable, time-exceeded } limit rate 5/second accept
    ip6 nexthdr icmpv6 accept
    $ssh_rule
  }
  chain forward {
    type filter hook forward priority 0; policy drop;
  }
  chain output {
    type filter hook output priority 0; policy drop;
    oif lo accept
    ct state established,related accept
$user_rules
    limit rate 3/minute log prefix "air-egress-drop " level info
    counter drop
  }
}
EOF
}

render_ssh() {
  put /etc/fail2ban/jail.d/air-sshd.local 644 <<EOF
[sshd]
enabled = $([ "$CLOSE_PUBLIC_SSH" = 1 ] && echo false || echo true)
backend = systemd
maxretry = 4
findtime = 10m
bantime = 1h
EOF
  put /etc/ssh/sshd_config.d/90-air.conf 644 <<EOF
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
MaxAuthTries 3
LoginGraceTime 20
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
$([ "$CLOSE_PUBLIC_SSH" = 1 ] && echo "ListenAddress 127.0.0.1")
EOF
  if [ "$CLOSE_PUBLIC_SSH" = 1 ]; then
    put /etc/systemd/system/ssh.socket.d/10-air-loopback.conf 644 <<'EOF'
[Socket]
ListenStream=
ListenStream=127.0.0.1:22
EOF
  fi
}

render_misc() {
  put /etc/sysctl.d/90-air.conf 644 <<'EOF'
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.tcp_rfc1337 = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
kernel.yama.ptrace_scope = 2
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.suid_dumpable = 0
EOF
  put /etc/mysql/mariadb.conf.d/99-air.cnf 644 <<'EOF'
[mysqld]
bind-address = 127.0.0.1
skip-name-resolve
local_infile = 0
symbolic-links = 0
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci
max_connections = 120
log_error = /var/log/mysql/error.log
EOF
  put /etc/redis/redis.conf 640 <<EOF
bind 127.0.0.1 -::1
port 6379
protected-mode yes
requirepass ${REDIS_PASS}
appendonly yes
dir /var/lib/redis
daemonize no
supervised systemd
maxmemory 256mb
maxmemory-policy noeviction
EOF
  put /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  put /etc/apt/apt.conf.d/52air-unattended 644 <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}-security";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:30";
EOF
  render_ssh
  put /usr/local/sbin/air-leakcheck 755 <<'EOF'
#!/usr/bin/env bash
set -u
echo "--- established connections to non-loopback addresses (only tor, apt and your own ssh may appear)"
ss -tnp state established '( not dst 127.0.0.1 and not dst [::1] )'
echo "--- direct request as the app user (must fail)"
if runuser -u airapp -- curl -s -m 8 -o /dev/null https://check.torproject.org/; then echo "LEAK: direct connection succeeded"; else echo "ok: direct connection blocked"; fi
echo "--- same request through Tor (must say IsTor true)"
curl -s -m 40 --socks5-hostname 127.0.0.1:9050 https://check.torproject.org/api/ip
echo
EOF
}

render_tools() {
  put /usr/local/sbin/air-backup 700 <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
umask 077
dest=/var/backups/air-raptor
mkdir -p "$dest"
stamp=$(date -u +%Y%m%dT%H%M%SZ)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mysqldump --single-transaction --routines --triggers air_raptor | gzip >"$tmp/db.sql.gz"
tar -C / -czf "$tmp/files.tgz" --ignore-failed-read var/www/air-raptor/storage/app var/www/air-raptor/.env var/lib/deploybtc/electrum var/lib/deployxmr/wallets etc/air-raptor var/lib/tor/air-raptor var/lib/tor/air-raptor-ssh
tar -C "$tmp" -cf - db.sql.gz files.tgz | gpg --batch --yes --pinentry-mode loopback --passphrase-file /root/.air-backup-pass --symmetric --cipher-algo AES256 -o "$dest/air-$stamp.tar.gpg"
find "$dest" -name 'air-*.tar.gpg' -mtime +14 -delete
EOF
  put /usr/local/sbin/air-electrum-load 755 <<EOF
#!/usr/bin/env bash
set -euo pipefail
run() { /opt/electrum/venv/bin/python /opt/electrum/run_electrum ${ELECTRUM_NET_FLAG} --dir /var/lib/deploybtc/electrum "\$@"; }
for _ in \$(seq 1 40); do run getinfo >/dev/null 2>&1 && break; sleep 2; done
if [ -s /etc/air-raptor/electrum.pass ]; then
  run load_wallet -W "\$(cat /etc/air-raptor/electrum.pass)"
else
  run load_wallet
fi
EOF
  put /usr/local/sbin/air-confirm-ssh-onion 755 <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
install -d -m 755 /var/lib/air-raptor
date -u +%FT%TZ >/var/lib/air-raptor/ssh-onion-ok
echo "recorded: you may now re-run vps-onion.sh with --close-public-ssh"
EOF
}

env_set() {
  local key="$1" value="$2" file="$3"
  awk -v k="$key" -v v="$value" 'BEGIN{FS=OFS="="} $1==k{print k "=" v; f=1; next} {print} END{if(!f) print k "=" v}' "$file" >"$file.tmp"
  mv "$file.tmp" "$file"
}

render_env() {
  local src="$1" out="${ROOT}${APP_DIR}/.env"
  mkdir -p "$(dirname "$out")"
  cp "$src/.env.production.example" "$out"
  chmod 640 "$out"
  env_set APP_URL "http://${ONION_HOST}" "$out"
  env_set ONION_ADDRESS "${ONION_HOST}" "$out"
  env_set ACCESS_MODE tor_only "$out"
  env_set TRUSTED_PROXIES "" "$out"
  env_set SESSION_SECURE_COOKIE false "$out"
  env_set HIDE_CLIENT_ADDRESS true "$out"
  env_set OUTBOUND_PROXY "socks5h://127.0.0.1:9050" "$out"
  env_set WALLET_REQUIRE_LOOPBACK true "$out"
  env_set SELLER_DIRECT_PUBLISH true "$out"
  env_set DB_HOST 127.0.0.1 "$out"
  env_set DB_DATABASE air_raptor "$out"
  env_set DB_USERNAME air_raptor "$out"
  env_set DB_PASSWORD "${DB_PASS}" "$out"
  env_set REDIS_HOST 127.0.0.1 "$out"
  env_set REDIS_PASSWORD "${REDIS_PASS}" "$out"
  env_set WALLET_NETWORK_BTC "$([ "$NETWORK" = mainnet ] && echo mainnet || echo testnet)" "$out"
  env_set WALLET_NETWORK_XMR "$MONERO_NETTYPE" "$out"
  env_set WALLET_ALLOW_MAINNET false "$out"
  env_set WALLET_REAL_SEND_ENABLED false "$out"
  env_set ELECTRUM_RPC_URL "http://127.0.0.1:${ELECTRUM_SOCK_PORT}" "$out"
  env_set ELECTRUM_RPC_USER "${ELECTRUM_RPC_USER_V:-__ELECTRUM_RPC_USER__}" "$out"
  env_set ELECTRUM_RPC_PASSWORD "${ELECTRUM_RPC_PASSWORD_V:-__ELECTRUM_RPC_PASSWORD__}" "$out"
  env_set ELECTRUM_RPC_WALLET /var/lib/deploybtc/electrum/wallets/default_wallet "$out"
  env_set MONERO_RPC_URL "http://127.0.0.1:18083" "$out"
  env_set MONERO_RPC_USER "${XMR_RPC_USER_V:-__XMR_RPC_USER__}" "$out"
  env_set MONERO_RPC_PASSWORD "${XMR_RPC_PASSWORD_V:-__XMR_RPC_PASSWORD__}" "$out"
  env_set MONEROD_RPC_URL "" "$out"
  env_set MONERO_REMOTE_DAEMON true "$out"
  env_set COINGECKO_API_KEY "${COINGECKO_API_KEY:-}" "$out"
  env_set SEED_ADMIN_PASSWORD "${ADMIN_PASS:-__ADMIN_PASSWORD__}" "$out"
  env_set DEFAULT_ADMIN_PASSWORD "${ADMIN_PASS:-__ADMIN_PASSWORD__}" "$out"
  env_set BLOCKCHAIN_WEBHOOK_SECRET "${WEBHOOK_SECRET:-__WEBHOOK_SECRET__}" "$out"
  env_set QUEUE_CONNECTION redis "$out"
}

fpr_of() {
  gpg --batch --show-keys --with-colons "$1" 2>/dev/null | awk -F: '$1=="pub"{p=1; n++} $1=="fpr"&&p{print $10; p=0} END{exit (n==1)?0:1}'
}

key_matches() {
  local file="$1" expected="$2" got
  got="$(fpr_of "$file")" || return 1
  [ "$got" = "$expected" ]
}

import_pinned_key() {
  local file="$1" expected="$2" home="$3"
  key_matches "$file" "$expected" || die "key fingerprint mismatch for $file (expected $expected)"
  mkdir -p "$home"; chmod 700 "$home"
  gpg --batch --homedir "$home" --import "$file" >/dev/null 2>&1 || die "could not import $file"
}

verify_detached() {
  local sig="$1" data="$2" home="$3" expected="$4" status
  status="$(gpg --batch --homedir "$home" --status-fd 1 --verify "$sig" "$data" 2>/dev/null)" || return 1
  grep -q '^\[GNUPG:\] GOODSIG ' <<<"$status" || return 1
  grep -q '^\[GNUPG:\] \(BADSIG\|ERRSIG\|EXPKEYSIG\|REVKEYSIG\|EXPSIG\) ' <<<"$status" && return 1
  awk -v e="$expected" '$1=="[GNUPG:]" && $2=="VALIDSIG" && $NF==e {ok=1} END{exit ok?0:1}' <<<"$status"
}

verified_cleartext() {
  local file="$1" home="$2" expected="$3" out="$4" status
  status="$(gpg --batch --homedir "$home" --status-fd 1 --output "$out" --decrypt "$file" 2>/dev/null)" || return 1
  grep -q '^\[GNUPG:\] GOODSIG ' <<<"$status" || return 1
  grep -q '^\[GNUPG:\] \(BADSIG\|ERRSIG\|EXPKEYSIG\|REVKEYSIG\|EXPSIG\) ' <<<"$status" && return 1
  awk -v e="$expected" '$1=="[GNUPG:]" && $2=="VALIDSIG" && $NF==e {ok=1} END{exit ok?0:1}' <<<"$status"
}

hash_for() {
  awk -v f="$2" 'index($0,f)==1 { for(i=NF;i>0;i--) if ($i ~ /^[0-9a-f]{64},?$/) { gsub(",","",$i); print $i; exit } }' "$1"
}

tor_get() { curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --socks5-hostname 127.0.0.1:9050 -o "$2" "$1"; }

gen() { head -c 96 /dev/urandom | base64 | tr -d '/+=\n' | cut -c1-"${1:-32}"; }

SRC_DIR=""
prepare_source() {
  if [ -n "${APP_SRC:-}" ]; then SRC_DIR="$APP_SRC"; return; fi
  [ -f "$ZIP" ] || die "archive $ZIP not found"
  if [ -n "$RENDER_ONLY" ]; then say "render-only: archive checksum not verified"; else
    [ -f "$SHA_FILE" ] || die "checksum file $SHA_FILE not found"
    (cd "$(dirname "$ZIP")" && sha256sum -c "$(basename "$SHA_FILE")") || die "archive checksum mismatch"
  fi
  SRC_DIR="$(mktemp -d)"
  unzip -q "$ZIP" -d "$SRC_DIR"
  if [ ! -f "$SRC_DIR/artisan" ]; then SRC_DIR="$(dirname "$(find "$SRC_DIR" -maxdepth 2 -name artisan | head -1)")"; fi
  [ -f "$SRC_DIR/artisan" ] || die "artisan not found in the archive"
}

render_all() {
  render_torrc; render_nginx; render_php; render_systemd; render_nft; render_misc; render_tools
  [ -n "$SRC_DIR" ] && render_env "$SRC_DIR"
  return 0
}

setup_users() {
  id airapp >/dev/null 2>&1 || useradd --system --home /var/lib/air-raptor --shell /usr/sbin/nologin airapp
  id deploybtc >/dev/null 2>&1 || useradd --system --create-home --home-dir /var/lib/deploybtc --shell /usr/sbin/nologin deploybtc
  id deployxmr >/dev/null 2>&1 || useradd --system --create-home --home-dir /var/lib/deployxmr --shell /usr/sbin/nologin deployxmr
  install -d -o airapp -g airapp -m 750 /var/lib/air-raptor /var/lib/air-raptor/tmp
  install -d -o root -g root -m 750 /etc/air-raptor
  install -d -o www-data -g www-data -m 700 /var/cache/nginx/yr
}

install_packages() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends nginx php8.3-fpm php8.3-cli php8.3-mysql php8.3-redis php8.3-mbstring php8.3-xml php8.3-curl php8.3-intl php8.3-gd php8.3-bcmath php8.3-zip php8.3-gmp \
    mariadb-server redis-server tor nftables fail2ban gnupg curl unzip acl composer python3 python3-venv libsecp256k1-2 unattended-upgrades ca-certificates
  [ "$USE_VANGUARDS" = 1 ] && apt-get install -y -qq --no-install-recommends vanguards || true
}

wait_for_tor() {
  for _ in $(seq 1 90); do
    if curl -fsS -m 10 --socks5-hostname 127.0.0.1:9050 https://check.torproject.org/api/ip 2>/dev/null | grep -q '"IsTor":true'; then return 0; fi
    sleep 4
  done
  die "Tor did not become usable"
}

install_electrum() {
  local work gh="$1" tgz="Electrum-${ELECTRUM_VERSION}.tar.gz"
  work="$(mktemp -d)"
  import_pinned_key "$gh/ThomasV.asc" "$ELECTRUM_FPR" "$work/gnupg"
  tor_get "https://download.electrum.org/${ELECTRUM_VERSION}/${tgz}" "$work/$tgz"
  tor_get "https://download.electrum.org/${ELECTRUM_VERSION}/${tgz}.asc" "$work/$tgz.asc"
  verify_detached "$work/$tgz.asc" "$work/$tgz" "$work/gnupg" "$ELECTRUM_FPR" || die "Electrum signature check failed"
  rm -rf /opt/electrum; mkdir -p /opt/electrum
  tar -xzf "$work/$tgz" -C /opt/electrum --strip-components=1
  python3 -m venv /opt/electrum/venv
  /opt/electrum/venv/bin/pip install --quiet --proxy http://127.0.0.1:9053 --require-hashes -r /opt/electrum/contrib/deterministic-build/requirements.txt
  chown -R root:root /opt/electrum
  rm -rf "$work"
}

install_monero() {
  local work gh="$1" tar="monero-linux-x64-v${MONERO_VERSION}.tar.bz2" want got
  work="$(mktemp -d)"
  import_pinned_key "$gh/binaryfate.asc" "$MONERO_FPR" "$work/gnupg"
  tor_get "https://www.getmonero.org/downloads/hashes.txt" "$work/hashes.txt"
  verified_cleartext "$work/hashes.txt" "$work/gnupg" "$MONERO_FPR" "$work/hashes.plain" || die "Monero hashes.txt signature check failed"
  want="$(hash_for "$work/hashes.plain" "$tar")"
  [ -n "$want" ] || die "no signed hash for $tar"
  tor_get "https://downloads.getmonero.org/cli/${tar}" "$work/$tar"
  got="$(sha256sum "$work/$tar" | cut -d' ' -f1)"
  [ "$got" = "$want" ] || die "Monero archive hash mismatch"
  rm -rf /opt/monero; mkdir -p /opt/monero
  tar -xjf "$work/$tar" -C /opt/monero --strip-components=1 --wildcards '*/monero-wallet-rpc' '*/monero-wallet-cli'
  chmod 755 /opt/monero/monero-wallet-rpc /opt/monero/monero-wallet-cli
  rm -rf "$work"
}

emit_keys() {
  local dir="$1"
  cat >"$dir/ThomasV.asc" <<'KEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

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
=sUYl
-----END PGP PUBLIC KEY BLOCK-----
KEY
  cat >"$dir/binaryfate.asc" <<'KEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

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
lmE0kDaYQqoBKXNXcybElBID8Q==
=tkJZ
-----END PGP PUBLIC KEY BLOCK-----
KEY
}

already_deployed() { [ -e "${APP_DIR}/.env" ]; }

only_ssh() {
  [ "$(id -u)" = 0 ] || die "run as root"
  already_deployed || die "no deployment found at ${APP_DIR}; run the full script first"
  [ "$CLOSE_PUBLIC_SSH" = 1 ] || die "--only-ssh is meant for --close-public-ssh"
  [ -f /var/lib/air-raptor/ssh-onion-ok ] || die "run air-confirm-ssh-onion after logging in through the onion SSH service first"
  [ -s /var/lib/tor/air-raptor-ssh/hostname ] || die "the SSH onion service does not exist yet; deploy with --ssh-onion first"
  [ -s /root/.ssh/authorized_keys ] || die "no root authorized_keys: closing public SSH would lock you out"
  SSH_ONION=1
  render_ssh
  render_nft
  sshd -t
  nft -c -f /etc/nftables.conf
  systemctl daemon-reload
  systemctl restart fail2ban 2>/dev/null || true
  systemctl restart ssh.socket 2>/dev/null || true
  systemctl restart ssh 2>/dev/null || systemctl restart sshd
  nft -f /etc/nftables.conf
  say "public SSH is closed; SSH now answers on 127.0.0.1 and through the onion service only"
}

real_run() {
  [ "$(id -u)" = 0 ] || die "run as root"
  if already_deployed; then die "a deployment already exists at ${APP_DIR}; this script is for the first deployment (it would erase it). Use --only-ssh to close public SSH."; fi
  . /etc/os-release; [ "${VERSION_ID:-}" = "24.04" ] || die "Ubuntu 24.04 required"
  [ "$(uname -m)" = "x86_64" ] || die "x86_64 required"
  valid_hostport "$ELECTRUM_SERVER" || die "--electrum-server must look like host:port:s"
  valid_hostport "$MONERO_NODE" || die "--monero-node must look like host:port"
  if [ "$CLOSE_PUBLIC_SSH" = 1 ]; then
    [ -f /var/lib/air-raptor/ssh-onion-ok ] || die "run air-confirm-ssh-onion after logging in through the onion SSH service first"
    [ -s /root/.ssh/authorized_keys ] || die "no root authorized_keys: closing public SSH would lock you out"
  fi
  [ -s /root/.ssh/authorized_keys ] || die "no root authorized_keys: SSH hardening would lock you out"

  prepare_source
  ADMIN_PASS="$(gen 24)A1!"
  DB_PASS="$(gen 32)"; REDIS_PASS="$(gen 32)"; WEBHOOK_SECRET="$(gen 40)"
  ELECTRUM_RPC_USER_V="rpc$(gen 6)"; ELECTRUM_RPC_PASSWORD_V="$(gen 32)"
  XMR_RPC_USER_V="rpc$(gen 6)"; XMR_RPC_PASSWORD_V="$(gen 32)"
  if [ -n "$ENV_FILE" ]; then
    [ -f "$ENV_FILE" ] || die "env file $ENV_FILE not found"
    set -a
    # shellcheck disable=SC1090
    . "$ENV_FILE"
    set +a
  fi

  install_packages
  setup_users
  ROOT=""
  render_torrc; render_nginx; render_php; render_tools
  mkdir -p /var/lib/tor/air-raptor
  systemctl enable --now tor
  systemctl restart tor
  wait_for_tor
  for _ in $(seq 1 60); do [ -s /var/lib/tor/air-raptor/hostname ] && break; sleep 2; done
  ONION_HOST="$(cat /var/lib/tor/air-raptor/hostname)"
  [ -n "$ONION_HOST" ] || die "no onion hostname"

  local keys; keys="$(mktemp -d)"; emit_keys "$keys"
  install_electrum "$keys"; install_monero "$keys"

  mysql -e "CREATE DATABASE IF NOT EXISTS air_raptor CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci; CREATE USER IF NOT EXISTS 'air_raptor'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}'; ALTER USER 'air_raptor'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}'; GRANT ALL ON air_raptor.* TO 'air_raptor'@'127.0.0.1'; FLUSH PRIVILEGES;"
  render_misc
  systemctl restart redis-server mariadb

  rm -rf "$APP_DIR"; mkdir -p "$APP_DIR"
  cp -a "$SRC_DIR"/. "$APP_DIR"/
  render_env "$SRC_DIR"
  rm -f "${APP_DIR}/.env.production.example.bak"
  chown -R airapp:airapp "$APP_DIR"
  chmod 640 "$APP_DIR/.env"
  (cd "$APP_DIR" && runuser -u airapp -- env https_proxy=http://127.0.0.1:9053 HTTPS_PROXY=http://127.0.0.1:9053 COMPOSER_HOME=/var/lib/air-raptor/composer composer install --no-dev --optimize-autoloader --no-interaction)
  (cd "$APP_DIR" && runuser -u airapp -- php artisan key:generate --force && \
    runuser -u airapp -- php artisan migrate --force && \
    runuser -u airapp -- php artisan db:seed --class=RoleSeeder --force && \
    runuser -u airapp -- php artisan db:seed --class=CategorySeeder --force && \
    runuser -u airapp -- php artisan db:seed --class=DefaultAdminSeeder --force && \
    runuser -u airapp -- php artisan db:seed --class=AdminUserSeeder --force && \
    runuser -u airapp -- php artisan storage:link || true)
  setfacl -R -m g:www-data:rX "$APP_DIR/public" "$APP_DIR/storage/app/public" 2>/dev/null || true
  setfacl -dR -m g:www-data:rX "$APP_DIR/storage/app/public" 2>/dev/null || true
  (cd "$APP_DIR" && runuser -u airapp -- php artisan preflight && \
    runuser -u airapp -- php artisan config:cache && runuser -u airapp -- php artisan route:cache && runuser -u airapp -- php artisan view:cache)

  create_wallets
  rm -f /etc/nginx/sites-enabled/default
  nginx -t
  render_systemd
  render_nft
  nft -c -f /etc/nftables.conf
  sysctl --system >/dev/null
  head -c 48 /dev/urandom | base64 >/root/.air-backup-pass; chmod 600 /root/.air-backup-pass
  systemctl daemon-reload
  systemctl enable --now php8.3-fpm nginx redis-server mariadb electrum monero-wallet-rpc air-queue air-scheduler.timer air-backup.timer unattended-upgrades
  systemctl restart php8.3-fpm nginx
  [ "$USE_VANGUARDS" = 1 ] && systemctl enable --now vanguards || true
  finish_ssh
  nft -f /etc/nftables.conf
  systemctl enable nftables
  summary
}

create_wallets() {
  local btc_pass xmr_pass out
  install -d -o deploybtc -g deploybtc -m 700 /var/lib/deploybtc/electrum /var/lib/deploybtc/electrum/wallets
  install -d -o deployxmr -g deployxmr -m 700 /var/lib/deployxmr /var/lib/deployxmr/wallets
  local e=(runuser -u deploybtc -- /opt/electrum/venv/bin/python /opt/electrum/run_electrum)
  [ -n "$ELECTRUM_NET_FLAG" ] && e+=("$ELECTRUM_NET_FLAG")
  e+=(--dir /var/lib/deploybtc/electrum --offline)
  if [ "$BTC_MODE" = "watchonly" ]; then
    "${e[@]}" restore "$BTC_XPUB" >/dev/null
    : >/etc/air-raptor/electrum.pass
    BTC_SEED_NOTICE="watch-only wallet imported; spending keys never touch this server"
  else
    btc_pass="$(gen 32)"
    printf '%s' "$btc_pass" >/etc/air-raptor/electrum.pass
    chown deploybtc:deploybtc /etc/air-raptor/electrum.pass; chmod 400 /etc/air-raptor/electrum.pass
    out="$("${e[@]}" create --password "$btc_pass")"
    BTC_SEED_NOTICE="$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["seed"])')"
  fi
  xmr_pass="$(gen 32)"
  printf '%s' "$xmr_pass" >/etc/air-raptor/xmr-wallet.pass
  chown deployxmr:deployxmr /etc/air-raptor/xmr-wallet.pass; chmod 400 /etc/air-raptor/xmr-wallet.pass
  out="$(runuser -u deployxmr -- /opt/monero/monero-wallet-cli ${MONERO_NET_FLAG} --offline --generate-new-wallet /var/lib/deployxmr/wallets/air --password-file /etc/air-raptor/xmr-wallet.pass --mnemonic-language English --command exit 2>&1 || true)"
  XMR_SEED_NOTICE="$(printf '%s\n' "$out" | awk '/^NOTE: the following [0-9]+ words/{getline; getline; print; exit}')"
  sed -i "s#__XMR_RPC_USER__:__XMR_RPC_PASSWORD__#${XMR_RPC_USER_V}:${XMR_RPC_PASSWORD_V}#" /etc/air-raptor/monero-wallet-rpc.conf 2>/dev/null || true
  chown root:deployxmr /etc/air-raptor/monero-wallet-rpc.conf; chmod 640 /etc/air-raptor/monero-wallet-rpc.conf
}

finish_ssh() {
  if [ "$SSH_ONION" = 1 ]; then
    render_torrc
    if [ -n "$SSH_CLIENT_KEY" ]; then
      install -d -o debian-tor -g debian-tor -m 700 /var/lib/tor/air-raptor-ssh/authorized_clients
      printf 'descriptor:x25519:%s\n' "$SSH_CLIENT_KEY" >/var/lib/tor/air-raptor-ssh/authorized_clients/admin.auth
      chown debian-tor:debian-tor /var/lib/tor/air-raptor-ssh/authorized_clients/admin.auth
    fi
    systemctl restart tor
    for _ in $(seq 1 60); do [ -s /var/lib/tor/air-raptor-ssh/hostname ] && break; sleep 2; done
    SSH_ONION_HOST="$(cat /var/lib/tor/air-raptor-ssh/hostname 2>/dev/null || true)"
  fi
  sshd -t
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
  [ "$CLOSE_PUBLIC_SSH" = 1 ] && { systemctl daemon-reload; systemctl restart ssh.socket 2>/dev/null || true; systemctl restart ssh; }
  return 0
}

summary() {
  cat <<EOF

================ AIR Raptor onion deployment finished ================
Onion address : http://${ONION_HOST}
Admin login   : admin
Admin password: ${ADMIN_PASS}        (shown once; change it at first login, then enable TOTP and PGP)
Backup passphrase file: /root/.air-backup-pass   (copy it off the server, without it backups cannot be opened)
SSH onion     : ${SSH_ONION_HOST:-not enabled}
Network       : ${NETWORK}   (mainnet and real sending stay OFF until you follow the checklist)

BTC wallet notice (write down, shown once): ${BTC_SEED_NOTICE:-n/a}
XMR wallet seed  (write down, shown once): ${XMR_SEED_NOTICE:-n/a}

Leak check    : /usr/local/sbin/air-leakcheck
Nothing above is stored by this script outside the wallets and .env.
EOF
}

main() {
  if [ -n "$RENDER_ONLY" ]; then
    ROOT="$(mkdir -p "$RENDER_ONLY" && cd "$RENDER_ONLY" && pwd)"
    prepare_source
    render_all
    say "configs rendered under $ROOT"
    return 0
  fi
  if [ "$ONLY_SSH" = 1 ]; then only_ssh; return 0; fi
  real_run
}

if [ "${AIR_SOURCE_ONLY:-0}" != "1" ]; then main "$@"; fi
