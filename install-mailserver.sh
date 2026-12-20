#!/usr/bin/env bash
# =============================================================================
#  install-mailserver.sh
#  Install BERSIH mail server di Debian 12 (Bookworm):
#    Apache2 + BIND9 (DNS) + MariaDB + Postfix + Dovecot (IMAP) + Roundcube
#  Mengikuti langkah artikel:
#    https://kevinkonst1.blogspot.com/2025/08/mail-server-dan-cara-konfigurasinya.html
#
#  Cara pakai (sebagai root):
#      bash install-mailserver.sh          # domain akan DITANYA, lalu minta konfirmasi
#      bash install-mailserver.sh -y       # domain tetap ditanya, konfirmasi dilewati
#
#  Tanpa pertanyaan (otomatis), isi lewat variabel lingkungan:
#      DOMAIN=sekolah.sch.id MAIL_USERS="budi siti" bash install-mailserver.sh -y
#
#  Log lengkap : /var/log/mailserver-install.log
#  Kredensial  : /root/mailserver-credentials.txt
# =============================================================================
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
export LC_ALL=C
# 'su' tanpa '-' tidak memuat /usr/sbin di PATH (a2enmod, postconf, useradd, dll)
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

############################ KONFIGURASI ######################################
DOMAIN="${DOMAIN:-}"                     # kosong = ditanya saat script dijalankan (user@DOMAIN, web: mail.DOMAIN)
MAIL_USERS="${MAIL_USERS:-user1 user2}"  # akun email (user Linux) yang dibuat, pisah spasi
USER_PASSWORD="${USER_PASSWORD:-}"       # kosong = password acak per user (ditampilkan di akhir)
SERVER_IP="${SERVER_IP:-}"               # kosong = deteksi otomatis
SETUP_DNS="${SETUP_DNS:-yes}"            # yes/no : pasang BIND9 + zone untuk DOMAIN
DNS_FORWARDERS="${DNS_FORWARDERS:-8.8.8.8 1.1.1.1}"   # DNS upstream agar klien tetap bisa buka internet
MYSQL_ROOT_PASS="${MYSQL_ROOT_PASS:-}"   # isi hanya jika root MariaDB memakai password
RC_DB_NAME="${RC_DB_NAME:-roundcube}"
RC_DB_USER="${RC_DB_USER:-roundcube}"
RC_DB_PASS="${RC_DB_PASS:-}"             # kosong = acak
FORCE_OS="${FORCE_OS:-0}"                # 1 = izinkan selain Debian 12 (tidak disarankan)
ASSUME_YES="${ASSUME_YES:-0}"
###############################################################################

LOG=/var/log/mailserver-install.log
CRED_FILE=/root/mailserver-credentials.txt
FAILS=0

for arg in "$@"; do
  case "$arg" in
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "Argumen tidak dikenal: $arg"; exit 1 ;;
  esac
done

# ---------- helper -----------------------------------------------------------
step() { echo; echo -e "\e[1;34m==> $*\e[0m"; }
log()  { echo -e "\e[32m[OK]\e[0m $*"; }
warn() { echo -e "\e[33m[!]\e[0m $*"; }
die()  { echo -e "\e[31m[ERROR]\e[0m $*" >&2; exit 1; }
trap 'echo -e "\e[31m[ERROR]\e[0m Script berhenti di baris ${LINENO}: ${BASH_COMMAND}\nLihat log: ${LOG}" >&2' ERR

rand() { # rand <panjang<=32>
  local n="${1:-16}" s
  s="$(tr -d '-' </proc/sys/kernel/random/uuid)"
  echo "${s:0:$n}"
}

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"; }

