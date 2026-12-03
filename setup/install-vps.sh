#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Traccar - Instalador Automático para VPS (Ubuntu / Debian)
# Repositório: https://github.com/douglas14031999/traccar
# ==============================================================================

REPO_URL="${TRACCAR_REPO_URL:-https://github.com/douglas14031999/traccar.git}"
UPSTREAM_URL="https://github.com/traccar/traccar.git"
WEB_FALLBACK_URL="https://github.com/traccar/traccar-web.git"
SRC_DIR="/opt/traccar-src"
APP_DIR="/opt/traccar"
DB_NAME="${TRACCAR_DB_NAME:-traccar}"
DB_USER="${TRACCAR_DB_USER:-traccar}"
DB_PASS="${TRACCAR_DB_PASS:-Traccar@2026_ISJC}"

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
NC='\033[0m'

log()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[AVISO]${NC} $*"; }
err()  { echo -e "${RED}[ERRO]${NC} $*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
  err "Execute este script como root (ex.: sudo bash)."
  exit 1
fi

echo -e "${BLUE}==============================================================${NC}"
echo -e "${BLUE}   Instalador Automático do Traccar + PostgreSQL + SSL/Nginx  ${NC}"
echo -e "${BLUE}==============================================================${NC}"

# ------------------------------------------------------------------------------
# 1. Pergunta sobre Domínio (DNS) e HTTPS
# ------------------------------------------------------------------------------
USE_DOMAIN="n"
DOMAIN=""
SSL_EMAIL=""

if [ -e /dev/tty ]; then
  read -r -p "Você já possui um domínio/subdomínio (DNS) apontado para o IP desta VPS? [s/N]: " USE_DOMAIN < /dev/tty || USE_DOMAIN="n"
  if [[ "$USE_DOMAIN" =~ ^[sSyY]$ ]]; then
    read -r -p "Digite o domínio/subdomínio (ex.: rastreamento.seudominio.com.br): " DOMAIN < /dev/tty || DOMAIN=""
    DOMAIN="$(echo "$DOMAIN" | tr -d '[:space:]')"
    if [ -z "$DOMAIN" ]; then
      warn "Nenhum domínio informado. Prosseguindo com acesso via IP e porta 8082."
      USE_DOMAIN="n"
    else
      read -r -p "Digite um e-mail para o certificado SSL (Let's Encrypt) [opcional]: " SSL_EMAIL < /dev/tty || SSL_EMAIL=""
      SSL_EMAIL="$(echo "$SSL_EMAIL" | tr -d '[:space:]')"
    fi
  fi
else
  warn "Terminal interativo não detectado. Prosseguindo com acesso via IP e porta 8082."
fi

PUBLIC_IP="$(curl -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')"
log "IP detectado da VPS: ${PUBLIC_IP}"

# ------------------------------------------------------------------------------
# 2. Atualização do Sistema e Tratamento de Swap
# ------------------------------------------------------------------------------
export DEBIAN_FRONTEND=noninteractive
log "Atualizando lista de pacotes (tratando possíveis mudanças de PPA)..."
apt-get update --allow-releaseinfo-change -qq || apt-get update -qq

log "Instalando pacotes base (git, curl, unzip, openssl, dnsutils)..."
apt-get install -y -qq git curl unzip ca-certificates gnupg lsb-release dnsutils

TOTAL_RAM_MB=$(free -m | awk '/^Mem:/{print $2}')
HAS_SWAP=$(swapon --show --noheadings | wc -l)
if [ "$TOTAL_RAM_MB" -lt 3500 ] && [ "$HAS_SWAP" -eq 0 ]; then
  log "RAM (${TOTAL_RAM_MB} MB) < 3.5 GB e sem Swap. Criando Swap de 4 GB para o build..."
  fallocate -l 4G /swapfile || dd if=/dev/zero of=/swapfile bs=1M count=4096 status=none
  chmod 600 /swapfile
  mkswap /swapfile >/dev/null
  swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# ------------------------------------------------------------------------------
# 3. Java 21 e Node.js 20+
# ------------------------------------------------------------------------------
JAVA21_HOME="/usr/lib/jvm/java-21-openjdk-amd64"
if [ ! -x "${JAVA21_HOME}/bin/java" ]; then
  log "Instalando OpenJDK 21..."
  apt-get install -y -qq openjdk-21-jdk
fi
export JAVA_HOME="$JAVA21_HOME"
export PATH="$JAVA_HOME/bin:$PATH"
log "Java configurado: $("$JAVA_HOME/bin/java" -version 2>&1 | head -n 1)"

NEED_NODE=0
if ! command -v node >/dev/null 2>&1; then
  NEED_NODE=1
else
  NODE_MAJOR=$(node -v | sed -E 's/^v([0-9]+).*/\1/')
  if [ "${NODE_MAJOR:-0}" -lt 20 ]; then
    NEED_NODE=1
  fi
fi

if [ "$NEED_NODE" -eq 1 ]; then
  log "Instalando Node.js 20 LTS..."
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
  apt-get install -y -qq nodejs
fi
log "Node.js configurado: $(node -v) | npm: $(npm -v)"

# ------------------------------------------------------------------------------
# 4. PostgreSQL
# ------------------------------------------------------------------------------
if ! command -v psql >/dev/null 2>&1; then
  log "Instalando PostgreSQL..."
  apt-get install -y -qq postgresql postgresql-contrib
fi

systemctl enable postgresql >/dev/null 2>&1 || true
systemctl start postgresql

PG_PORT="5432"
if command -v pg_lsclusters >/dev/null 2>&1; then
  DETECTED_PORT=$(pg_lsclusters --no-header | awk '$4 == "online" {print $3; exit}')
  if [ -n "${DETECTED_PORT:-}" ]; then
    PG_PORT="$DETECTED_PORT"
  fi
fi
log "PostgreSQL ativo na porta ${PG_PORT}. Configurando usuário e banco '${DB_NAME}'..."

sudo -u postgres psql -p "$PG_PORT" -tAc "SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}'" | grep -q 1 || \
  sudo -u postgres psql -p "$PG_PORT" -c "CREATE USER ${DB_USER} WITH PASSWORD '${DB_PASS}';"

sudo -u postgres psql -p "$PG_PORT" -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'" | grep -q 1 || \
  sudo -u postgres psql -p "$PG_PORT" -c "CREATE DATABASE ${DB_NAME} OWNER ${DB_USER};"

# ------------------------------------------------------------------------------
# 5. Clonagem do Repositório + Fallback do Submódulo traccar-web
# ------------------------------------------------------------------------------
if [ -d "${SRC_DIR}/.git" ]; then
  log "Repositório já existe em ${SRC_DIR}. Atualizando..."
  cd "$SRC_DIR"
  git pull --ff-only || warn "Não foi possível fazer fast-forward automático em ${SRC_DIR}; mantendo código atual."
else
  log "Clonando ${REPO_URL} para ${SRC_DIR}..."
  git clone "$REPO_URL" "$SRC_DIR"
  cd "$SRC_DIR"
  git remote add upstream "$UPSTREAM_URL" 2>/dev/null || true
fi

log "Inicializando submódulo traccar-web..."
cd "$SRC_DIR"
if ! git submodule update --init --recursive 2>/dev/null; then
  warn "Submódulo traccar-web não encontrado no fork. Clonando diretamente de ${WEB_FALLBACK_URL}..."
  rm -rf "${SRC_DIR}/traccar-web"
  git clone "$WEB_FALLBACK_URL" "${SRC_DIR}/traccar-web"
fi

# ------------------------------------------------------------------------------
# 6. Compilação Backend (Gradle) e Frontend (Vite)
# ------------------------------------------------------------------------------
log "Compilando backend Traccar (Gradle)..."
cd "$SRC_DIR"
chmod +x ./gradlew
./gradlew assemble --no-daemon -Dorg.gradle.jvmargs="-Xmx1536m"

log "Compilando interface web (traccar-web)..."
cd "${SRC_DIR}/traccar-web"
export NODE_OPTIONS="--max-old-space-size=1536"
npm ci --no-audit --no-fund
npm run build

# ------------------------------------------------------------------------------
# 7. Instalação em /opt/traccar + Configuração + Systemd
# ------------------------------------------------------------------------------
log "Instalando arquivos em ${APP_DIR}..."
systemctl stop traccar 2>/dev/null || true
mkdir -p "${APP_DIR}"/{conf,lib,schema,templates/translations,web,data,logs}

cp "${SRC_DIR}/target/tracker-server.jar" "${APP_DIR}/"
rm -rf "${APP_DIR}/lib/"* && cp -f "${SRC_DIR}/target/lib/"* "${APP_DIR}/lib/"
cp -f "${SRC_DIR}/schema/"* "${APP_DIR}/schema/"
cp -rf "${SRC_DIR}/templates/"* "${APP_DIR}/templates/"
rm -rf "${APP_DIR}/web/"* && cp -rf "${SRC_DIR}/traccar-web/build/"* "${APP_DIR}/web/"
cp -rf "${SRC_DIR}/traccar-web/src/resources/l10n/"* "${APP_DIR}/templates/translations/"

if [ -f "${APP_DIR}/conf/traccar.xml" ]; then
  cp "${APP_DIR}/conf/traccar.xml" "${APP_DIR}/conf/traccar.xml.bak.$(date +%Y%m%d%H%M%S)"
  warn "Configuração existente salva em backup; aplicando configuração padrão + filtros."
fi

cat > "${APP_DIR}/conf/traccar.xml" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE properties SYSTEM 'http://java.sun.com/dtd/properties.dtd'>
<properties>

    <!-- Documentation: https://www.traccar.org/configuration-file/ -->

    <entry key='database.driver'>org.postgresql.Driver</entry>
    <entry key='database.url'>jdbc:postgresql://127.0.0.1:${PG_PORT}/${DB_NAME}</entry>
    <entry key='database.user'>${DB_USER}</entry>
    <entry key='database.password'>${DB_PASS}</entry>

    <!-- Filtros de posição para evitar pulos e oscilações -->
    <entry key='filter.enable'>true</entry>
    <entry key='filter.invalid'>true</entry>
    <entry key='filter.zero'>true</entry>
    <entry key='filter.duplicate'>true</entry>
    <entry key='filter.outdated'>true</entry>
    <entry key='filter.accuracy'>50</entry>
    <entry key='filter.approximate'>true</entry>
    <entry key='filter.distance'>15</entry>
    <entry key='filter.skipLimit'>300</entry>
    <entry key='filter.maxSpeed'>200</entry>

</properties>
EOF

HEAP_MAX="768m"
if [ "$TOTAL_RAM_MB" -ge 4000 ]; then
  HEAP_MAX="1024m"
fi

cat > /etc/systemd/system/traccar.service << EOF
[Unit]
Description=traccar
After=network.target postgresql.service

[Service]
Type=simple
WorkingDirectory=/opt/traccar
ExecStart=${JAVA21_HOME}/bin/java -Xms256m -Xmx${HEAP_MAX} -XX:+ExitOnOutOfMemoryError -jar tracker-server.jar conf/traccar.xml
SyslogIdentifier=traccar
SuccessExitStatus=143
WatchdogSec=600
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF

cat > "${SRC_DIR}/deploy.sh" << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
export JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
export PATH="$JAVA_HOME/bin:$PATH"
export NODE_OPTIONS="--max-old-space-size=1536"

cd /opt/traccar-src
git pull
git submodule update --init --recursive || (cd /opt/traccar-src/traccar-web && git pull)

./gradlew assemble --no-daemon -Dorg.gradle.jvmargs="-Xmx1536m"

cd /opt/traccar-src/traccar-web
npm ci --no-audit --no-fund
npm run build

systemctl stop traccar
cp /opt/traccar-src/target/tracker-server.jar /opt/traccar/
rm -rf /opt/traccar/lib/* && cp -f /opt/traccar-src/target/lib/* /opt/traccar/lib/
cp -f /opt/traccar-src/schema/* /opt/traccar/schema/
cp -rf /opt/traccar-src/templates/* /opt/traccar/templates/
rm -rf /opt/traccar/web/* && cp -rf /opt/traccar-src/traccar-web/build/* /opt/traccar/web/
cp -rf /opt/traccar-src/traccar-web/src/resources/l10n/* /opt/traccar/templates/translations/
systemctl start traccar
systemctl status traccar --no-pager
EOF
chmod +x "${SRC_DIR}/deploy.sh"

# ------------------------------------------------------------------------------
# 8. Inicialização e Verificação do Traccar
# ------------------------------------------------------------------------------
systemctl daemon-reload
systemctl enable traccar.service
systemctl start traccar.service

log "Aguardando Traccar iniciar e aplicar migrações no PostgreSQL..."
READY=0
for _ in $(seq 1 45); do
  if curl -fsS http://127.0.0.1:8082/api/server >/dev/null 2>&1; then
    READY=1
    break
  fi
  sleep 2
done

if [ "$READY" -ne 1 ]; then
  warn "Traccar ainda está iniciando ou encontrou um erro. Últimas linhas do log:"
  tail -n 30 "${APP_DIR}/logs/tracker-server.log" 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# 9. Configuração Opcional de Domínio + Nginx + SSL (Certbot)
# ------------------------------------------------------------------------------
FINAL_URL="http://${PUBLIC_IP}:8082"

if [[ "$USE_DOMAIN" =~ ^[sSyY]$ ]] && [ -n "$DOMAIN" ]; then
  log "Configurando Nginx + SSL para o domínio ${DOMAIN}..."
  apt-get install -y -qq nginx certbot python3-certbot-nginx

  cat > "/etc/nginx/sites-available/traccar-${DOMAIN}.conf" << EOF
server {
    listen 80;
    server_name ${DOMAIN};

    location / {
        proxy_pass http://127.0.0.1:8082;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 86400s;
    }
}
EOF

  ln -sf "/etc/nginx/sites-available/traccar-${DOMAIN}.conf" "/etc/nginx/sites-enabled/traccar-${DOMAIN}.conf"
  nginx -t && systemctl reload nginx

  CERT_ARGS=(--nginx -d "$DOMAIN" --non-interactive --agree-tos --redirect)
  if [ -n "$SSL_EMAIL" ]; then
    CERT_ARGS+=(--email "$SSL_EMAIL")
  else
    CERT_ARGS+=(--register-unsafely-without-email)
  fi

  if certbot "${CERT_ARGS[@]}"; then
    FINAL_URL="https://${DOMAIN}"
    log "Certificado SSL instalado com sucesso para ${DOMAIN}!"
  else
    FINAL_URL="http://${DOMAIN}"
    warn "Não foi possível emitir o SSL agora (verifique se o DNS de ${DOMAIN} já aponta para ${PUBLIC_IP})."
    warn "Quando o DNS propagar, execute: certbot --nginx -d ${DOMAIN}"
  fi
fi

# ------------------------------------------------------------------------------
# 10. Firewall (UFW) se estiver ativo
# ------------------------------------------------------------------------------
if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  log "UFW ativo. Liberando portas 8082/tcp, 5055/tcp, 80/tcp e 443/tcp..."
  ufw allow 8082/tcp >/dev/null || true
  ufw allow 5055/tcp >/dev/null || true
  ufw allow 80/tcp >/dev/null || true
  ufw allow 443/tcp >/dev/null || true
fi

echo -e "${GREEN}==============================================================${NC}"
echo -e "${GREEN}   Traccar instalado e configurado com sucesso!               ${NC}"
echo -e "${GREEN}==============================================================${NC}"
echo -e " Painel Web:         ${BLUE}${FINAL_URL}${NC}"
echo -e " Porta Traccar App:  ${BLUE}http://${PUBLIC_IP}:5055/${NC}"
echo -e " Banco PostgreSQL:   ${DB_NAME} (usuário: ${DB_USER} | porta: ${PG_PORT})"
echo -e " Código-fonte:       ${SRC_DIR}"
echo -e " Script de update:   ${SRC_DIR}/deploy.sh"
echo -e " Logs do servidor:   ${APP_DIR}/logs/tracker-server.log"
echo -e "${GREEN}==============================================================${NC}"
