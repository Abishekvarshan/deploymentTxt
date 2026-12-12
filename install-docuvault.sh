
#!/usr/bin/env bash
set -Eeuo pipefail

trap 'echo; echo "INSTALLATION FAILED. Recent backend logs:"; journalctl -u docuvault-backend -n 50 --no-pager 2>/dev/null || true' ERR

# =================================================
# OPERATING SYSTEM CHECK
# =================================================

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run this installer with sudo."
    exit 1
fi

. /etc/os-release

if [ "${ID:-}" != "debian" ] || [[ ! "${VERSION_ID:-}" =~ ^(12|13)(\.|$) ]]; then
    echo "This installer supports Debian 12 and Debian 13 only."
    echo "Detected: ${PRETTY_NAME:-Unknown OS}"
    exit 1
fi

echo "Detected operating system: $PRETTY_NAME"

# =================================================
# CONFIGURATION
# =================================================

APP_USER="docuvault"
APP_DIR="/opt/docuvault"
FRONTEND_DIR="$APP_DIR/frontend"
BACKEND_DIR="$APP_DIR/backend"
STORAGE_DIR="/var/lib/docuvault"

DB_NAME="documents"
DB_USER="admin"

echo
echo "================================================"
echo "          DOCUVAULT AUTOMATIC INSTALLER"
echo "================================================"
echo

# =================================================
# EXISTING INSTALLATION CHECK
# =================================================

if [ -e "$APP_DIR" ] || [ -e /etc/systemd/system/docuvault-backend.service ]; then
    echo "An existing DocuVault installation was detected."
    echo "Stopping to avoid overwriting existing files or data."
    exit 1
fi

if id "$APP_USER" >/dev/null 2>&1; then
    echo "The docuvault system user already exists."
    exit 1
fi

# =================================================
# ADMINISTRATOR CONFIGURATION
# =================================================

echo "ADMINISTRATOR CONFIGURATION"
echo "---------------------------"

read -rp "Enter administrator email [admin@gmail.com]: " ADMIN_EMAIL
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@gmail.com}"

if ! printf '%s' "$ADMIN_EMAIL" | grep -Eq '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'; then
    echo "Invalid email address."
    exit 1
fi

# =================================================
# DOMAIN CONFIGURATION
# =================================================

echo
echo "DOMAIN CONFIGURATION"
echo "--------------------"
echo
echo "Do you already have a domain name?"
echo "1. Yes - I have a domain."
echo "2. No  - I will purchase a domain later."
echo

read -rp "Choose (1/2): " DOMAIN_CHOICE

DOMAIN=""

case "$DOMAIN_CHOICE" in
    1)
        read -rp "Enter your domain name (example.com): " DOMAIN

        DOMAIN="${DOMAIN,,}"
        DOMAIN="${DOMAIN%.}"

        if ! [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
            echo "Invalid domain name."
            exit 1
        fi

        echo
        echo "Domain selected: $DOMAIN"
        ;;

    2)
        echo
        echo "No domain selected."
        echo "DocuVault will use your Lightsail public IP."
        ;;

    *)
        echo "Invalid selection."
        exit 1
        ;;
esac

# =================================================
# GENERATE SECURE CREDENTIALS
# =================================================

DB_PASSWORD="$(openssl rand -hex 24)"
JWT_SECRET="$(openssl rand -hex 48)"
ADMIN_PASSWORD="$(openssl rand -hex 16)"

echo
echo "================================================"
echo "Starting DocuVault installation..."
echo "================================================"

# =================================================
# STEP 1: SYSTEM PACKAGES
# =================================================

echo
echo "[1/11] Installing system packages..."

apt-get update

DEBIAN_FRONTEND=noninteractive apt-get install -y \
    curl git ca-certificates openssl nginx mariadb-server \
    python3 build-essential dnsutils

# =================================================
# STEP 2: SWAP AND NODE.JS
# =================================================

echo
echo "[2/11] Preparing memory and Node.js..."

AVAILABLE_KB="$(df -Pk / | awk 'NR==2 {print $4}')"

