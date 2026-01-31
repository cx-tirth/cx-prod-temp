#!/bin/bash
set -e

#=============================================================================
# LGTM Stack Auto-Deployment Script - Amazon Linux 2023
# Version 13: Race Condition Fix (Force detach + Wait loop + Attach retry)
#=============================================================================

# Configuration
VOLUME_ID="vol-0afedf642222b5ac6"
MOUNT_POINT="/opt/lgtm-data"
DOCKER_ROOT="${MOUNT_POINT}/docker-root"
COMPOSE_VERSION="v2.24.5"
ELASTIC_IP_ALLOC_ID="eipalloc-0b228cdb435c914bd"
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

# --- NEW: S3 Configuration ---
# IMPORTANT: The IAM Role attached to this instance must have S3 Read/Write access to this bucket
S3_BUCKET="api-monitoring-test-data-storage"
S3_REGION="ap-south-1"

# Logging function
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a /var/log/lgtm-init.log
}

error_exit() {
    log "❌ ERROR: $1"
    log "🔎 KERNEL LOGS (Last 20 lines):"
    dmesg | tail -n 20 | tee -a /var/log/lgtm-init.log
    exit 1
}

log "=========================================================================="
log "🚀 LGTM Stack Initialization Started (v12 - Robust S3 Hybrid)"
log "=========================================================================="

#=============================================================================
# 0. CHECK FOR CONFIG FILES (Fail fast if missing)
#=============================================================================
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
log "📂 Script running from: ${SCRIPT_DIR}"

# Only check if we are NOT running from User Data (where script_dir might be weird)
# But assuming you run this manually as ./script.sh
if [ -f "${SCRIPT_DIR}/docker-compose.yml" ]; then
    log "✅ Found local config files"
else
    log "⚠️  Warning: docker-compose.yml not found in ${SCRIPT_DIR}. Assuming pre-placed or manual setup?"
fi

#=============================================================================
# 1. Install Required Packages
#=============================================================================
log "📦 Installing required packages..."
export DEBIAN_FRONTEND=noninteractive
dnf update -y || error_exit "dnf update failed"
dnf install -y \
    docker \
    git \
    wget \
    jq \
    htop \
    nc \
    xfsprogs \
    e2fsprogs || error_exit "Package installation failed"

log "✅ Packages installed"

#=============================================================================
# 2. Get Instance Metadata
#=============================================================================
log "🔍 Retrieving instance metadata..."
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)
REGION=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/region)
AZ=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/availability-zone)

log "Instance ID: ${INSTANCE_ID}"
log "Region: ${REGION}"
log "Availability Zone: ${AZ}"

# Export for AWS CLI and Docker
export AWS_DEFAULT_REGION=${REGION}
export S3_REGION=${S3_REGION}
export S3_BUCKET=${S3_BUCKET}

#=============================================================================
# 3. Attach Elastic IP (Retry Loop - Reverted to v11 logic)
#=============================================================================
log "🔗 Attaching Elastic IP (${ELASTIC_IP_ALLOC_ID})..."
EIP_ATTACHED=false
for i in {1..5}; do
    if aws ec2 associate-address \
        --region "${REGION}" \
        --instance-id "${INSTANCE_ID}" \
        --allocation-id "${ELASTIC_IP_ALLOC_ID}" \
        --allow-reassociation > /tmp/eip_output.json 2>&1; then
        
        log "✅ Elastic IP attached successfully"
        EIP_ATTACHED=true
        break
    else
        log "⚠️  Attempt $i failed to attach EIP."
        if grep -q "UnauthorizedOperation" /tmp/eip_output.json; then
            log "❌ PERMISSION DENIED: Your IAM Role needs 'ec2:AssociateAddress'."
            cat /tmp/eip_output.json | tee -a /var/log/lgtm-init.log
            break
        fi
        sleep 5
    fi
done

#=============================================================================
# 4. Check EBS Volume Status & Force Cleanup (v13 - Robust Race Condition Fix)
#=============================================================================
log "🔍 Checking EBS volume..."

