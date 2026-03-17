#!/bin/bash

set -euo pipefail

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[1;34m'
NC='\033[0m'

log_info() {
    echo -e "${GREEN}[INFO]${NC} $(date '+%H:%M:%S') - $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $(date '+%H:%M:%S') - $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $(date '+%H:%M:%S') - $*" >&2
}

log_stage() {
    echo -e "\n${BLUE}──── $* ────${NC}"
}

check_root() {
    if [[ "$EUID" -ne 0 ]]; then
        log_error "Запустите скрипт с правами root: sudo $0"
        exit 1
    fi
}

detect_os() {
    if [[ -f /etc/os-release ]]; then
        source /etc/os-release
        OS_ID="${ID}"
        OS_NAME="${NAME}"
        OS_VERSION="${VERSION_ID:-unknown}"
    else
        log_error "Файл /etc/os-release не найден"
        exit 1
    fi

    case "${OS_ID}" in
        ubuntu|debian|linuxmint|pop)
            PKG_MANAGER="apt"
            PKG_UPDATE="apt update -y"
            PKG_INSTALL="apt install -y"
            PKG_UPGRADE="apt upgrade -y"
            FIREWALL="ufw"
            ;;
        fedora)
            PKG_MANAGER="dnf"
            PKG_UPDATE="dnf check-update || true"
            PKG_INSTALL="dnf install -y"
            PKG_UPGRADE="dnf upgrade -y"
            FIREWALL="firewalld"
            ;;
        arch|manjaro|endeavouros)
            PKG_MANAGER="pacman"
            PKG_UPDATE="pacman -Sy"
            PKG_INSTALL="pacman -S --noconfirm"
            PKG_UPGRADE="pacman -Su --noconfirm"
            FIREWALL="ufw"
            ;;
        *)
            log_error "Неподдерживаемая ОС: ${OS_ID}"
            exit 1
            ;;
    esac

    log_info "ОС: ${OS_NAME} ${OS_VERSION} | менеджер: ${PKG_MANAGER}"
}

install_packages() {
    log_info "Обновление индекса пакетов..."
    eval "${PKG_UPDATE}"

    log_info "Обновление установленных пакетов..."
    eval "${PKG_UPGRADE}"

    case "${PKG_MANAGER}" in
        apt)
            PACKAGES=(
                curl wget git vim htop net-tools
                postgresql postgresql-client
                nginx ufw
                python3 python3-pip build-essential
                ca-certificates gnupg lsb-release
            )
            ;;
        dnf)
            PACKAGES=(
                curl wget git vim htop net-tools
                postgresql-server postgresql
                nginx firewalld
                python3 python3-pip gcc make
                ca-certificates gnupg2
            )
            ;;
        pacman)
            PACKAGES=(
                curl wget git vim htop net-tools
                postgresql nginx ufw
                python python-pip base-devel
                ca-certificates gnupg
            )
            ;;
    esac

    log_info "Установка пакетов..."
    eval "${PKG_INSTALL} ${PACKAGES[*]}"
    log_info "Пакеты установлены."
}

configurate_nginx() {
    systemctl start nginx
    systemctl enable nginx

    mkdir -p /etc/nginx/sites-available
    mkdir -p /etc/nginx/sites-enabled

    cat > /etc/nginx/sites-available/default.conf << 'EOF'
server {
    listen 80;
    server_name localhost;
    root /var/www/html;
    index index.html index.htm;

    location / {
        try_files $uri $uri/ =404;
    }

    access_log /var/log/nginx/access.log;
    error_log  /var/log/nginx/error.log;
}
EOF

    ln -sf /etc/nginx/sites-available/default.conf \
           /etc/nginx/sites-enabled/default.conf

    mkdir -p /var/www/html
    cat > /var/www/html/index.html << 'EOF'
<!DOCTYPE html>
<html>
<head><meta charset="UTF-8"><title>Сервер готов</title></head>
<body>
  <h1>&#10003; Nginx успешно настроен!</h1>
</body>
</html>
EOF

    nginx -t 2>/dev/null && log_info "Nginx запущен, конфигурация корректна."
    systemctl reload nginx
}