if ! swapon --show --noheadings | grep -q . && [ "$AVAILABLE_KB" -gt 1200000 ]; then

    echo "Creating 1 GB swap space..."

    if [ ! -f /swapfile ]; then
        fallocate -l 1G /swapfile || {
            rm -f /swapfile
            dd if=/dev/zero of=/swapfile bs=1M count=1024 status=progress
        }

        chmod 600 /swapfile
        mkswap /swapfile
    fi

    swapon /swapfile

    grep -q '^/swapfile ' /etc/fstab || \
        echo '/swapfile none swap sw 0 0' >> /etc/fstab

else
    echo "Swap already exists or disk space is limited; continuing."
fi

echo "Installing Node.js 22..."

curl -fsSL https://deb.nodesource.com/setup_22.x | bash -

DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs

node --version
npm --version

# =================================================
# STEP 3: APPLICATION USER
# =================================================

echo
echo "[3/11] Creating application user and directories..."

useradd --system --create-home --home-dir "$APP_DIR" \
    --shell /usr/sbin/nologin "$APP_USER"

mkdir -p "$FRONTEND_DIR" "$BACKEND_DIR" "$STORAGE_DIR"

chown -R "$APP_USER:$APP_USER" "$APP_DIR" "$STORAGE_DIR"

chmod 750 "$STORAGE_DIR"

# =================================================
# STEP 4: MARIADB
# =================================================

echo
echo "[4/11] Configuring MariaDB..."

systemctl enable --now mariadb

cat > /etc/mysql/mariadb.conf.d/99-docuvault.cnf <<'MARIADB'
[mysqld]
innodb_buffer_pool_size=64M
max_connections=30
performance_schema=OFF
MARIADB

systemctl restart mariadb