# Function to get current volume state
get_volume_state() {
    aws ec2 describe-volumes --region "${REGION}" --volume-ids "${VOLUME_ID}" --output json 2>/dev/null
}

VOLUME_INFO=$(get_volume_state)
VOLUME_STATE=$(echo "$VOLUME_INFO" | jq -r '.Volumes[0].State')
VOLUME_AZ=$(echo "$VOLUME_INFO" | jq -r '.Volumes[0].AvailabilityZone')
ATTACHED_TO=$(echo "$VOLUME_INFO" | jq -r '.Volumes[0].Attachments[0].InstanceId // "none"')
ATTACHMENT_STATE=$(echo "$VOLUME_INFO" | jq -r '.Volumes[0].Attachments[0].State // "none"')

log "Volume State: ${VOLUME_STATE}"
log "Volume AZ: ${VOLUME_AZ}"
log "Attached To: ${ATTACHED_TO}"
log "Attachment State: ${ATTACHMENT_STATE}"

# Verify AZ matches
if [ "${VOLUME_AZ}" != "${AZ}" ]; then
    error_exit "Volume is in ${VOLUME_AZ} but instance is in ${AZ}"
fi
log "✅ AZ verified: ${AZ}"

#=============================================================================
# 5. Attach Volume (v13 - With Force Detach and Wait Loop)
#=============================================================================
if [ "${ATTACHED_TO}" == "${INSTANCE_ID}" ] && [ "${ATTACHMENT_STATE}" == "attached" ]; then
    log "✅ Volume already attached to this instance"
    if [ -b /dev/nvme1n1 ]; then DEVICE="/dev/nvme1n1"; elif [ -b /dev/xvdf ]; then DEVICE="/dev/xvdf"; else error_exit "Cannot find attached device"; fi
    log "Device: ${DEVICE}"
else
    # STEP 1: Force detach if attached to ANY instance (even if AWS says "none" - could be mid-detach)
    if [ "${ATTACHED_TO}" != "none" ] || [ "${VOLUME_STATE}" == "in-use" ] || [ "${ATTACHMENT_STATE}" == "detaching" ]; then
        log "⚠️  Volume may be attached elsewhere or mid-detach. Force detaching..."
        aws ec2 detach-volume --region "${REGION}" --volume-id "${VOLUME_ID}" --force 2>&1 || log "⚠️  Detach command returned (may already be detaching)"
    fi

    # STEP 2: Wait for volume to become TRULY available (not just "available" in API - wait for clean state)
    log "⏳ Waiting for volume to be fully available..."
    MAX_WAIT=120  # 2 minutes max
    WAIT_COUNT=0
    while [ $WAIT_COUNT -lt $MAX_WAIT ]; do
        VOLUME_INFO=$(get_volume_state)
        VOLUME_STATE=$(echo "$VOLUME_INFO" | jq -r '.Volumes[0].State')
        ATTACHMENT_COUNT=$(echo "$VOLUME_INFO" | jq '.Volumes[0].Attachments | length')
        
        log "  Check ${WAIT_COUNT}s: State=${VOLUME_STATE}, Attachments=${ATTACHMENT_COUNT}"
        
        if [ "${VOLUME_STATE}" == "available" ] && [ "${ATTACHMENT_COUNT}" == "0" ]; then
            log "✅ Volume is fully available (no attachments)"
            break
        fi
        
        sleep 5
        WAIT_COUNT=$((WAIT_COUNT + 5))
    done

    if [ $WAIT_COUNT -ge $MAX_WAIT ]; then
        error_exit "Volume did not become available after ${MAX_WAIT} seconds"
    fi

    # STEP 3: Attach with retries (in case of lingering lock)
    log "🔗 Attaching volume to this instance..."
    ATTACH_SUCCESS=false
    for ATTEMPT in 1 2 3 4 5; do
        log "  Attach attempt ${ATTEMPT}/5..."
        if aws ec2 attach-volume \
            --region "${REGION}" \
            --volume-id "${VOLUME_ID}" \
            --instance-id "${INSTANCE_ID}" \
            --device /dev/xvdf 2>&1; then
            log "✅ Attachment initiated"
            ATTACH_SUCCESS=true
            break
        else
            log "⚠️  Attach attempt ${ATTEMPT} failed, waiting before retry..."
            sleep $((ATTEMPT * 5))  # Exponential backoff: 5, 10, 15, 20, 25 seconds
        fi
    done

    if [ "$ATTACH_SUCCESS" = false ]; then
        error_exit "Failed to attach volume after 5 attempts"
    fi
    
    # STEP 4: Wait for block device to appear
    log "⏳ Waiting for block device..."
    DEVICE=""
    for i in {1..30}; do
        if [ -b /dev/nvme1n1 ]; then
            DEVICE="/dev/nvme1n1"
            log "✅ Device detected: ${DEVICE} (NVMe)"
            break
        elif [ -b /dev/xvdf ]; then
            DEVICE="/dev/xvdf"
            log "✅ Device detected: ${DEVICE}"
            break
        fi
        sleep 2
    done
    
    if [ -z "${DEVICE}" ]; then
        error_exit "Block device did not appear after 60 seconds"
    fi