APT_OPTS=(-y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
apt_install() { apt-get install "${APT_OPTS[@]}" "$@"; }

sql_root() { MYSQL_PWD="$MYSQL_ROOT_PASS" mariadb -u root "$@"; }

# ---------- preflight --------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Jalankan sebagai root (sudo -i, lalu bash $0)."

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

# shellcheck disable=SC1091
. /etc/os-release
if [[ "${ID:-}" != "debian" || "${VERSION_ID:-}" != "12" ]]; then
  if [[ "$FORCE_OS" != "1" ]]; then
    die "Script ini untuk Debian 12. Terdeteksi: ${PRETTY_NAME:-tidak diketahui}. (FORCE_OS=1 untuk memaksa)"
  fi
  warn "OS bukan Debian 12, dilanjutkan karena FORCE_OS=1."
fi

if [[ -z "$DOMAIN" ]]; then
  [[ -t 0 ]] || die "DOMAIN belum diisi dan tidak ada terminal interaktif. Jalankan: DOMAIN=namadomain.com bash $0 -y"
  while true; do
    read -r -p "Masukkan nama domain email (contoh: kevin.com): " DOMAIN
    DOMAIN="$(echo "$DOMAIN" | tr 'A-Z' 'a-z' | tr -d '[:space:]')"
    if [[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]]; then break; fi
    warn "Domain tidak valid, coba lagi."
  done
fi

DOMAIN="$(echo "$DOMAIN" | tr 'A-Z' 'a-z')"
[[ "$DOMAIN" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?\.[a-z]{2,}$ ]] || die "DOMAIN tidak valid: '$DOMAIN' (contoh: kevin.com)"
MAILHOST="mail.${DOMAIN}"

for u in $MAIL_USERS; do
  [[ "$u" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || die "Nama user tidak valid: '$u' (huruf kecil/angka/_/-)"
  case "$u" in root|www-data|postfix|dovecot|roundcube|mysql|bind|daemon|mail) die "Nama user '$u' dilarang (dipakai sistem).";; esac
done

if [[ -z "$SERVER_IP" ]]; then
  SERVER_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}' || true)"
  [[ -n "$SERVER_IP" ]] || SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
fi
[[ "$SERVER_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "IP server tidak terdeteksi. Jalankan dengan: SERVER_IP=x.x.x.x bash $0"
IFS=. read -r O1 O2 O3 O4 <<<"$SERVER_IP"
NET="${O1}.${O2}.${O3}"
REV_ZONE="${O3}.${O2}.${O1}.in-addr.arpa"

[[ -n "$RC_DB_PASS" ]] || RC_DB_PASS="$(rand 24)"
DES_KEY="$(rand 24)"

echo "============================================================"
echo "  INSTALL BERSIH MAIL SERVER - Debian 12"
echo "============================================================"
echo "  Domain email   : $DOMAIN  (user@$DOMAIN)"
echo "  Hostname mail  : $MAILHOST"
echo "  IP server      : $SERVER_IP  (jaringan $NET.0/24)"
echo "  Akun email     : $MAIL_USERS"
echo "  Pasang DNS     : $SETUP_DNS"
echo
echo "  AKAN DIHAPUS (purge) jika ada:"
echo "    phpMyAdmin, nginx, lighttpd, exim4, postfix, dovecot, roundcube lama"
echo "  Database 'roundcube' lama dibuang & dibuat ulang (dibackup dulu)."
echo "  TIDAK disentuh: MariaDB & database lain (termasuk milik phpMyAdmin),"
echo "                  Apache2, konfigurasi jaringan, isi mailbox lama."
echo "============================================================"
if [[ "$ASSUME_YES" != "1" ]]; then
  [[ -t 0 ]] || die "Tidak ada terminal interaktif. Gunakan opsi -y."
  read -r -p "Lanjutkan? [y/N] " ans
  [[ "$ans" =~ ^[yY]$ ]] || die "Dibatalkan."
fi

# ---------- 1. update & paket dasar -----------------------------------------
step "1/12 Update APT & paket dasar"
apt-get update
apt_install curl ca-certificates iproute2

# ---------- 2. MariaDB (dipertahankan bila sudah ada) ------------------------
step "2/12 Memastikan MariaDB terpasang & berjalan"
if ! pkg_installed mariadb-server; then
  apt_install mariadb-server mariadb-client
fi
systemctl enable --now mariadb
for _ in $(seq 1 20); do
  sql_root -e 'SELECT 1' >/dev/null 2>&1 && break
  sleep 2
done
sql_root -e 'SELECT 1' >/dev/null 2>&1 || die "Tidak bisa login ke MariaDB sebagai root. Jika root memakai password: MYSQL_ROOT_PASS='passwordnya' bash $0"
log "MariaDB siap."

# ---------- 3. backup --------------------------------------------------------
step "3/12 Backup konfigurasi lama"
BK="/root/mailserver-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$BK"
for d in /etc/postfix /etc/dovecot /etc/roundcube /etc/apache2 /etc/bind /etc/phpmyadmin /etc/exim4; do
  [[ -d "$d" ]] && cp -a "$d" "$BK/" || true
done
if [[ -n "$(sql_root -N -e "SHOW DATABASES LIKE '${RC_DB_NAME}'")" ]]; then
  MYSQL_PWD="$MYSQL_ROOT_PASS" mariadb-dump -u root "$RC_DB_NAME" > "$BK/${RC_DB_NAME}.sql"
  log "Database ${RC_DB_NAME} lama dibackup ke $BK/${RC_DB_NAME}.sql"
fi
log "Backup di: $BK"

# ---------- 4. bersihkan paket lama -----------------------------------------
step "4/12 Menghapus phpMyAdmin & paket mail/web lama"
systemctl stop postfix dovecot nginx lighttpd exim4 2>/dev/null || true
mapfile -t OLD_PKGS < <(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' \
  'phpmyadmin' 'nginx*' 'libnginx-mod-*' 'lighttpd*' 'exim4*' 'postfix*' 'dovecot-*' 'roundcube*' 2>/dev/null \
  | awk '$1=="ii" || $1=="hi" {print $2}' || true)
if ((${#OLD_PKGS[@]})); then
  echo "Dihapus: ${OLD_PKGS[*]}"
  apt-get purge "${APT_OPTS[@]}" "${OLD_PKGS[@]}"
fi
rm -f /etc/apache2/conf-enabled/phpmyadmin.conf /etc/apache2/conf-available/phpmyadmin.conf
apt-get autoremove --purge -y
log "Pembersihan selesai."

if ss -ltnH 'sport = :25' | grep -q .; then
  warn "Port 25 masih dipakai proses lain:"; ss -ltnp 'sport = :25' || true
fi

# ---------- 5. Apache2 -------------------------------------------------------
step "5/12 Apache2 + PHP"
apt_install apache2 libapache2-mod-php php-mysql
a2enmod rewrite >/dev/null
echo "ServerName ${MAILHOST}" > /etc/apache2/conf-available/servername.conf
a2enconf servername >/dev/null

cat > /etc/apache2/sites-available/mail.conf <<EOF
<VirtualHost *:80>
    ServerName ${MAILHOST}
    ServerAdmin webmaster@${DOMAIN}
    DocumentRoot /var/www/html
    RedirectMatch ^/\$ /roundcube/
    ErrorLog \${APACHE_LOG_DIR}/mail-error.log
    CustomLog \${APACHE_LOG_DIR}/mail-access.log combined
</VirtualHost>
EOF
a2dissite 000-default.conf >/dev/null 2>&1 || true
a2ensite mail.conf >/dev/null
apache2ctl configtest
systemctl enable apache2
systemctl restart apache2
log "Apache2 aktif dengan vhost ${MAILHOST}."

grep -qE "[[:space:]]${MAILHOST}([[:space:]]|\$)" /etc/hosts || echo "${SERVER_IP} ${MAILHOST} mail" >> /etc/hosts

# ---------- 6. DNS (BIND9) ---------------------------------------------------
step "6/12 DNS Server (BIND9)"
if [[ "$SETUP_DNS" == "yes" ]]; then
  if ss -lntuH 'sport = :53' | grep -q . && ! pgrep -x named >/dev/null; then
    warn "Port 53 dipakai layanan lain -> pemasangan DNS dilewati (SETUP_DNS=no)."
    SETUP_DNS=no
  fi
fi
if [[ "$SETUP_DNS" == "yes" ]]; then
  apt_install bind9 bind9-utils dnsutils
  SERIAL="$(date +%Y%m%d)01"

  # Opsi BIND: bisa dipakai sebagai DNS tunggal klien (domain lokal + internet via forwarders)
  FWD=""
  for f in ${DNS_FORWARDERS//[;,]/ }; do
    [[ "$f" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "DNS forwarder bukan IPv4: '$f'"
    FWD+="        ${f};"$'\n'
  done
  [[ -n "$FWD" ]] || die "DNS_FORWARDERS kosong"
  [[ -e /etc/bind/named.conf.options.orig ]] || cp -a /etc/bind/named.conf.options /etc/bind/named.conf.options.orig
  cat > /etc/bind/named.conf.options <<EOF
options {
    directory "/var/cache/bind";
    listen-on { any; };
    listen-on-v6 { none; };
    allow-query { any; };
    recursion yes;
    allow-recursion { localhost; localnets; };
    forwarders {
${FWD}    };
    forward first;
    dnssec-validation no;
};
EOF
  cat > "/etc/bind/db.${DOMAIN}" <<EOF
\$TTL    604800
@       IN      SOA     ns.${DOMAIN}. root.${DOMAIN}. (
                        ${SERIAL}   ; Serial
                        604800      ; Refresh
                        86400       ; Retry
                        2419200     ; Expire
                        604800 )    ; Negative Cache TTL
;
@       IN      NS      ns.${DOMAIN}.
@       IN      A       ${SERVER_IP}
@       IN      MX  10  ${MAILHOST}.
ns      IN      A       ${SERVER_IP}
mail    IN      A       ${SERVER_IP}
EOF
  cat > "/etc/bind/db.${O1}.${O2}.${O3}" <<EOF
\$TTL    604800
@       IN      SOA     ns.${DOMAIN}. root.${DOMAIN}. (
                        ${SERIAL}   ; Serial
                        604800      ; Refresh
                        86400       ; Retry
                        2419200     ; Expire
                        604800 )    ; Negative Cache TTL
;
@       IN      NS      ns.${DOMAIN}.
${O4}      IN      PTR     ${MAILHOST}.
EOF
  if ! grep -q "zone \"${DOMAIN}\"" /etc/bind/named.conf.local; then
    cat >> /etc/bind/named.conf.local <<EOF

zone "${DOMAIN}" {
    type master;
    file "/etc/bind/db.${DOMAIN}";
};

zone "${REV_ZONE}" {
    type master;
    file "/etc/bind/db.${O1}.${O2}.${O3}";
};
EOF
  fi
  named-checkzone "${DOMAIN}" "/etc/bind/db.${DOMAIN}"
  named-checkzone "${REV_ZONE}" "/etc/bind/db.${O1}.${O2}.${O3}"
  named-checkconf
  systemctl enable named
  systemctl restart named
  log "DNS aktif: ${MAILHOST} -> ${SERVER_IP}"
else
  warn "DNS dilewati. Pastikan ${MAILHOST} -> ${SERVER_IP} bisa di-resolve dari klien (DNS lain / file hosts)."
fi

# ---------- 7. Postfix -------------------------------------------------------
step "7/12 Postfix (SMTP)"
echo "postfix postfix/main_mailer_type select Internet Site" | debconf-set-selections
echo "postfix postfix/mailname string ${DOMAIN}" | debconf-set-selections
apt_install postfix
echo "${DOMAIN}" > /etc/mailname

postconf -e "myhostname = ${MAILHOST}"
postconf -e "myorigin = /etc/mailname"
postconf -e "mydestination = ${MAILHOST}, ${DOMAIN}, localhost.${DOMAIN}, localhost"
# PENTING: mynetworks TIDAK diisi 0.0.0.0/0 (itu open relay -> server jadi sumber spam)
postconf -e "mynetworks = 127.0.0.0/8 ${NET}.0/24"
postconf -e "inet_interfaces = all"
postconf -e "inet_protocols = ipv4"
postconf -e "home_mailbox = Maildir/"
postconf -e "mailbox_size_limit = 0"
postconf -e "recipient_delimiter = +"
postconf -e "mailbox_command ="
newaliases || true
postfix check
systemctl enable postfix
systemctl restart postfix
log "Postfix terkonfigurasi (Maildir, domain ${DOMAIN})."

# ---------- 8. Dovecot -------------------------------------------------------
step "8/12 Dovecot (IMAP)"
apt_install dovecot-imapd
cat > /etc/dovecot/conf.d/99-mailserver.conf <<'EOF'
# Dari install-mailserver.sh : pakai format Maildir (bukan mbox)
mail_location = maildir:~/Maildir
EOF
doveconf -n >/dev/null
[[ -d /etc/skel/Maildir ]] || maildirmake.dovecot /etc/skel/Maildir
systemctl enable dovecot
systemctl restart dovecot
log "Dovecot aktif (maildir:~/Maildir)."

# ---------- 9. Roundcube -----------------------------------------------------
step "9/12 Roundcube (webmail)"
for ns in roundcube roundcube-core; do
  {
    echo "roundcube-core ${ns}/dbconfig-install boolean false"
    echo "roundcube-core ${ns}/dbconfig-upgrade boolean false"
    echo "roundcube-core ${ns}/dbconfig-reinstall boolean false"
  } | debconf-set-selections 2>/dev/null || true
done
apt_install roundcube roundcube-core roundcube-mysql

# lighttpd bukan bagian dari setup ini
if pkg_installed lighttpd; then apt-get purge -y lighttpd; fi

# cari folder web Roundcube yang sebenarnya (berisi index.php)
RC_ROOT=""
for d in /var/lib/roundcube/public_html /usr/share/roundcube /var/lib/roundcube; do
  if [[ -f "$d/index.php" ]]; then RC_ROOT="$d"; break; fi
done
if [[ -z "$RC_ROOT" ]]; then
  idx="$(dpkg -L roundcube-core 2>/dev/null | grep -m1 '/index\.php$' || true)"
  [[ -n "$idx" ]] && RC_ROOT="$(dirname "$idx")"
fi
[[ -n "$RC_ROOT" ]] || die "Folder web Roundcube (index.php) tidak ditemukan. Cek: dpkg -L roundcube-core | grep index.php"
log "Folder web Roundcube: $RC_ROOT"

# pakai alias buatan sendiri; konfigurasi bawaan paket dimatikan agar tidak bentrok
a2disconf roundcube >/dev/null 2>&1 || true
cat > /etc/apache2/conf-available/roundcube-mail.conf <<EOF
Alias /roundcube ${RC_ROOT}
<Directory ${RC_ROOT}>
    Options +FollowSymLinks
    DirectoryIndex index.php
    AllowOverride All
    Require all granted
</Directory>
EOF
a2enconf roundcube-mail >/dev/null
apache2ctl configtest
systemctl reload apache2
log "Roundcube terpasang."

# ---------- 10. Database Roundcube ------------------------------------------
step "10/12 Database Roundcube"
sql_root <<SQL
DROP DATABASE IF EXISTS \`${RC_DB_NAME}\`;
CREATE DATABASE \`${RC_DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '${RC_DB_USER}'@'localhost' IDENTIFIED BY '${RC_DB_PASS}';
ALTER USER '${RC_DB_USER}'@'localhost' IDENTIFIED BY '${RC_DB_PASS}';
GRANT ALL PRIVILEGES ON \`${RC_DB_NAME}\`.* TO '${RC_DB_USER}'@'localhost';
FLUSH PRIVILEGES;
SQL

SCHEMA=""
for f in /usr/share/roundcube/SQL/mysql.initial.sql /usr/share/dbconfig-common/data/roundcube/install/mysql; do
  [[ -f "$f" ]] && { SCHEMA="$f"; break; }
done
[[ -n "$SCHEMA" ]] || die "File skema database Roundcube tidak ditemukan."
MYSQL_PWD="$RC_DB_PASS" mariadb -u "$RC_DB_USER" "$RC_DB_NAME" < "$SCHEMA"
TABLES="$(MYSQL_PWD="$RC_DB_PASS" mariadb -u "$RC_DB_USER" -N -e "SHOW TABLES" "$RC_DB_NAME" | wc -l)"
[[ "$TABLES" -gt 5 ]] || die "Skema Roundcube gagal diimpor (tabel: $TABLES)."
log "Database ${RC_DB_NAME} siap (${TABLES} tabel)."

# file koneksi DB gaya Debian (untuk kompatibilitas)
for f in /etc/roundcube/debian-db.php /etc/roundcube/debian-db-roundcube.php; do
  cat > "$f" <<EOF
<?php
\$dbuser='${RC_DB_USER}';
\$dbpass='${RC_DB_PASS}';
\$basepath='';
\$dbname='${RC_DB_NAME}';
\$dbserver='localhost';
\$dbport='';
\$dbtype='mysql';
EOF
  chown root:www-data "$f"; chmod 640 "$f"
done

RC_CONF=/etc/roundcube/config.inc.php
[[ -f "$RC_CONF" ]] || die "$RC_CONF tidak ditemukan."
sed -i '/^[[:space:]]*?>[[:space:]]*$/d' "$RC_CONF"
cat >> "$RC_CONF" <<EOF

// ---- ditambahkan oleh install-mailserver.sh ----
\$config['db_dsnw'] = 'mysql://${RC_DB_USER}:${RC_DB_PASS}@localhost/${RC_DB_NAME}';
\$config['imap_host'] = '127.0.0.1:143';
\$config['default_host'] = '127.0.0.1:143';
\$config['smtp_host'] = '127.0.0.1:25';
\$config['smtp_server'] = '127.0.0.1:25';
\$config['smtp_user'] = '';
\$config['smtp_pass'] = '';
\$config['mail_domain'] = '${DOMAIN}';
\$config['username_domain'] = '';
\$config['des_key'] = '${DES_KEY}';
\$config['product_name'] = 'Webmail ${DOMAIN}';
\$config['imap_conn_options'] = array('ssl' => array('verify_peer' => false, 'verify_peer_name' => false, 'allow_self_signed' => true));
\$config['smtp_conn_options'] = array('ssl' => array('verify_peer' => false, 'verify_peer_name' => false, 'allow_self_signed' => true));
EOF
chown root:www-data "$RC_CONF"; chmod 640 "$RC_CONF"
log "Konfigurasi Roundcube diterapkan (IMAP 127.0.0.1:143, SMTP 127.0.0.1:25, tanpa auth SMTP)."

# ---------- 11. Akun email ---------------------------------------------------
step "11/12 Membuat akun email"
: > "$CRED_FILE"; chmod 600 "$CRED_FILE"
declare -A UPASS=()
for u in $MAIL_USERS; do
  if id "$u" >/dev/null 2>&1; then
    warn "User '$u' sudah ada -> dilewati (password tidak diubah)."
    echo "${u}@${DOMAIN}  (user sudah ada, password tidak diubah)" >> "$CRED_FILE"
    continue
  fi
  pw="${USER_PASSWORD:-$(rand 14)}"
  useradd -m -s /usr/sbin/nologin "$u"
  echo "${u}:${pw}" | chpasswd
  UPASS["$u"]="$pw"
  echo "${u}@${DOMAIN}  login=${u}  password=${pw}" >> "$CRED_FILE"
  log "Akun ${u}@${DOMAIN} dibuat."
done

# ---------- 12. Restart & pengujian -----------------------------------------
step "12/12 Restart layanan & pengujian"
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow 25/tcp; ufw allow 80/tcp; ufw allow 143/tcp
  [[ "$SETUP_DNS" == "yes" ]] && { ufw allow 53/tcp; ufw allow 53/udp; }
fi
apache2ctl configtest
for s in mariadb apache2 postfix dovecot; do systemctl restart "$s"; done
[[ "$SETUP_DNS" == "yes" ]] && systemctl restart named

check() { # check "deskripsi" perintah...
  local d="$1"; shift
  if "$@" >/dev/null 2>&1; then log "$d"; else warn "GAGAL: $d"; FAILS=$((FAILS+1)); fi
}
for s in mariadb apache2 postfix dovecot; do check "layanan $s aktif" systemctl is-active --quiet "$s"; done
[[ "$SETUP_DNS" == "yes" ]] && check "layanan named (DNS) aktif" systemctl is-active --quiet named
check "port 25 (SMTP) listen"  bash -c "ss -ltnH 'sport = :25'  | grep -q ."
check "port 143 (IMAP) listen" bash -c "ss -ltnH 'sport = :143' | grep -q ."
check "port 80 (HTTP) listen"  bash -c "ss -ltnH 'sport = :80'  | grep -q ."

WEB_OK=0
for _ in $(seq 1 10); do
  if curl -fsS -o /dev/null -H "Host: ${MAILHOST}" "http://127.0.0.1/roundcube/"; then WEB_OK=1; break; fi
  sleep 2
done
if [[ $WEB_OK -eq 1 ]]; then log "Halaman Roundcube merespons (http://${MAILHOST}/roundcube/)"; else warn "GAGAL: Roundcube tidak merespons. Cek /var/log/apache2/error.log"; FAILS=$((FAILS+1)); fi

if [[ "$SETUP_DNS" == "yes" ]]; then
  check "DNS menjawab ${MAILHOST} -> ${SERVER_IP}" \
    bash -c "dig +short +time=3 +tries=1 '${MAILHOST}' @'${SERVER_IP}' | grep -qxF '${SERVER_IP}'"
  check "DNS meneruskan query internet (google.com)" \
    bash -c "dig +short +time=3 +tries=1 google.com @'${SERVER_IP}' | grep -qE '^[0-9]+(\.[0-9]+){3}\$'"
fi

for u in "${!UPASS[@]}"; do
  check "login IMAP ${u} (Dovecot)" doveadm auth test "$u" "${UPASS[$u]}"
done

# tes kirim email lokal ke user pertama
FIRST_USER="${MAIL_USERS%% *}"
HOME_DIR="$(getent passwd "$FIRST_USER" | cut -d: -f6 || true)"
if [[ -n "$HOME_DIR" ]]; then
  BEFORE="$(find "$HOME_DIR/Maildir/new" -type f 2>/dev/null | wc -l)"
  printf 'From: root@%s\nTo: %s@%s\nSubject: Tes mail server\n\nMail server %s berhasil dikonfigurasi.\n' \
    "$DOMAIN" "$FIRST_USER" "$DOMAIN" "$DOMAIN" | /usr/sbin/sendmail -t -f "root@${DOMAIN}"
  DELIVERED=0
  for _ in $(seq 1 15); do
    AFTER="$(find "$HOME_DIR/Maildir/new" -type f 2>/dev/null | wc -l)"
    if [[ "$AFTER" -gt "$BEFORE" ]]; then DELIVERED=1; break; fi
    sleep 1
  done
  if [[ $DELIVERED -eq 1 ]]; then
    log "Tes pengiriman email ke ${FIRST_USER}@${DOMAIN} BERHASIL (masuk Maildir)."
  else
    warn "GAGAL: email tes tidak masuk ke Maildir ${FIRST_USER}. Cek: postqueue -p ; tail /var/log/mail.log"
    FAILS=$((FAILS+1))
  fi
fi

# ---------- ringkasan --------------------------------------------------------
{
  echo
  echo "Webmail     : http://${MAILHOST}/roundcube/   atau   http://${SERVER_IP}/roundcube/"
  echo "Database RC : ${RC_DB_NAME} / user ${RC_DB_USER} / password ${RC_DB_PASS}"
  echo "Backup lama : ${BK}"
} >> "$CRED_FILE"

echo
echo "============================================================"
if [[ $FAILS -eq 0 ]]; then
  echo -e "  \e[1;32mSELESAI - semua pengujian lulus\e[0m"
else
  echo -e "  \e[1;33mSELESAI dengan ${FAILS} peringatan - cek pesan [!] di atas\e[0m"
fi
echo "============================================================"
echo "  Webmail  : http://${MAILHOST}/roundcube/"
echo "             http://${SERVER_IP}/roundcube/"
echo "  Login    : isi username saja (mis. ${FIRST_USER}), bukan alamat lengkap"
echo "  Akun     : lihat ${CRED_FILE}"
echo "  Log      : ${LOG}"
echo
echo "  Agar ${MAILHOST} bisa dibuka dari laptop/klien:"
echo "    - set DNS klien ke ${SERVER_IP}  (jika BIND9 dipasang), atau"
echo "    - tambahkan '${SERVER_IP} ${MAILHOST}' ke file hosts klien."
echo "============================================================"
cat "$CRED_FILE"
exit 0
