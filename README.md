# aws-nuke-script

A safe, configurable AWS CLI script that deletes all non-default resources in a region.

> ⚠️ **Destructive operation.** Always run with `DRY_RUN=true` (the default) first to review what will be deleted before setting `DRY_RUN=false`.

---

## Features

- **Dry-run by default** — prints what would be deleted without touching anything
- **Exclusion list** — skip specific resources by name or ID
- **Skips AWS defaults** — never deletes default VPCs, AWS-managed roles, or system resources
- **Coloured output** — green = skipped, red = deleted, yellow = dry-run
- **Dependency-aware** — deletes in the correct order (empties S3 buckets before deleting, detaches IAM policies before deleting roles, deletes KB data sources before KB, etc.)
- **Covers all major services** — see table below

## Usage

```bash
git clone https://github.com/joyson-fernandes/aws-nuke-script.git
cd aws-nuke-script
chmod +x aws-cleanup.sh

# Step 1 — always run dry-run first and review the output
./aws-cleanup.sh

# Step 2 — edit EXCLUDE_NAMES at the top of the script
# Step 3 — run for real
DRY_RUN=false ./aws-cleanup.sh
```

## Configuration

Edit the variables at the top of `aws-cleanup.sh`:

```bash
REGION="eu-west-2"            # Target region
DRY_RUN=true                  # Set to false to actually delete

EXCLUDE_NAMES=(               # Never delete these (name or ID)
  "my-terraform-state-bucket"
  "prod-lambda-function"
)
```

## Services Covered

| Service | What is deleted |
|---------|----------------|
| Lambda | All functions not in EXCLUDE list |
| API Gateway | All HTTP APIs (v2) and REST APIs (v1) |
| Cognito | All User Pools |
| RDS / Aurora | All clusters and standalone instances |
| DynamoDB | All tables |
| S3 | All buckets — empties all versions and delete markers first |
| Bedrock Guardrails | All guardrails |
| Bedrock Prompt Management | All prompts |
| Bedrock Knowledge Bases | Data sources first, then Knowledge Bases |
| Secrets Manager | All secrets (7-day recovery window) |
| CloudWatch Logs | All log groups |
| ECR | All repositories (forced, including images) |
| VPC | All non-default VPCs and attached subnets, route tables, SGs, IGWs, NAT GWs |
| IAM | Custom roles and customer-managed policies (skips AWS service-linked and managed) |

## Safety Rules

The script **never** deletes:
- Default VPC and its attached subnets, route tables, security groups, internet gateways
- AWS-managed IAM policies (`arn:aws:iam::aws:policy/*`)
- AWS service-linked IAM roles (`/aws-service-role/` path)
- AWS reserved IAM roles (`/aws-reserved/` path)
- RDS-managed Secrets Manager secrets (`rds!*` prefix)
- Anything matching a name or ID in your `EXCLUDE_NAMES` list

## ⚠️ Important Notes

1. **IAM is global** — IAM roles and policies span all regions. If you have roles used by resources in other regions, add them to EXCLUDE_NAMES.
2. **S3 is global** — The script deletes all S3 buckets regardless of region. Add your Terraform state bucket and any critical buckets to EXCLUDE_NAMES.
3. **Run dry-run first** — Always. The output tells you exactly what will be deleted.
4. **KMS keys** — Not deleted by this script. CMKs go into PendingDeletion automatically when associated resources are deleted.
5. **Some resources need time** — NAT Gateways take a few minutes to delete; Aurora clusters may take 3-5 minutes. The script continues without waiting.
