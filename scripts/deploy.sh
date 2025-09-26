#!/bin/bash

# Deployment automation script with SSL support
# Usage: ./deploy.sh <config_file>

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log() {
    echo -e "${GREEN}[$(date +'%Y-%m-%d %H:%M:%S')] $1${NC}"
}

warn() {
    echo -e "${YELLOW}[$(date +'%Y-%m-%d %H:%M:%S')] WARNING: $1${NC}"
}

error() {
    echo -e "${RED}[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $1${NC}"
    exit 1
}

# Check if config file is provided
if [ $# -eq 0 ]; then
    error "Usage: $0 <config_file>"
fi

CONFIG_FILE="$1"

if [ ! -f "$CONFIG_FILE" ]; then
    error "Config file not found: $CONFIG_FILE"
fi

# Source the config file
source "$CONFIG_FILE"

# Validate required variables
required_vars=(
    "GITHUB_USERNAME"
    "GITHUB_PAT"
    "REPOSITORY_NAME"
    "SUBDOMAIN"
    "VPS_IP"
    "DOMAIN"
    "CLOUDFLARE_EMAIL"
    "CLOUDFLARE_GLOBAL_API"
)

for var in "${required_vars[@]}"; do
    if [ -z "${!var}" ]; then
        error "Required variable $var is not set in config file"
    fi
done

log "Starting deployment process..."

# Step 1: Create repository on GitHub
log "Step 1: Creating GitHub repository..."
if [ -n "$GITHUB_REPO_URL" ]; then
    log "Cloning from existing repository: $GITHUB_REPO_URL"
    git clone "$GITHUB_REPO_URL" "/tmp/$REPOSITORY_NAME"
    cd "/tmp/$REPOSITORY_NAME"
    
    # Update remote to new repository
    git remote set-url origin "https://$GITHUB_USERNAME:$GITHUB_PAT@github.com/$GITHUB_USERNAME/$REPOSITORY_NAME.git"
    
    # Create new repository on GitHub
    curl -H "Authorization: token $GITHUB_PAT" \
         -H "Accept: application/vnd.github.v3+json" \
         -d "{\"name\":\"$REPOSITORY_NAME\",\"private\":false}" \
         https://api.github.com/user/repos
    
    # Push to new repository
    git push -u origin main || git push -u origin master
else
    # Create new repository
    curl -H "Authorization: token $GITHUB_PAT" \
         -H "Accept: application/vnd.github.v3+json" \
         -d "{\"name\":\"$REPOSITORY_NAME\",\"private\":false}" \
         https://api.github.com/user/repos
    
    # Create basic Flask app structure
    mkdir -p "/tmp/$REPOSITORY_NAME"
    cd "/tmp/$REPOSITORY_NAME"
    
    cat > app.py << EOF
from flask import Flask, render_template

app = Flask(__name__)

@app.route('/')
def index():
    return '<h1>Hello from $SUBDOMAIN.$DOMAIN!</h1>'

if __name__ == '__main__':
    app.run(host='0.0.0.0', port=5000)
EOF

    cat > requirements.txt << EOF
Flask==2.3.3
gunicorn==21.2.0
EOF

    git init
    git add .
    git commit -m "Initial commit"
    git branch -M main
    git remote add origin "https://$GITHUB_USERNAME:$GITHUB_PAT@github.com/$GITHUB_USERNAME/$REPOSITORY_NAME.git"
    git push -u origin main
fi

# Step 2: Add DNS record to Cloudflare
log "Step 2: Adding DNS record to Cloudflare..."

# Get zone ID
ZONE_ID=$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones?name=$DOMAIN" \
     -H "X-Auth-Email: $CLOUDFLARE_EMAIL" \
     -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API" \
     -H "Content-Type: application/json" | jq -r '.result[0].id')

if [ "$ZONE_ID" = "null" ]; then
    error "Could not find zone ID for domain $DOMAIN"
fi

# Add A record
curl -s -X POST "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/dns_records" \
     -H "X-Auth-Email: $CLOUDFLARE_EMAIL" \
     -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API" \
     -H "Content-Type: application/json" \
     --data "{\"type\":\"A\",\"name\":\"$SUBDOMAIN\",\"content\":\"$VPS_IP\",\"ttl\":1,\"proxied\":false}"

log "DNS record added: $SUBDOMAIN.$DOMAIN -> $VPS_IP"

# Step 3: SSH to VPS and setup
log "Step 3: Setting up VPS..."

# Create deployment script for VPS
cat > /tmp/vps_setup.sh << 'EOF'
#!/bin/bash

set -e

REPO_NAME="$1"
SUBDOMAIN="$2"
DOMAIN="$3"
GITHUB_USERNAME="$4"
CLOUDFLARE_EMAIL="$5"
CLOUDFLARE_GLOBAL_API="$6"

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $1"
}

# Update system
log "Updating system packages..."
sudo apt update && sudo apt upgrade -y

# Install required packages
log "Installing required packages..."
sudo apt install -y python3 python3-pip python3-venv nginx git certbot python3-certbot-nginx jq

