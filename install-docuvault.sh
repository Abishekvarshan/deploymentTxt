#!/usr/bin/env bash
set -Eeuo pipefail

trap 'echo; echo "INSTALLATION FAILED. Recent backend logs:"; journalctl -u docuvault-backend -n 50 --no-pager 2>/dev/null || true' ERR

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run this installer with sudo."
  exit 1
fi

if ! grep -Eq '^VERSION_ID="(12|13)"$' /etc/os-release; then
  echo "This installer supports Debian 12 or Debian 13."
  exit 1
fi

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

if [ -e "$APP_DIR" ] || [ -e /etc/systemd/system/docuvault-backend.service ]; then
  echo "An existing DocuVault installation was detected."
  echo "Stopping to avoid overwriting existing files or data."
  exit 1
fi

if id "$APP_USER" >/dev/null 2>&1; then
  echo "The docuvault system user already exists."
  echo "Stopping to avoid changing an existing installation."
  exit 1
fi

read -rp "Enter administrator email [admin@gmail.com]: " ADMIN_EMAIL
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@gmail.com}"

if ! printf '%s' "$ADMIN_EMAIL" | grep -Eq '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'; then
  echo "Invalid email address."
  exit 1
fi

DB_PASSWORD="$(openssl rand -hex 24)"
JWT_SECRET="$(openssl rand -hex 48)"
ADMIN_PASSWORD="$(openssl rand -hex 16)"

echo
echo "[1/10] Installing system packages..."

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y \
  curl git ca-certificates openssl nginx mariadb-server \
  python3 build-essential

echo
echo "[2/10] Preparing memory and Node.js..."

AVAILABLE_KB="$(df -Pk / | awk 'NR==2 {print $4}')"

if ! swapon --show | grep -q . && [ "$AVAILABLE_KB" -gt 1200000 ]; then
  echo "Creating 1 GB swap space..."
  if [ ! -f /swapfile ]; then
    fallocate -l 1G /swapfile || \
      dd if=/dev/zero of=/swapfile bs=1M count=1024 status=progress
    chmod 600 /swapfile
    mkswap /swapfile
  fi
  swapon /swapfile
  grep -q '^/swapfile ' /etc/fstab || \
    echo '/swapfile none swap sw 0 0' >> /etc/fstab
else
  echo "Swap already exists or disk space is limited; continuing."
fi

curl -fsSL https://deb.nodesource.com/setup_22.x | bash -
DEBIAN_FRONTEND=noninteractive apt-get install -y nodejs

node --version
npm --version

echo
echo "[3/10] Creating application user and directories..."

useradd --system --create-home --home-dir "$APP_DIR" \
  --shell /usr/sbin/nologin "$APP_USER"

mkdir -p "$FRONTEND_DIR" "$BACKEND_DIR" "$STORAGE_DIR"
chown -R "$APP_USER:$APP_USER" "$APP_DIR" "$STORAGE_DIR"
chmod 750 "$STORAGE_DIR"

echo
echo "[4/10] Configuring MariaDB..."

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

echo
echo "[5/10] Downloading DocuVault source code..."

git clone --depth 1 \
  https://github.com/Abishekvarshan/DocuVault-frontend.git \
  "$FRONTEND_DIR"

git clone --depth 1 \
  https://github.com/Abishekvarshan/DocuVault-backend.git \
  "$BACKEND_DIR"

# Allow the unprivileged application user to install dependencies and build.
chown -R "$APP_USER:$APP_USER" "$FRONTEND_DIR" "$BACKEND_DIR"

echo
echo "[6/10] Applying MariaDB compatibility fix..."

find "$BACKEND_DIR" -type f \
  \( -name '*.js' -o -name '*.sql' \) \
  -exec sed -i 's/utf8mb4_0900_ai_ci/utf8mb4_unicode_ci/g' {} +

# Do not write the generated administrator password into service logs.
python3 - "$BACKEND_DIR/src/db.js" <<'PY'
import pathlib
import sys

p = pathlib.Path(sys.argv[1])
s = p.read_text()
lines = s.splitlines()
changed = False

for i, line in enumerate(lines):
    if 'Seeded admin account:' in line:
        lines[i] = "    console.log(`Seeded admin account: ${email}`);"
        changed = True

if not changed:
    raise SystemExit("Could not locate the administrator seed log line; stopping safely.")

p.write_text("\n".join(lines) + "\n")
PY

echo
echo "[7/10] Installing backend dependencies..."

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

echo
echo "[8/10] Building React frontend..."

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

echo
echo "[9/10] Creating secure environment and backend service..."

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

echo
echo "[10/10] Configuring Nginx and frontend permissions..."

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

# Nginx must be able to traverse /opt and read frontend build files.
chmod 755 /opt
chmod 755 "$APP_DIR"
chown -R "$APP_USER:$APP_USER" "$FRONTEND_DIR"
find "$FRONTEND_DIR" -type d -exec chmod 755 {} \;
find "$FRONTEND_DIR" -type f -exec chmod 644 {} \;

nginx -t

systemctl daemon-reload
systemctl enable --now docuvault-backend
systemctl enable nginx
systemctl restart nginx

echo
echo "Waiting for DocuVault backend..."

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

echo "Testing Nginx API connection..."
curl -fsS http://127.0.0.1/api/health

echo
echo "Testing frontend..."
curl -fsS http://127.0.0.1/ -o /dev/null

# Save all credentials in a root-only file.
cat > /root/docuvault-credentials.txt <<EOF
DOCUVAULT ADMIN LOGIN
=====================
Website: http://$(curl -4 -fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '\r\n' || echo YOUR_LIGHTSAIL_PUBLIC_IP)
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
EOF

chmod 600 /root/docuvault-credentials.txt

PUBLIC_IP="$(curl -4 -fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '\r\n' || true)"

echo
echo
echo "================================================"
echo "       DOCUVAULT INSTALLATION SUCCESSFUL"
echo "================================================"
echo

if [ -n "$PUBLIC_IP" ]; then
  echo "WEBSITE: http://$PUBLIC_IP"
else
  echo "WEBSITE: http://YOUR_LIGHTSAIL_PUBLIC_IP"
fi

echo
echo "ADMIN LOGIN"
echo "Email: $ADMIN_EMAIL"
echo "Password: $ADMIN_PASSWORD"

echo
echo "CREDENTIALS FILE: /root/docuvault-credentials.txt"
echo
echo "BACKEND HEALTH:"
curl -fsS http://127.0.0.1:4000/api/health

echo
echo
echo "NGINX API HEALTH:"
curl -fsS http://127.0.0.1/api/health

echo
echo
echo "FRONTEND:"
curl -s -o /dev/null -w "HTTP %{http_code}\n" http://127.0.0.1/

echo
echo "SERVICES:"
echo "MariaDB: $(systemctl is-active mariadb)"
echo "Backend: $(systemctl is-active docuvault-backend)"
echo "Nginx:   $(systemctl is-active nginx)"

echo
echo "================================================"
echo "Keep your administrator credentials private."
echo "Change your admin password after your first login."
echo "================================================"