fi

#=============================================================================
# 6. Mount Volume (Reverted to v11 logic)
#=============================================================================
log "🔍 Checking filesystem on ${DEVICE}..."
if [ -b "${DEVICE}p1" ]; then MOUNT_DEVICE="${DEVICE}p1"; elif [ -b "${DEVICE}1" ]; then MOUNT_DEVICE="${DEVICE}1"; else MOUNT_DEVICE="${DEVICE}"; fi

# Check FS
FS_TYPE=$(blkid -s TYPE -o value "${MOUNT_DEVICE}" 2>/dev/null || echo "")
if [ -z "${FS_TYPE}" ]; then
    log "⚠️  No filesystem detected, creating ext4..."
    mkfs.ext4 -F "${MOUNT_DEVICE}" || error_exit "Failed to create filesystem"
    FS_TYPE="ext4"
fi

UUID=$(blkid -s UUID -o value "${MOUNT_DEVICE}")
mkdir -p "${MOUNT_POINT}"

log "💾 Mounting volume..."
MOUNTED=false
do_mount() {
    local opts="$1"
    if [ -n "$opts" ]; then mount -t "${FS_TYPE:-ext4}" -o "$opts" "${MOUNT_DEVICE}" "${MOUNT_POINT}"; else mount -t "${FS_TYPE:-ext4}" "${MOUNT_DEVICE}" "${MOUNT_POINT}"; fi
}

if do_mount ""; then
    log "✅ Volume mounted successfully (Attempt 1)"
    MOUNTED=true
else
    log "⚠️  Attempt 1 failed. XFS detected? ${FS_TYPE}"
    if [ "${FS_TYPE}" == "xfs" ]; then
        if dmesg | grep -q "Filesystem has duplicate UUID"; then
            log "⚠️  Duplicate UUID detected. Attempting mount with 'nouuid'..."
            if do_mount "nouuid"; then
                log "✅ Mounted with 'nouuid' (Attempt 2)"
                MOUNTED=true
            fi
        fi
        if [ "$MOUNTED" = false ]; then
            log "🔄 Attempting repair..."
            xfs_repair -L "${MOUNT_DEVICE}" && do_mount "" && MOUNTED=true
        fi
    fi
fi

if [ "$MOUNTED" = false ]; then error_exit "FATAL: All mount attempts failed."; fi

# Configure fstab
FSTAB_OPTS="defaults,nofail"
if dmesg | tail -n 20 | grep -q "Filesystem has duplicate UUID"; then FSTAB_OPTS="defaults,nofail,nouuid"; fi
if ! grep -q "${UUID}" /etc/fstab; then echo "UUID=${UUID} ${MOUNT_POINT} ${FS_TYPE:-ext4} ${FSTAB_OPTS} 0 2" >> /etc/fstab; fi