configurate_postgresql() {
    if [[ "${PKG_MANAGER}" == "dnf" ]]; then
        postgresql-setup --initdb 2>/dev/null || true
    fi

    systemctl start postgresql
    systemctl enable postgresql
    sleep 3

    su -c "psql -c \"CREATE USER testuser WITH PASSWORD '1234' CREATEDB;\"" \
       postgres 2>/dev/null || log_warn "Пользователь testuser уже существует."

    su -c "psql -c \"CREATE DATABASE testdb OWNER testuser;\"" \
       postgres 2>/dev/null || log_warn "База данных testdb уже существует."

    su -c "psql -d testdb -c \"
        CREATE TABLE IF NOT EXISTS users (
            id         SERIAL PRIMARY KEY,
            username   VARCHAR(50) NOT NULL,
            email      VARCHAR(100) UNIQUE,
            created_at TIMESTAMP DEFAULT NOW()
        );
    \"" postgres

    su -c "psql -d testdb -c \"
        INSERT INTO users (username, email) VALUES
            ('admin', 'admin@admin.com'),
            ('user',  'user@user.com')
        ON CONFLICT DO NOTHING;
    \"" postgres

    log_info "PostgreSQL запущен, база testdb создана."
}

configurate_firewall() {
    if [[ "${FIREWALL}" == "ufw" ]]; then
        ufw --force reset
        ufw default deny incoming
        ufw default allow outgoing
        ufw limit ssh
        ufw allow http
        ufw allow https
        ufw allow from 127.0.0.1 to any port 5432
        ufw --force enable

    elif [[ "${FIREWALL}" == "firewalld" ]]; then
        systemctl start firewalld
        systemctl enable firewalld
        firewall-cmd --permanent --zone=public --add-service=ssh
        firewall-cmd --permanent --zone=public --add-service=http
        firewall-cmd --permanent --zone=public --add-service=https
        firewall-cmd --permanent --zone=public \
            --add-rich-rule='rule family="ipv4" source address="127.0.0.1" \
            port protocol="tcp" port="5432" accept'
        firewall-cmd --reload
    fi

    log_info "Фаервол настроен. Открыты порты: 22, 80, 443."
}

verify_installation() {
    local SERVICES=("nginx" "postgresql")

    for service in "${SERVICES[@]}"; do
        if systemctl is-active --quiet "${service}"; then
            log_info "${service} — работает."
        else
            log_warn "${service} — не запущен!"
        fi
    done

    if ss -tlnp | grep -q ':80 '; then
        log_info "Порт 80 — открыт."
    else
        log_warn "Порт 80 — не прослушивается."
    fi

    if su -c "psql -U testuser -d testdb -c '\q'" postgres 2>/dev/null; then
        log_info "Подключение к testdb — успешно."
    else
        log_warn "Не удалось подключиться к testdb."
    fi
}

print_summary() {
    SERVER_IP=$(curl -s ifconfig.me 2>/dev/null || echo "недоступен")

    echo -e "\n${BLUE}──── Итог ────${NC}"
    echo "  ОС:         ${OS_NAME} ${OS_VERSION}"
    echo "  Веб:        http://${SERVER_IP}"
    echo "  БД:         localhost:5432 / testdb / testuser"
    echo "  Фаервол:    ${FIREWALL} (22, 80, 443)"
    echo ""
}

main() {
    START_TIME=$(date +%s)

    check_root

    log_stage "Определение ОС"
    detect_os

    log_stage "Установка пакетов"
    install_packages

    log_stage "Настройка Nginx"
    configurate_nginx

    log_stage "Настройка PostgreSQL"
    configurate_postgresql

    log_stage "Настройка фаервола"
    configurate_firewall

    log_stage "Проверка сервисов"
    verify_installation

    print_summary

    ELAPSED=$(( $(date +%s) - START_TIME ))
    log_info "Готово за ${ELAPSED} сек."
}

main "$@"