mariadb -u root <<SQL
CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\`
    CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS '${DB_USER}'@'127.0.0.1'
    IDENTIFIED BY '${DB_PASSWORD}';

ALTER USER '${DB_USER}'@'127.0.0.1'
    IDENTIFIED BY '${DB_PASSWORD}';

GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.*
    TO '${DB_USER}'@'127.0.0.1';

FLUSH PRIVILEGES;
SQL

# =================================================
# STEP 5: DOWNLOAD SOURCE CODE
# =================================================

echo
echo "[5/11] Downloading DocuVault source code..."

git clone --depth 1 \
    https://github.com/Abishekvarshan/DocuVault-frontend.git \
    "$FRONTEND_DIR"

git clone --depth 1 \
    https://github.com/Abishekvarshan/DocuVault-backend.git \
    "$BACKEND_DIR"

# Give the application user ownership of both repositories.
chown -R "$APP_USER:$APP_USER" "$FRONTEND_DIR" "$BACKEND_DIR"

# =================================================
# STEP 6: DATABASE COMPATIBILITY
# =================================================

echo
echo "[6/11] Applying MariaDB compatibility fix..."

find "$BACKEND_DIR" -type f \
    \( -name '*.js' -o -name '*.sql' \) \
    -exec sed -i 's/utf8mb4_0900_ai_ci/utf8mb4_unicode_ci/g' {} +

python3 - "$BACKEND_DIR/src/db.js" <<'PY'
import pathlib
import sys

p = pathlib.Path(sys.argv[1])

if not p.exists():
    raise SystemExit("Backend database file src/db.js was not found.")

s = p.read_text()
lines = s.splitlines()
changed = False

for i, line in enumerate(lines):
    if 'Seeded admin account:' in line:
        lines[i] = "    console.log(`Seeded admin account: ${email}`);"
        changed = True

if not changed:
    raise SystemExit(
        "Could not locate the administrator seed log line; stopping safely."
    )

p.write_text("\n".join(lines) + "\n")
PY

chown -R "$APP_USER:$APP_USER" "$BACKEND_DIR"

# =================================================
# STEP 7: BACKEND DEPENDENCIES
# =================================================

echo
echo "[7/11] Installing backend dependencies..."

cd "$BACKEND_DIR"

if [ -f package-lock.json ]; then

    runuser -u "$APP_USER" -- env \
        NODE_OPTIONS="--max-old-space-size=256" \
        npm ci --omit=dev --no-audit --no-fund

else

    runuser -u "$APP_USER" -- env \
        NODE_OPTIONS="--max-old-space-size=256" \
        npm install --omit=dev --no-audit --no-fund

fi

# =================================================
# STEP 8: FRONTEND BUILD
# =================================================

echo
echo "[8/11] Building React frontend..."

cd "$FRONTEND_DIR"

if [ -f package-lock.json ]; then

    runuser -u "$APP_USER" -- env \
        NODE_OPTIONS="--max-old-space-size=384" \
        npm ci --no-audit --no-fund

else

    runuser -u "$APP_USER" -- env \
        NODE_OPTIONS="--max-old-space-size=384" \
        npm install --no-audit --no-fund

fi

runuser -u "$APP_USER" -- env \
    NODE_OPTIONS="--max-old-space-size=384" \
    npm run build

if [ ! -f "$FRONTEND_DIR/dist/index.html" ]; then
    echo "Frontend build failed: dist/index.html is missing."
    exit 1
fi

# =================================================
# STEP 9: BACKEND ENVIRONMENT AND SERVICE
# =================================================

echo
echo "[9/11] Creating backend environment and service..."

cat > "$BACKEND_DIR/.env" <<EOF
NODE_ENV=production
PORT=4000
FRONTEND_URL=
DB_HOST=127.0.0.1
DB_PORT=3306
DB_USER=$DB_USER
DB_PASSWORD=$DB_PASSWORD
DB_NAME=$DB_NAME
JWT_SECRET=$JWT_SECRET
ADMIN_EMAIL=$ADMIN_EMAIL
ADMIN_PASSWORD=$ADMIN_PASSWORD
MAX_UPLOAD_MB=60
STORAGE_DIR=$STORAGE_DIR
EOF

chown root:root "$BACKEND_DIR/.env"
chmod 600 "$BACKEND_DIR/.env"

cat > /etc/systemd/system/docuvault-backend.service <<EOF
[Unit]
Description=DocuVault Backend API
After=network.target mariadb.service
Requires=mariadb.service

[Service]
Type=simple
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$BACKEND_DIR
EnvironmentFile=$BACKEND_DIR/.env
Environment=NODE_ENV=production
ExecStart=/usr/bin/node src/index.js
Restart=always
RestartSec=5
UMask=0027

[Install]
WantedBy=multi-user.target
EOF

# =================================================
# STEP 10: NGINX
# =================================================

echo
echo "[10/11] Configuring Nginx..."

cat > /etc/nginx/sites-available/docuvault <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;

    server_name _;
    client_max_body_size 65m;

    location /api/ {
        proxy_pass http://127.0.0.1:4000;
        proxy_http_version 1.1;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        proxy_read_timeout 120s;
        proxy_send_timeout 120s;
    }

    location / {
        root /opt/docuvault/frontend/dist;
        index index.html;
        try_files $uri $uri/ /index.html;
    }
}
NGINX

ln -sfn /etc/nginx/sites-available/docuvault \
    /etc/nginx/sites-enabled/docuvault

rm -f /etc/nginx/sites-enabled/default

chmod 755 /opt
chmod 755 "$APP_DIR"

chown -R "$APP_USER:$APP_USER" "$FRONTEND_DIR"

find "$FRONTEND_DIR" -type d -exec chmod 755 {} \;
find "$FRONTEND_DIR" -type f -exec chmod 644 {} \;

nginx -t

# =================================================
# STEP 11: DOMAIN SETUP UTILITY
# =================================================

echo
echo "[11/11] Creating automatic domain setup utility..."

cat > /opt/docuvault/setup-domain.sh <<'DOMAIN_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run this command with sudo."
    exit 1
fi

DOMAIN="${1:-}"
DOMAIN="${DOMAIN,,}"
DOMAIN="${DOMAIN%.}"

if ! [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
    echo "Usage: sudo /opt/docuvault/setup-domain.sh example.com"
    exit 1
fi

ENV_FILE="/opt/docuvault/backend/.env"
NGINX_FILE="/etc/nginx/sites-available/docuvault"

if [ ! -f "$ENV_FILE" ] || [ ! -f "$NGINX_FILE" ]; then
    echo "DocuVault installation not found."
    exit 1
fi

PUBLIC_IP="$(curl -4 -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '\r\n')"

if [ -z "$PUBLIC_IP" ]; then
    echo "Could not determine the server public IPv4 address."
    exit 1
fi

echo
echo "Checking DNS configuration..."

if ! getent ahostsv4 "$DOMAIN" | awk '{print $1}' | grep -Fxq "$PUBLIC_IP"; then
    echo
    echo "DNS is not pointing to this Lightsail server yet."
    echo "Domain: $DOMAIN"
    echo "Required A record IP: $PUBLIC_IP"
    echo
    echo "Configure your domain DNS and try again."
    exit 1
fi

echo "DNS verification successful."

EMAIL="$(sed -n 's/^ADMIN_EMAIL=//p' "$ENV_FILE" | head -n 1)"

if [ -z "$EMAIL" ]; then
    echo "Administrator email not found."
    exit 1
fi

echo "Installing Certbot..."

apt-get update

DEBIAN_FRONTEND=noninteractive apt-get install -y \
    certbot python3-certbot-nginx

BACKUP_FILE="${NGINX_FILE}.backup"

cp "$NGINX_FILE" "$BACKUP_FILE"

# Configure Nginx for the domain.
python3 - "$NGINX_FILE" "$DOMAIN" <<'PY'
import pathlib
import re
import sys

p = pathlib.Path(sys.argv[1])
domain = sys.argv[2]
s = p.read_text()

s, count = re.subn(
    r'(?m)^\s*server_name\s+[^;]+;',
    f'    server_name {domain};',
    s,
    count=1
)

if count != 1:
    raise SystemExit("Could not locate the Nginx server_name directive.")

p.write_text(s)
PY

if ! nginx -t; then
    cp "$BACKUP_FILE" "$NGINX_FILE"
    exit 1
fi

systemctl reload nginx

echo
echo "Requesting free Let's Encrypt certificate..."

if ! certbot --nginx \
    -d "$DOMAIN" \
    --non-interactive \
    --agree-tos \
    --email "$EMAIL" \
    --redirect; then

    echo "Certificate installation failed."
    echo "Restoring the previous Nginx configuration."

    cp "$BACKUP_FILE" "$NGINX_FILE"
    nginx -t
    systemctl reload nginx

    echo "Check DNS, Lightsail firewall ports 80/443 and Certbot logs."
    exit 1
fi

# Update backend URL after SSL succeeds.
if grep -q '^FRONTEND_URL=' "$ENV_FILE"; then
    sed -i "s|^FRONTEND_URL=.*|FRONTEND_URL=https://$DOMAIN|" "$ENV_FILE"
else
    echo "FRONTEND_URL=https://$DOMAIN" >> "$ENV_FILE"
fi

systemctl enable --now certbot.timer
systemctl restart docuvault-backend

echo
echo "Testing backend..."

BACKEND_OK=0

for i in $(seq 1 30); do
    if curl -fsS http://127.0.0.1:4000/api/health >/dev/null; then
        BACKEND_OK=1
        break
    fi
    sleep 2
done

if [ "$BACKEND_OK" -ne 1 ]; then
    echo "Backend health check failed."
    journalctl -u docuvault-backend -n 50 --no-pager
    exit 1
fi

curl -fsS "https://$DOMAIN/api/health"

echo
echo
echo "=============================================="
echo "      DOCUVAULT HTTPS CONFIGURATION DONE"
echo "=============================================="
echo
echo "Website: https://$DOMAIN"
echo
echo "Test certificate renewal with:"
echo "sudo certbot renew --dry-run"
DOMAIN_SCRIPT

chmod 750 /opt/docuvault/setup-domain.sh
chown root:root /opt/docuvault/setup-domain.sh

# =================================================
# START SERVICES
# =================================================

echo
echo "Starting DocuVault services..."

systemctl daemon-reload

systemctl enable --now docuvault-backend
systemctl enable --now nginx

systemctl restart nginx

# =================================================
# BACKEND HEALTH CHECK
# =================================================

echo
echo "Waiting for backend..."

BACKEND_OK=0

for i in $(seq 1 45); do
    if curl -fsS http://127.0.0.1:4000/api/health >/dev/null; then
        BACKEND_OK=1
        break
    fi

    sleep 2
done

if [ "$BACKEND_OK" -ne 1 ]; then
    echo "Backend did not become healthy."
    journalctl -u docuvault-backend -n 100 --no-pager
    exit 1
fi

# =================================================
# NGINX API CHECK
# =================================================

echo
echo "Testing Nginx API..."

curl -fsS http://127.0.0.1/api/health

# =================================================
# FRONTEND CHECK
# =================================================

echo
echo "Testing frontend..."

curl -fsS http://127.0.0.1/ -o /dev/null

# =================================================
# PUBLIC IP
# =================================================

PUBLIC_IP="$(curl -4 -fsS --max-time 10 \
    https://checkip.amazonaws.com 2>/dev/null | tr -d '\r\n' || true)"

WEBSITE_URL="http://YOUR_LIGHTSAIL_PUBLIC_IP"

if [ -n "$PUBLIC_IP" ]; then
    WEBSITE_URL="http://$PUBLIC_IP"
fi

# =================================================
# DOMAIN CONFIGURATION
# =================================================

echo
echo "================================================"
echo "        DOMAIN CONFIGURATION"
echo "================================================"

if [ -n "$DOMAIN" ]; then

    echo
    echo "Configuring $DOMAIN..."

    if /opt/docuvault/setup-domain.sh "$DOMAIN"; then
        WEBSITE_URL="https://$DOMAIN"
    else
        echo
        echo "Domain setup could not complete yet."
        echo "DocuVault installation itself was successful."
        echo
        echo "Check your DNS and run this command later:"
        echo "sudo /opt/docuvault/setup-domain.sh $DOMAIN"
    fi

else

    echo
    echo "No domain configured."
    echo "Your website is available using your public IP."
    echo
    echo "After purchasing a domain, configure its DNS A record."
    echo
    echo "Then run:"
    echo "sudo /opt/docuvault/setup-domain.sh YOURDOMAIN.com"

fi

# =================================================
# SAVE CREDENTIALS
# =================================================

cat > /root/docuvault-credentials.txt <<EOF
DOCUVAULT ADMIN LOGIN
=====================
Website: $WEBSITE_URL
Admin email: $ADMIN_EMAIL
Admin password: $ADMIN_PASSWORD

DATABASE
========
Database: $DB_NAME
Database user: $DB_USER
Database password: $DB_PASSWORD
Database host: 127.0.0.1
Database port: 3306

JWT secret: $JWT_SECRET

DOMAIN SETUP
============
Later domain setup script:
/opt/docuvault/setup-domain.sh
EOF

chmod 600 /root/docuvault-credentials.txt

# =================================================
# INSTALLATION COMPLETE
# =================================================

echo
echo
echo "================================================"
echo "       DOCUVAULT INSTALLATION SUCCESSFUL"
echo "================================================"
echo
echo "WEBSITE: $WEBSITE_URL"
echo
echo "ADMIN LOGIN"
echo "Email: $ADMIN_EMAIL"
echo "Password: $ADMIN_PASSWORD"
echo
echo "CREDENTIALS FILE: /root/docuvault-credentials.txt"
echo
echo "SERVICES"
echo "MariaDB: $(systemctl is-active mariadb)"
echo "Backend: $(systemctl is-active docuvault-backend)"
echo "Nginx:   $(systemctl is-active nginx)"
echo
echo "DOMAIN SETUP SCRIPT:"
echo "/opt/docuvault/setup-domain.sh"
echo
echo "================================================"
echo "Keep your administrator credentials private."
echo "Change your admin password after first login."
echo "================================================"