#=============================================================================
# 7. Configure Docker
#=============================================================================
log "🐳 Configuring Docker Persistence..."
systemctl stop docker 2>/dev/null || true
mkdir -p "${DOCKER_ROOT}"
cat > /etc/docker/daemon.json <<DAEMON_EOF
{
  "data-root": "${DOCKER_ROOT}",
  "log-driver": "local",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
DAEMON_EOF
systemctl enable docker
systemctl start docker || error_exit "Failed to start Docker"

# Install Docker Compose
curl -L "https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-$(uname -s)-$(uname -m)" -o /usr/local/bin/docker-compose
chmod +x /usr/local/bin/docker-compose
usermod -aG docker ec2-user

#=============================================================================
# 8. Setup PROTECTED Spot Interrupt Handler
#=============================================================================
cat > /usr/local/bin/spot-handler.sh << 'SPOT_EOF'
#!/bin/bash
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
while true; do
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/spot/instance-action)
    if [ "$HTTP_CODE" == "200" ]; then
        echo "[$(date)] ⚠️  Spot interruption notice received!" >> /var/log/spot-handler.log
        cd /opt/lgtm-data && /usr/local/bin/docker-compose down --timeout 30
        break
    fi
    sleep 5
done
SPOT_EOF
chmod +x /usr/local/bin/spot-handler.sh

cat > /etc/systemd/system/spot-handler.service << 'SERVICE_EOF'
[Unit]
Description=EC2 Spot Instance Interruption Handler
After=docker.service
[Service]
Type=simple
ExecStart=/usr/local/bin/spot-handler.sh
Restart=always
User=root
[Install]
WantedBy=multi-user.target
SERVICE_EOF

systemctl daemon-reload
systemctl enable spot-handler.service
systemctl start spot-handler.service

#=============================================================================
# 9. COPY CONFIGURATION FILES (The S3 Part)
#=============================================================================
log "⚙️ Copying application configs..."
cd "${MOUNT_POINT}"

# Ensure directories exist
mkdir -p loki tempo prometheus otel-collector grafana/provisioning grafana/dashboards

# Copy files if they exist in script directory
if [ -f "${SCRIPT_DIR}/loki-config.yaml" ]; then cp "${SCRIPT_DIR}/loki-config.yaml" loki/loki-config.yml; fi
if [ -f "${SCRIPT_DIR}/tempo-config.yaml" ]; then cp "${SCRIPT_DIR}/tempo-config.yaml" tempo/tempo-config.yml; fi
if [ -f "${SCRIPT_DIR}/prometheus.yml" ]; then cp "${SCRIPT_DIR}/prometheus.yml" prometheus/prometheus.yml; fi
if [ -f "${SCRIPT_DIR}/otel-collector-config.yaml" ]; then cp "${SCRIPT_DIR}/otel-collector-config.yaml" otel-collector/otel-collector-config.yml; fi
if [ -f "${SCRIPT_DIR}/docker-compose.yml" ]; then cp "${SCRIPT_DIR}/docker-compose.yml" docker-compose.yml; fi

log "✅ Configurations copied"

#=============================================================================
# 10. Fix Permissions
#=============================================================================
log "🔧 Fixing Directory Permissions..."
cd "${MOUNT_POINT}"
chown ec2-user:ec2-user "${MOUNT_POINT}"
chown ec2-user:ec2-user -R loki/ tempo/ prometheus/ otel-collector/ docker-compose.yml 2>/dev/null || true
# Specific container UIDs
mkdir -p grafana-data prometheus-data loki-data tempo-data
chown -R 472:472 grafana-data
chown -R 65534:65534 prometheus-data
chown -R 10001:10001 loki-data
chown -R 10001:10001 tempo-data
log "✅ Permissions Fixed"

#=============================================================================
# 11. Start Services
#=============================================================================
if [ -f "docker-compose.yml" ]; then
    log "🚀 Starting Docker Compose..."
    /usr/local/bin/docker-compose up -d
else
    log "❌ docker-compose.yml not found in ${MOUNT_POINT}, cannot start services."
fi

exit 0