# Clone repository
log "Cloning repository..."
cd /var/www
sudo git clone "https://github.com/$GITHUB_USERNAME/$REPO_NAME.git" "$SUBDOMAIN.$DOMAIN"
sudo chown -R $USER:$USER "/var/www/$SUBDOMAIN.$DOMAIN"

# Setup Python virtual environment
log "Setting up Python environment..."
cd "/var/www/$SUBDOMAIN.$DOMAIN"
python3 -m venv venv
source venv/bin/activate
pip install -r requirements.txt

# Create systemd service
log "Creating systemd service..."
sudo tee "/etc/systemd/system/$SUBDOMAIN-$DOMAIN.service" > /dev/null << EOSERVICE
[Unit]
Description=Flask app for $SUBDOMAIN.$DOMAIN
After=network.target

[Service]
User=$USER
WorkingDirectory=/var/www/$SUBDOMAIN.$DOMAIN
Environment=PATH=/var/www/$SUBDOMAIN.$DOMAIN/venv/bin
ExecStart=/var/www/$SUBDOMAIN.$DOMAIN/venv/bin/gunicorn --workers 3 --bind 127.0.0.1:5000 app:app
Restart=always

[Install]
WantedBy=multi-user.target
EOSERVICE

# Enable and start service
sudo systemctl daemon-reload
sudo systemctl enable "$SUBDOMAIN-$DOMAIN.service"
sudo systemctl start "$SUBDOMAIN-$DOMAIN.service"

# Configure Nginx
log "Configuring Nginx..."
sudo tee "/etc/nginx/sites-available/$SUBDOMAIN.$DOMAIN" > /dev/null << EONGINX
server {
    listen 80;
    server_name $SUBDOMAIN.$DOMAIN;

    location / {
        proxy_pass http://127.0.0.1:5000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EONGINX

sudo ln -sf "/etc/nginx/sites-available/$SUBDOMAIN.$DOMAIN" "/etc/nginx/sites-enabled/"
sudo nginx -t
sudo systemctl reload nginx

# Temporarily disable Cloudflare proxy for SSL issuance
log "Temporarily disabling Cloudflare proxy for SSL issuance..."
ZONE_ID=\$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones?name=$DOMAIN" \
     -H "X-Auth-Email: $CLOUDFLARE_EMAIL" \
     -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API" \
     -H "Content-Type: application/json" | jq -r '.result[0].id')

RECORD_ID=\$(curl -s -X GET "https://api.cloudflare.com/client/v4/zones/\$ZONE_ID/dns_records?name=$SUBDOMAIN.$DOMAIN" \
     -H "X-Auth-Email: $CLOUDFLARE_EMAIL" \
     -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API" \
     -H "Content-Type: application/json" | jq -r '.result[0].id')

curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/\$ZONE_ID/dns_records/\$RECORD_ID" \
     -H "X-Auth-Email: $CLOUDFLARE_EMAIL" \
     -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API" \
     -H "Content-Type: application/json" \
     --data '{"proxied":false}'

# Wait for DNS propagation
log "Waiting for DNS propagation..."
sleep 60

# Issue SSL certificate
log "Issuing SSL certificate..."
sudo certbot --nginx -d "$SUBDOMAIN.$DOMAIN" --non-interactive --agree-tos --email "$CLOUDFLARE_EMAIL"

# Re-enable Cloudflare proxy
log "Re-enabling Cloudflare proxy..."
curl -s -X PATCH "https://api.cloudflare.com/client/v4/zones/\$ZONE_ID/dns_records/\$RECORD_ID" \
     -H "X-Auth-Email: $CLOUDFLARE_EMAIL" \
     -H "X-Auth-Key: $CLOUDFLARE_GLOBAL_API" \
     -H "Content-Type: application/json" \
     --data '{"proxied":true}'

log "Deployment completed successfully!"
log "Your site is now available at: https://$SUBDOMAIN.$DOMAIN"
EOF

# Copy script to VPS and execute
scp -o StrictHostKeyChecking=no /tmp/vps_setup.sh "newuser@$VPS_IP:/tmp/"
ssh -o StrictHostKeyChecking=no "newuser@$VPS_IP" "chmod +x /tmp/vps_setup.sh && /tmp/vps_setup.sh '$REPOSITORY_NAME' '$SUBDOMAIN' '$DOMAIN' '$GITHUB_USERNAME' '$CLOUDFLARE_EMAIL' '$CLOUDFLARE_GLOBAL_API'"

log "Deployment completed successfully!"
log "Your site is now available at: https://$SUBDOMAIN.$DOMAIN"

# Cleanup
rm -rf "/tmp/$REPOSITORY_NAME" /tmp/vps_setup.sh

echo "Deployment Summary:"
echo "==================="
echo "Repository: https://github.com/$GITHUB_USERNAME/$REPOSITORY_NAME"
echo "Website: https://$SUBDOMAIN.$DOMAIN"
echo "VPS IP: $VPS_IP"
echo "SSL: Enabled with Let's Encrypt"
echo "Cloudflare: Proxy enabled"

