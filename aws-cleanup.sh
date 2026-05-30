#!/usr/bin/env bash
# =============================================================================
# aws-cleanup.sh — Delete all non-default AWS resources in a region
#
# USAGE:
#   ./aws-cleanup.sh               # Dry-run (default) — lists what would be deleted
#   DRY_RUN=false ./aws-cleanup.sh # Actually delete everything
#
# SAFETY:
#   - DRY_RUN=true is the default. Nothing is deleted unless you set DRY_RUN=false.
#   - Add resource names/IDs to EXCLUDE_NAMES to protect specific resources.
#   - Default VPC and AWS-managed resources are always skipped.
# =============================================================================

# -u = error on unset variables. No -e or pipefail — we handle errors manually
# so that empty AWS responses or missing services don't abort the whole script.
set -uo pipefail

# =============================================================================
# CONFIGURATION — edit these before running
# =============================================================================
REGION="${AWS_REGION:-eu-west-2}"
DRY_RUN="${DRY_RUN:-true}"

# Resource names or IDs to NEVER delete.
# Add your Terraform state bucket, production resources, etc.
EXCLUDE_NAMES=(
  # "my-terraform-state-bucket"
  # "prod-lambda-function"
  # "critical-iam-role"
)

# =============================================================================
# COLOURS
# =============================================================================
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# =============================================================================
# HELPERS
# =============================================================================
log()         { echo -e "${BLUE}[INFO]${NC}    $*"; }
log_skip()    { echo -e "${GREEN}[SKIP]${NC}    $*"; }
log_delete()  { echo -e "${RED}[DELETE]${NC}  $*"; }
log_dryrun()  { echo -e "${YELLOW}[DRY-RUN]${NC} Would delete: $*"; }
log_section() { echo -e "\n${BOLD}${CYAN}== $* ==${NC}"; }
err()         { echo -e "${RED}[ERROR]${NC}   $*" >&2; }

# Use temp files for counters — subshells (pipes) cannot update parent variables
DELETED_FILE=$(mktemp)
SKIPPED_FILE=$(mktemp)
echo 0 > "$DELETED_FILE"
echo 0 > "$SKIPPED_FILE"

inc_deleted() { echo $(( $(cat "$DELETED_FILE") + 1 )) > "$DELETED_FILE"; }
inc_skipped() { echo $(( $(cat "$SKIPPED_FILE") + 1 )) > "$SKIPPED_FILE"; }

cleanup_temps() { rm -f "$DELETED_FILE" "$SKIPPED_FILE"; }
trap cleanup_temps EXIT

do_delete() {
  local description="$1"; shift
  if [[ "$DRY_RUN" == "true" ]]; then
    log_dryrun "$description"
  else
    log_delete "$description"
    if "$@" 2>/dev/null; then
      inc_deleted
    else
      err "Failed: $description"
    fi
  fi
}

is_excluded() {
  local name="$1"
  for excluded in "${EXCLUDE_NAMES[@]:-}"; do
    [[ "$name" == "$excluded" ]] && return 0
  done
  return 1
}

# Parse JSON [{a: id, b: name}] -> "id name" lines, written to a temp file
# Using temp files avoids the subshell-variable issue with pipe | while loops
list_resources() {
  # $1 = AWS CLI command output (JSON string)
  echo "$1" | python3 -c "
import json,sys
try:
  data=json.load(sys.stdin)
  for item in data:
    keys=list(item.keys())
    k0=str(item.get(keys[0]) or '').strip()
    k1=str(item.get(keys[1]) or 'unnamed').strip()
    if k0: print(k0+'\t'+k1)
except: pass
" 2>/dev/null || true
}

# =============================================================================
# PRE-FLIGHT
# =============================================================================
echo ""
echo -e "${BOLD}=== AWS Account Cleanup Script ===${NC}"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "unknown")
echo -e "Account  : ${CYAN}${ACCOUNT_ID}${NC}"
echo -e "Region   : ${CYAN}${REGION}${NC}"

if [[ "$DRY_RUN" == "true" ]]; then
  echo -e "Mode     : ${YELLOW}DRY-RUN -- nothing will be deleted${NC}"
else
  echo -e "Mode     : ${RED}${BOLD}LIVE -- resources will be permanently deleted${NC}"
  echo ""
  echo -e "${RED}${BOLD}WARNING: This will permanently delete AWS resources.${NC}"
  echo -e "${RED}This action CANNOT be undone.${NC}"
  echo ""
  read -r -p "Type exactly 'yes I want to delete everything' to confirm: " confirm
  if [[ "$confirm" != "yes I want to delete everything" ]]; then
    echo "Aborted."; exit 0
  fi
