# Launch Template para el Web Tier

resource "aws_launch_template" "immune-g2-web-lt-01" {
  name          = "immune-g2-web-lt-01"
  image_id      = "ami-0360c520857e3138f" # Replace with the actual Ubuntu 24.04 LTS AMI ID for us-east-1
  instance_type = "t3.micro"
  key_name      = "capstone-key-pair"

  network_interfaces {
    security_groups = [aws_security_group.immune-g2-web-sg-01.id]
  }

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "immune-g2-web-instance"
    }
  }

  # Require IMDSv2 (recommended) so metadata token is required
  metadata_options {
    http_tokens                  = "required"
    http_put_response_hop_limit  = 1
  }

  # Attach instance profile so web instances have credentials on first boot
  iam_instance_profile {
    name = aws_iam_instance_profile.immune_g2_ec2_profile.name
  }

  user_data = base64encode(<<-EOF
#!/bin/bash
set -e  # Exit on any error
exec > >(tee /var/log/user-data.log|logger -t user-data -s 2>/dev/console) 2>&1

echo "Starting user_data script execution..."

# Update package index with retry and better error handling
retry_apt() {
    local retries=3
    local delay=5
    while [ $retries -gt 0 ]; do
        if apt-get "$@"; then
            return 0
        fi
        retries=$((retries-1))
        echo "Command failed. Retrying in $delay seconds... ($retries retries left)"
        sleep $delay
    done
    echo "Command failed after all retries"
    return 1
}

echo "Updating package index..."
retry_apt update

echo "Installing dependencies..."
retry_apt install -y wget apt-transport-https unzip nginx curl net-tools

# Install Microsoft package repo
echo "Installing Microsoft .NET repository..."
wget https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb -O packages-microsoft-prod.deb
dpkg -i packages-microsoft-prod.deb
rm packages-microsoft-prod.deb

echo "Installing .NET runtime..."
retry_apt update
retry_apt install -y dotnet-runtime-8.0

# Verify .NET installation
echo "Verifying .NET installation..."
dotnet --version || true

# Download and unzip the web app with validation
echo "Downloading web application..."
mkdir -p /opt/webapp
cd /opt/webapp

# Download with retry logic
download_retries=3
while [ $download_retries -gt 0 ]; do
    if wget "https://immune-g2-s3-01-2.s3.us-east-1.amazonaws.com/web/web.zip" -O web.zip; then
        break
    fi
    download_retries=$((download_retries-1))
    echo "Download failed. Retrying... ($download_retries retries left)"
    sleep 10
done

if [ ! -f web.zip ]; then
    echo "Failed to download web.zip after all retries"
    exit 1
fi

echo "Extracting web application..."
unzip -o web.zip
rm -f web.zip

# Normalize extracted files: if unzip created a single top-level dir, move contents up
cd /opt/webapp
entries=(*/)
if [ ${#entries[@]} -eq 1 ] && [ -d "${entries[0]%/}" ]; then
  subdir="${entries[0]%/}"
  echo "Detected single top-level directory: $subdir — normalizing"
  shopt -s dotglob
  mv "$subdir"/* .
  rmdir "$subdir"
  shopt -u dotglob
fi

# Find the main DLL (case-insensitive search, prefer common names)
DLLPATH=$(find /opt/webapp -type f -iname '*.dll' | grep -i 'web\|site\|app' | head -n1 || true)
if [ -z "$DLLPATH" ]; then
  DLLPATH=$(find /opt/webapp -type f -iname '*.dll' | head -n1 || true)
fi

if [ -z "$DLLPATH" ]; then
  echo "Error: no .dll found under /opt/webapp. Listing files for debugging:"
  ls -la /opt/webapp
  exit 1
fi

echo "Using DLL: $DLLPATH"

echo "Setting proper ownership and permissions..."
chown -R www-data:www-data /opt/webapp
chmod -R g+rX,o-rwx /opt/webapp

# Create systemd service for .NET app using the resolved DLL path
echo "Creating systemd service..."
cat > /etc/systemd/system/webapp.service <<SERVICE
[Unit]
Description=WebApp .NET Service
After=network.target

[Service]
WorkingDirectory=/opt/webapp
ExecStart=/usr/bin/dotnet ${DLLPATH}
Restart=always
RestartSec=10
KillSignal=SIGINT
SyslogIdentifier=webapp
User=www-data
Environment=ASPNETCORE_URLS=http://127.0.0.1:5000
Environment=DOTNET_CLI_TELEMETRY_OPTOUT=1
Environment=ASPNETCORE_ENVIRONMENT=Production

[Install]
WantedBy=multi-user.target
SERVICE

# Reload systemd daemon and manage service
echo "Configuring and starting webapp service..."
systemctl daemon-reload
systemctl enable webapp

if ! systemctl start webapp; then
    echo "Failed to start webapp service"
    systemctl status webapp
    journalctl -u webapp -n 20
    exit 1
fi

# Configure NGINX reverse proxy
echo "Configuring NGINX..."
cat > /etc/nginx/sites-available/default <<NGINX
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    
    # Health check endpoint
    location /health {
        access_log off;
        proxy_pass http://127.0.0.1:5000/health;
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
    
    location / {
        proxy_pass http://127.0.0.1:5000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        
        # Timeouts
        proxy_connect_timeout 60s;
        proxy_send_timeout 60s;
        proxy_read_timeout 300s;
        
        # Buffer settings
        proxy_buffering on;
        proxy_buffer_size 128k;
        proxy_buffers 4 256k;
        proxy_busy_buffers_size 256k;
        
        # Handle large request bodies (for file uploads, etc.)
        client_max_body_size 50M;
    }
}
NGINX

# Test NGINX configuration and restart
nginx -t && systemctl restart nginx && systemctl enable nginx

# Final verification
sleep 5
systemctl is-active --quiet nginx || { echo "NGINX not active"; systemctl status nginx; exit 1; }
systemctl is-active --quiet webapp || { echo "webapp not active"; systemctl status webapp; exit 1; }

echo "User_data script completed successfully for web tier"
EOF
}

# Auto Scaling Group para el Web Tier
resource "aws_autoscaling_group" "immune-g2-web-asg-01" {
  launch_template {
    id      = aws_launch_template.immune-g2-web-lt-01.id
    version = "$Latest"
  }

  target_group_arns = [aws_lb_target_group.immune-g2-alb-external-tg-01.arn]
  min_size          = 2
  max_size          = 2
  desired_capacity  = 2
  vpc_zone_identifier = [
    aws_subnet.immune-g2-private-web-subnet-01.id,
    aws_subnet.immune-g2-private-web-subnet-02.id
  ]

  tag {
    key                 = "Name"
    value               = "immune-g2-web-instance"
    propagate_at_launch = true
  }
}

# Launch Template para el App Tier
resource "aws_launch_template" "immune-g2-app-lt-01" {
  name          = "immune-g2-app-lt-01"
  image_id      = "ami-0360c520857e3138f" # Replace with the actual Ubuntu 24.04 LTS AMI ID for us-east-1
  instance_type = "t3.micro"
  key_name      = "capstone-key-pair"

  network_interfaces {
    security_groups = [aws_security_group.immune-g2-app-sg-01.id]
  }

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "immune-g2-app-instance"
    }
  }

  metadata_options {
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }
  
  iam_instance_profile {
    name = aws_iam_instance_profile.immune_g2_ec2_profile.name
  }

  user_data = base64encode(<<-EOF
  #!/bin/bash
  set -e  # Exit on any error
  exec > >(tee /var/log/user-data.log|logger -t user-data -s 2>/dev/console) 2>&1

  echo "Starting app tier user_data script execution..."

  # Retry function for apt operations
  retry_apt() {
      local retries=3
      local delay=5
      while [ $retries -gt 0 ]; do
          if apt-get "$@"; then
              return 0
          fi
          retries=$((retries-1))
          echo "Command failed. Retrying in $delay seconds... ($retries retries left)"
          sleep $delay
      done
      echo "Command failed after all retries"
      return 1
  }

  echo "Updating package index..."
  retry_apt update

  echo "Installing dependencies..."
  retry_apt install -y wget apt-transport-https unzip nginx curl net-tools

  # Install Microsoft package repo
  echo "Installing Microsoft .NET repository..."
  wget https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb -O packages-microsoft-prod.deb
  dpkg -i packages-microsoft-prod.deb
  rm packages-microsoft-prod.deb

  echo "Installing .NET runtime..."
  retry_apt update
  retry_apt install -y dotnet-runtime-8.0

  # Verify .NET installation
  echo "Verifying .NET installation..."
  dotnet --version || true

  # Deploy app with validation
  echo "Downloading Public API application..."
  mkdir -p /opt/app
  cd /opt/app

  # Download with retry logic
  download_retries=3
  while [ $download_retries -gt 0 ]; do
      if wget "https://immune-g2-s3-01-2.s3.us-east-1.amazonaws.com/app/publicapi.zip" -O publicapi.zip; then
          break
      fi
      download_retries=$((download_retries-1))
      echo "Download failed. Retrying... ($download_retries retries left)"
      sleep 10
  done

  if [ ! -f publicapi.zip ]; then
      echo "Failed to download publicapi.zip after all retries"
      exit 1
  fi

  echo "Extracting Public API application..."
  unzip -o publicapi.zip
  rm -f publicapi.zip

  # Normalize extracted files: if unzip created a single top-level dir, move contents up
  cd /opt/app
  entries=(*/)
  if [ ${#entries[@]} -eq 1 ] && [ -d "${entries[0]%/}" ]; then
    subdir="${entries[0]%/}"
    echo "Detected single top-level directory: $subdir — normalizing"
    shopt -s dotglob
    mv "$subdir"/* .
    rmdir "$subdir"
    shopt -u dotglob
  fi

  # Find the main DLL (case-insensitive search, prefer PublicApi or app)
  DLLPATH=$(find /opt/app -type f -iname '*.dll' | grep -i 'publicapi\|api\|app' | head -n1 || true)
  if [ -z "$DLLPATH" ]; then
    DLLPATH=$(find /opt/app -type f -iname '*.dll' | head -n1 || true)
  fi

  if [ -z "$DLLPATH" ]; then
    echo "Error: PublicApi .dll not found in the extracted files"
    find /opt/app -name "*.dll" -o -name "*.exe" | head -10
    exit 1
  fi

  echo "Found DLL at: $DLLPATH"

  # Set proper ownership
  echo "Setting proper ownership..."
  chown -R www-data:www-data /opt/app
  chmod -R g+rX,o-rwx /opt/app

  # Create systemd service with improved configuration
  echo "Creating systemd service for Public API..."
  cat > /etc/systemd/system/publicapi.service <<EOL
  [Unit]
  Description=Public API .NET Service
  After=network.target

  [Service]
  WorkingDirectory=/opt/app
  ExecStart=/usr/bin/dotnet ${DLLPATH}
  Restart=always
  RestartSec=10
  KillSignal=SIGINT
  SyslogIdentifier=publicapi
  User=www-data
  Environment=ASPNETCORE_URLS=http://127.0.0.1:5000
  Environment=DOTNET_CLI_TELEMETRY_OPTOUT=1
  Environment=ASPNETCORE_ENVIRONMENT=Production

  [Install]
  WantedBy=multi-user.target
  EOL

  # Reload systemd daemon and manage service
  systemctl daemon-reload
  systemctl enable publicapi
  systemctl start publicapi

  # Configure NGINX as reverse proxy with enhanced settings
  cat > /etc/nginx/sites-available/default <<EOL
  server {
      listen 80 default_server;
      listen [::]:80 default_server;
      
      # Health check endpoint for ALB
      location /health {
          access_log off;
          proxy_pass http://127.0.0.1:5000/health;
          proxy_set_header Host \$host;
          proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
          proxy_connect_timeout 5s;
          proxy_read_timeout 5s;
      }
      
      # API endpoints
      location / {
          proxy_pass http://127.0.0.1:5000;
          proxy_set_header Host \$host;
          proxy_set_header X-Real-IP \$remote_addr;
          proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto \$scheme;
          
          # Timeouts for API calls
          proxy_connect_timeout 60s;
          proxy_send_timeout 60s;
          proxy_read_timeout 300s;
          
          # Buffer settings for API responses
          proxy_buffering on;
          proxy_buffer_size 128k;
          proxy_buffers 4 256k;
          proxy_busy_buffers_size 256k;
          
          # Handle large request bodies (for file uploads, etc.)
          client_max_body_size 50M;
      }
      
      # API documentation endpoint (if using Swagger)
      location /swagger {
          proxy_pass http://127.0.0.1:5000/swagger;
          proxy_set_header Host \$host;
          proxy_set_header X-Real-IP \$remote_addr;
          proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
          proxy_set_header X-Forwarded-Proto \$scheme;
      }
  }
  EOL

  nginx -t && systemctl restart nginx && systemctl enable nginx

  # Final verification and health checks
  sleep 5
  systemctl is-active --quiet nginx || { echo "NGINX not active"; systemctl status nginx; exit 1; }
  systemctl is-active --quiet publicapi || { echo "publicapi not active"; systemctl status publicapi; exit 1; }

  echo "User_data script completed successfully for app tier"
  EOF
}

# Auto Scaling Group para el App Tier
resource "aws_autoscaling_group" "immune-g2-app-asg-01" {
  launch_template {
    id      = aws_launch_template.immune-g2-app-lt-01.id
    version = "$Latest"
  }

  target_group_arns = [aws_lb_target_group.immune-g2-alb-internal-tg-01.arn]
  min_size          = 2
  max_size          = 2
  desired_capacity  = 2
  vpc_zone_identifier = [
    aws_subnet.immune-g2-private-app-subnet-01.id,
    aws_subnet.immune-g2-private-app-subnet-02.id
  ]

  tag {
    key                 = "Name"
    value               = "immune-g2-app-instance"
    propagate_at_launch = true
  }
}