fi
echo ""

# =============================================================================
# LAMBDA
# =============================================================================
log_section "Lambda Functions"

LAMBDA_JSON=$(aws lambda list-functions --region "$REGION" \
  --query 'Functions[].FunctionName' --output text 2>/dev/null || echo "")

for fn in $LAMBDA_JSON; do
  [[ -z "$fn" ]] && continue
  if is_excluded "$fn"; then
    log_skip "Lambda: $fn (excluded)"; inc_skipped; continue
  fi
  do_delete "Lambda function: $fn" \
    aws lambda delete-function --function-name "$fn" --region "$REGION"
done

# =============================================================================
# API GATEWAY v2 (HTTP APIs)
# =============================================================================
log_section "API Gateway HTTP APIs (v2)"

APIGW2_JSON=$(aws apigatewayv2 list-apis --region "$REGION" \
  --query 'Items[].{a:ApiId,b:Name}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r api_id api_name; do
  [[ -z "$api_id" ]] && continue
  if is_excluded "$api_name" || is_excluded "$api_id"; then
    log_skip "HTTP API: $api_name ($api_id) (excluded)"; inc_skipped; continue
  fi
  do_delete "HTTP API: $api_name ($api_id)" \
    aws apigatewayv2 delete-api --api-id "$api_id" --region "$REGION"
done < <(list_resources "$APIGW2_JSON")

# =============================================================================
# API GATEWAY v1 (REST APIs)
# =============================================================================
log_section "API Gateway REST APIs (v1)"

APIGW1_JSON=$(aws apigateway get-rest-apis --region "$REGION" \
  --query 'items[].{a:id,b:name}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r api_id api_name; do
  [[ -z "$api_id" ]] && continue
  if is_excluded "$api_name" || is_excluded "$api_id"; then
    log_skip "REST API: $api_name ($api_id) (excluded)"; inc_skipped; continue
  fi
  do_delete "REST API: $api_name ($api_id)" \
    aws apigateway delete-rest-api --rest-api-id "$api_id" --region "$REGION"
done < <(list_resources "$APIGW1_JSON")

# =============================================================================
# COGNITO
# =============================================================================
log_section "Cognito User Pools"

COGNITO_JSON=$(aws cognito-idp list-user-pools --max-results 60 --region "$REGION" \
  --query 'UserPools[].{a:Id,b:Name}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r pool_id pool_name; do
  [[ -z "$pool_id" ]] && continue
  if is_excluded "$pool_name" || is_excluded "$pool_id"; then
    log_skip "User Pool: $pool_name ($pool_id) (excluded)"; inc_skipped; continue
  fi
  do_delete "Cognito User Pool: $pool_name ($pool_id)" \
    aws cognito-idp delete-user-pool --user-pool-id "$pool_id" --region "$REGION"
done < <(list_resources "$COGNITO_JSON")

# =============================================================================
# RDS / AURORA
# =============================================================================
log_section "Aurora Clusters"

CLUSTERS=$(aws rds describe-db-clusters --region "$REGION" \
  --query 'DBClusters[].DBClusterIdentifier' --output text 2>/dev/null || echo "")

for cluster in $CLUSTERS; do
  [[ -z "$cluster" ]] && continue
  if is_excluded "$cluster"; then
    log_skip "Aurora cluster: $cluster (excluded)"; inc_skipped; continue
  fi
  INSTANCES=$(aws rds describe-db-instances --region "$REGION" \
    --query "DBInstances[?DBClusterIdentifier=='${cluster}'].DBInstanceIdentifier" \
    --output text 2>/dev/null || echo "")
  for instance in $INSTANCES; do
    [[ -z "$instance" ]] && continue
    do_delete "RDS instance: $instance" \
      aws rds delete-db-instance \
        --db-instance-identifier "$instance" \
        --skip-final-snapshot --region "$REGION"
  done
  do_delete "Aurora cluster: $cluster" \
    aws rds delete-db-cluster \
      --db-cluster-identifier "$cluster" \
      --skip-final-snapshot --region "$REGION"
done

log_section "RDS Standalone Instances"

STANDALONE=$(aws rds describe-db-instances --region "$REGION" \
  --query 'DBInstances[?!DBClusterIdentifier].DBInstanceIdentifier' \
  --output text 2>/dev/null || echo "")

for instance in $STANDALONE; do
  [[ -z "$instance" ]] && continue
  if is_excluded "$instance"; then
    log_skip "RDS: $instance (excluded)"; inc_skipped; continue
  fi
  do_delete "RDS instance: $instance" \
    aws rds delete-db-instance \
      --db-instance-identifier "$instance" \
      --skip-final-snapshot --region "$REGION"
done

# =============================================================================
# DYNAMODB
# =============================================================================
log_section "DynamoDB Tables"

TABLES=$(aws dynamodb list-tables --region "$REGION" \
  --query 'TableNames[]' --output text 2>/dev/null || echo "")

for table in $TABLES; do
  [[ -z "$table" ]] && continue
  if is_excluded "$table"; then
    log_skip "DynamoDB: $table (excluded)"; inc_skipped; continue
  fi
  do_delete "DynamoDB table: $table" \
    aws dynamodb delete-table --table-name "$table" --region "$REGION"
done

# =============================================================================
# S3 — global (all buckets in the account)
# Add your Terraform state bucket to EXCLUDE_NAMES before running.
# =============================================================================
log_section "S3 Buckets (global -- add Terraform state bucket to EXCLUDE_NAMES)"

BUCKETS=$(aws s3api list-buckets --query 'Buckets[].Name' \
  --output text 2>/dev/null || echo "")

for bucket in $BUCKETS; do
  [[ -z "$bucket" ]] && continue
  if is_excluded "$bucket"; then
    log_skip "S3: $bucket (excluded)"; inc_skipped; continue
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_dryrun "S3 bucket: s3://$bucket (would empty all versions then delete)"
    continue
  fi
  log_delete "S3: s3://$bucket -- emptying versions..."
  # Remove all versioned objects and delete markers
  python3 - "$bucket" 2>/dev/null <<'PYEOF' || true
import boto3, sys
s3 = boto3.client('s3')
bucket = sys.argv[1]
paginator = s3.get_paginator('list_object_versions')
try:
    for page in paginator.paginate(Bucket=bucket):
        objects = []
        for v in page.get('Versions', []):
            objects.append({'Key': v['Key'], 'VersionId': v['VersionId']})
        for m in page.get('DeleteMarkers', []):
            objects.append({'Key': m['Key'], 'VersionId': m['VersionId']})
        if objects:
            s3.delete_objects(Bucket=bucket, Delete={'Objects': objects, 'Quiet': True})
except Exception as e:
    print(f"  Note: {e}", file=sys.stderr)
PYEOF
  aws s3 rm "s3://$bucket" --recursive 2>/dev/null || true
  if aws s3api delete-bucket --bucket "$bucket" 2>/dev/null; then
    log_delete "Deleted: s3://$bucket"; inc_deleted
  else
    err "Could not delete s3://$bucket"
  fi
done

# =============================================================================
# BEDROCK -- Guardrails
# =============================================================================
log_section "Bedrock Guardrails"

GUARDRAILS_JSON=$(aws bedrock list-guardrails --region "$REGION" \
  --query 'guardrails[].{a:id,b:name}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r g_id g_name; do
  [[ -z "$g_id" ]] && continue
  if is_excluded "$g_name" || is_excluded "$g_id"; then
    log_skip "Guardrail: $g_name ($g_id) (excluded)"; inc_skipped; continue
  fi
  do_delete "Bedrock Guardrail: $g_name ($g_id)" \
    aws bedrock delete-guardrail --guardrail-identifier "$g_id" --region "$REGION"
done < <(list_resources "$GUARDRAILS_JSON")

# =============================================================================
# BEDROCK -- Prompt Management
# =============================================================================
log_section "Bedrock Prompt Management"

PROMPTS_JSON=$(aws bedrock-agent list-prompts --region "$REGION" \
  --query 'promptSummaries[].{a:id,b:name}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r p_id p_name; do
  [[ -z "$p_id" ]] && continue
  if is_excluded "$p_name" || is_excluded "$p_id"; then
    log_skip "Prompt: $p_name ($p_id) (excluded)"; inc_skipped; continue
  fi
  do_delete "Bedrock Prompt: $p_name ($p_id)" \
    aws bedrock-agent delete-prompt --prompt-identifier "$p_id" --region "$REGION"
done < <(list_resources "$PROMPTS_JSON")

# =============================================================================
# BEDROCK -- Knowledge Bases
# =============================================================================
log_section "Bedrock Knowledge Bases"

KBS_JSON=$(aws bedrock-agent list-knowledge-bases --region "$REGION" \
  --query 'knowledgeBaseSummaries[].{a:knowledgeBaseId,b:name}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r kb_id kb_name; do
  [[ -z "$kb_id" ]] && continue
  if is_excluded "$kb_name" || is_excluded "$kb_id"; then
    log_skip "KB: $kb_name ($kb_id) (excluded)"; inc_skipped; continue
  fi
  DS_IDS=$(aws bedrock-agent list-data-sources \
    --knowledge-base-id "$kb_id" --region "$REGION" \
    --query 'dataSourceSummaries[].dataSourceId' \
    --output text 2>/dev/null || echo "")
  for ds_id in $DS_IDS; do
    [[ -z "$ds_id" ]] && continue
    do_delete "KB data source: $ds_id (KB: $kb_id)" \
      aws bedrock-agent delete-data-source \
        --knowledge-base-id "$kb_id" --data-source-id "$ds_id" --region "$REGION"
  done
  do_delete "Bedrock Knowledge Base: $kb_name ($kb_id)" \
    aws bedrock-agent delete-knowledge-base --knowledge-base-id "$kb_id" --region "$REGION"
done < <(list_resources "$KBS_JSON")

# =============================================================================
# SECRETS MANAGER
# =============================================================================
log_section "Secrets Manager"

SECRETS_JSON=$(aws secretsmanager list-secrets --region "$REGION" \
  --query 'SecretList[].{a:ARN,b:Name}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r s_arn s_name; do
  [[ -z "$s_arn" ]] && continue
  if [[ "$s_name" == rds!* ]]; then
    log_skip "Secret: $s_name (RDS-managed, deleted with cluster)"; inc_skipped; continue
  fi
  if is_excluded "$s_name"; then
    log_skip "Secret: $s_name (excluded)"; inc_skipped; continue
  fi
  do_delete "Secret: $s_name" \
    aws secretsmanager delete-secret \
      --secret-id "$s_arn" --recovery-window-in-days 7 --region "$REGION"
done < <(list_resources "$SECRETS_JSON")

# =============================================================================
# CLOUDWATCH LOG GROUPS
# =============================================================================
log_section "CloudWatch Log Groups"

LOG_GROUPS=$(aws logs describe-log-groups --region "$REGION" \
  --query 'logGroups[].logGroupName' --output text 2>/dev/null || echo "")

for lg in $LOG_GROUPS; do
  [[ -z "$lg" ]] && continue
  if is_excluded "$lg"; then
    log_skip "Log group: $lg (excluded)"; inc_skipped; continue
  fi
  do_delete "Log group: $lg" \
    aws logs delete-log-group --log-group-name "$lg" --region "$REGION"
done

# =============================================================================
# ECR REPOSITORIES
# =============================================================================
log_section "ECR Repositories"

REPOS=$(aws ecr describe-repositories --region "$REGION" \
  --query 'repositories[].repositoryName' --output text 2>/dev/null || echo "")

for repo in $REPOS; do
  [[ -z "$repo" ]] && continue
  if is_excluded "$repo"; then
    log_skip "ECR: $repo (excluded)"; inc_skipped; continue
  fi
  do_delete "ECR repository: $repo" \
    aws ecr delete-repository --repository-name "$repo" --force --region "$REGION"
done

# =============================================================================
# VPC ENDPOINTS (non-default VPCs only)
# =============================================================================
log_section "VPC Endpoints"

DEFAULT_VPC=$(aws ec2 describe-vpcs --region "$REGION" \
  --filters Name=isDefault,Values=true \
  --query 'Vpcs[0].VpcId' --output text 2>/dev/null || echo "")

VPC_ENDPOINTS=$(aws ec2 describe-vpc-endpoints --region "$REGION" \
  --query "VpcEndpoints[?VpcId!='${DEFAULT_VPC}' && State!='deleted'].VpcEndpointId" \
  --output text 2>/dev/null || echo "")

for ep_id in $VPC_ENDPOINTS; do
  [[ -z "$ep_id" ]] && continue
  if is_excluded "$ep_id"; then
    log_skip "VPC endpoint: $ep_id (excluded)"; inc_skipped; continue
  fi
  do_delete "VPC endpoint: $ep_id" \
    aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$ep_id" --region "$REGION"
done

# =============================================================================
# NON-DEFAULT VPCs (delete sub-resources first, then VPC)
# =============================================================================
log_section "Non-Default VPCs"

VPCS_JSON=$(aws ec2 describe-vpcs --region "$REGION" \
  --filters Name=isDefault,Values=false \
  --query 'Vpcs[].{a:VpcId,b:Tags[?Key==`Name`].Value|[0]}' \
  --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r vpc_id vpc_name; do
  [[ -z "$vpc_id" ]] && continue
  if is_excluded "$vpc_name" || is_excluded "$vpc_id"; then
    log_skip "VPC: $vpc_name ($vpc_id) (excluded)"; inc_skipped; continue
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_dryrun "VPC: $vpc_name ($vpc_id) + subnets, route tables, SGs, IGWs, NAT GWs"
    continue
  fi
  log "Processing VPC: $vpc_name ($vpc_id)"

  # NAT Gateways
  for nat in $(aws ec2 describe-nat-gateways --region "$REGION" \
    --filter "Name=vpc-id,Values=$vpc_id" \
    --query 'NatGateways[?State!=`deleted`].NatGatewayId' \
    --output text 2>/dev/null || echo ""); do
    [[ -z "$nat" ]] && continue
    log_delete "NAT Gateway: $nat"
    aws ec2 delete-nat-gateway --nat-gateway-id "$nat" --region "$REGION" 2>/dev/null || true
    inc_deleted
  done

  # Internet Gateways
  for igw in $(aws ec2 describe-internet-gateways --region "$REGION" \
    --filters "Name=attachment.vpc-id,Values=$vpc_id" \
    --query 'InternetGateways[].InternetGatewayId' \
    --output text 2>/dev/null || echo ""); do
    [[ -z "$igw" ]] && continue
    log_delete "IGW: $igw"
    aws ec2 detach-internet-gateway --internet-gateway-id "$igw" --vpc-id "$vpc_id" --region "$REGION" 2>/dev/null || true
    aws ec2 delete-internet-gateway --internet-gateway-id "$igw" --region "$REGION" 2>/dev/null || true
    inc_deleted
  done

  # Subnets
  for subnet in $(aws ec2 describe-subnets --region "$REGION" \
    --filters "Name=vpc-id,Values=$vpc_id" \
    --query 'Subnets[].SubnetId' --output text 2>/dev/null || echo ""); do
    [[ -z "$subnet" ]] && continue
    log_delete "Subnet: $subnet"
    aws ec2 delete-subnet --subnet-id "$subnet" --region "$REGION" 2>/dev/null || true
    inc_deleted
  done

  # Route tables (skip main route table)
  for rt in $(aws ec2 describe-route-tables --region "$REGION" \
    --filters "Name=vpc-id,Values=$vpc_id" \
    --query 'RouteTables[?!Associations[?Main==`true`]].RouteTableId' \
    --output text 2>/dev/null || echo ""); do
    [[ -z "$rt" ]] && continue
    log_delete "Route table: $rt"
    aws ec2 delete-route-table --route-table-id "$rt" --region "$REGION" 2>/dev/null || true
    inc_deleted
  done

  # Security groups (skip default SG)
  for sg in $(aws ec2 describe-security-groups --region "$REGION" \
    --filters "Name=vpc-id,Values=$vpc_id" \
    --query 'SecurityGroups[?GroupName!=`default`].GroupId' \
    --output text 2>/dev/null || echo ""); do
    [[ -z "$sg" ]] && continue
    log_delete "Security group: $sg"
    aws ec2 delete-security-group --group-id "$sg" --region "$REGION" 2>/dev/null || true
    inc_deleted
  done

  log_delete "VPC: $vpc_name ($vpc_id)"
  if aws ec2 delete-vpc --vpc-id "$vpc_id" --region "$REGION" 2>/dev/null; then
    inc_deleted
  else
    err "Could not delete VPC $vpc_id — may still have dependencies"
  fi

done < <(list_resources "$VPCS_JSON")

# =============================================================================
# IAM ROLES — custom only (global, not region-scoped)
# =============================================================================
log_section "IAM Roles (custom only -- skips AWS service-linked)"

ROLES_JSON=$(aws iam list-roles \
  --query 'Roles[].{a:RoleName,b:Path}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r role_name role_path; do
  [[ -z "$role_name" ]] && continue
  # Skip all AWS-managed and service-linked roles
  if [[ "$role_path" == "/aws-service-role/"* ]] || \
     [[ "$role_path" == "/aws-reserved/"* ]] || \
     [[ "$role_name" == AWSServiceRole* ]]; then
    log_skip "IAM role: $role_name (AWS-managed)"; inc_skipped; continue
  fi
  if is_excluded "$role_name"; then
    log_skip "IAM role: $role_name (excluded)"; inc_skipped; continue
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_dryrun "IAM role: $role_name (would detach policies, delete inline, then delete role)"
    continue
  fi
  # Detach all managed policies
  for p_arn in $(aws iam list-attached-role-policies --role-name "$role_name" \
    --query 'AttachedPolicies[].PolicyArn' --output text 2>/dev/null || echo ""); do
    [[ -z "$p_arn" ]] && continue
    aws iam detach-role-policy --role-name "$role_name" --policy-arn "$p_arn" 2>/dev/null || true
  done
  # Delete inline policies
  for p_name in $(aws iam list-role-policies --role-name "$role_name" \
    --query 'PolicyNames[]' --output text 2>/dev/null || echo ""); do
    [[ -z "$p_name" ]] && continue
    aws iam delete-role-policy --role-name "$role_name" --policy-name "$p_name" 2>/dev/null || true
  done
  # Remove from instance profiles
  for profile in $(aws iam list-instance-profiles-for-role --role-name "$role_name" \
    --query 'InstanceProfiles[].InstanceProfileName' --output text 2>/dev/null || echo ""); do
    [[ -z "$profile" ]] && continue
    aws iam remove-role-from-instance-profile \
      --instance-profile-name "$profile" --role-name "$role_name" 2>/dev/null || true
  done
  if aws iam delete-role --role-name "$role_name" 2>/dev/null; then
    log_delete "IAM role deleted: $role_name"; inc_deleted
  else
    err "Could not delete role: $role_name"
  fi
done < <(list_resources "$ROLES_JSON")

# =============================================================================
# IAM CUSTOMER-MANAGED POLICIES (global)
# =============================================================================
log_section "IAM Customer-Managed Policies"

POLICIES_JSON=$(aws iam list-policies --scope Local \
  --query 'Policies[].{a:Arn,b:PolicyName}' --output json 2>/dev/null || echo "[]")

while IFS=$'\t' read -r p_arn p_name; do
  [[ -z "$p_arn" ]] && continue
  if is_excluded "$p_name"; then
    log_skip "IAM policy: $p_name (excluded)"; inc_skipped; continue
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    log_dryrun "IAM policy: $p_name"; continue
  fi
  # Detach from all roles
  for r in $(aws iam list-entities-for-policy --policy-arn "$p_arn" \
    --query 'PolicyRoles[].RoleName' --output text 2>/dev/null || echo ""); do
    [[ -z "$r" ]] && continue
    aws iam detach-role-policy --role-name "$r" --policy-arn "$p_arn" 2>/dev/null || true
  done
  # Delete non-default versions
  for ver in $(aws iam list-policy-versions --policy-arn "$p_arn" \
    --query 'Versions[?!IsDefaultVersion].VersionId' --output text 2>/dev/null || echo ""); do
    [[ -z "$ver" ]] && continue
    aws iam delete-policy-version --policy-arn "$p_arn" --version-id "$ver" 2>/dev/null || true
  done
  if aws iam delete-policy --policy-arn "$p_arn" 2>/dev/null; then
    log_delete "IAM policy deleted: $p_name"; inc_deleted
  else
    err "Could not delete policy: $p_name"
  fi
done < <(list_resources "$POLICIES_JSON")

# =============================================================================
# SUMMARY
# =============================================================================
DELETED_COUNT=$(cat "$DELETED_FILE")
SKIPPED_COUNT=$(cat "$SKIPPED_FILE")

echo ""
echo -e "${BOLD}=== Summary ===${NC}"
if [[ "$DRY_RUN" == "true" ]]; then
  echo -e "${YELLOW}Dry-run mode -- nothing was deleted.${NC}"
  echo -e "Run with ${BOLD}DRY_RUN=false ./aws-cleanup.sh${NC} to perform actual cleanup."
else
  echo -e "${RED}Deleted : ${DELETED_COUNT} resources${NC}"
fi
echo -e "${GREEN}Skipped : ${SKIPPED_COUNT} resources (excluded or AWS-managed)${NC}"
echo ""
