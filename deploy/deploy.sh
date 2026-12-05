#!/usr/bin/env bash
# Optional automation for the S3 + Lambda deployment.
# Review every variable before running. Requires AWS CLI v2 and Docker.
# Usage:  BUCKET=pharmacheck-yourname GROQ_API_KEY=xxx ALLOWED_ORIGIN='*' ./deploy/deploy.sh
set -euo pipefail

: "${AWS_REGION:=ap-southeast-2}"
: "${BUCKET:?set BUCKET (globally unique, e.g. pharmacheck-yourname)}"
: "${GROQ_API_KEY:=}"
: "${ALLOWED_ORIGIN:=*}"
: "${ECR_REPO:=pharmacheck-lambda}"
: "${FN_NAME:=pharmacheck}"
: "${ROLE_NAME:=pharmacheck-lambda-role}"
: "${POLICY_NAME:=pharmacheck-lambda-s3}"

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
IMAGE_URI="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com/$ECR_REPO:latest"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

echo "== 1. Buckets =="
aws s3api create-bucket --bucket "$BUCKET-frontend" --region "$AWS_REGION" 2>/dev/null || true
sed "s/<YOUR_BUCKET_NAME>/$BUCKET/g" "$ROOT_DIR/deploy/s3-frontend-bucket-policy.json" > /tmp/fe.json
aws s3api put-bucket-policy --bucket "$BUCKET-frontend" --policy "file:///tmp/fe.json"
aws s3api create-bucket --bucket "$BUCKET-uploads" --region "$AWS_REGION" 2>/dev/null || true
aws s3api put-public-access-block --bucket "$BUCKET-uploads" \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "== 2. ECR build & push =="
aws ecr create-repository --repository-name "$ECR_REPO" --region "$AWS_REGION" 2>/dev/null || true
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
docker build -f "$ROOT_DIR/Dockerfile.lambda" -t "$ECR_REPO:latest" "$ROOT_DIR"
docker tag "$ECR_REPO:latest" "$IMAGE_URI"
docker push "$IMAGE_URI"

echo "== 3. IAM =="
sed "s/<YOUR_BUCKET_NAME>/$BUCKET/g" "$ROOT_DIR/deploy/iam-policy.json" > /tmp/iam.json
aws iam create-policy --policy-name "$POLICY_NAME" --policy-document file:///tmp/iam.json 2>/dev/null || true
aws iam create-role --role-name "$ROLE_NAME" \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}' 2>/dev/null || true
aws iam attach-role-policy --role-name "$ROLE_NAME" \
  --policy-arn "arn:aws:iam::$ACCOUNT_ID:policy/$POLICY_NAME" 2>/dev/null || true
# wait for role propagation
sleep 5

echo "== 4. Lambda function =="
aws lambda create-function \
  --function-name "$FN_NAME" \
  --package-type Image \
  --code "ImageUri=$IMAGE_URI" \
  --role "arn:aws:iam::$ACCOUNT_ID:role/$ROLE_NAME" \
  --memory-size 2048 \
  --timeout 60 \
  --ephemeral-storage Size=1024 \
  --environment "Variables={UPLOAD_BUCKET=$BUCKET-uploads,ALLOWED_ORIGIN=$ALLOWED_ORIGIN}" \
  --region "$AWS_REGION" 2>/dev/null \
  || aws lambda update-function-code --function-name "$FN_NAME" --image-uri "$IMAGE_URI" --region "$AWS_REGION"

echo "== 5. Function URL =="
aws lambda create-function-url-config --function-name "$FN_NAME" --auth-type NONE \
  --cors '{"AllowCredentials":false,"AllowOrigins":["*"],"AllowMethods":["*"],"AllowHeaders":["*"]}' \
  --region "$AWS_REGION" 2>/dev/null || true
aws lambda add-permission --function-name "$FN_NAME" --statement-id FunctionURLAllowPublic \
  --action lambda:InvokeFunctionUrl --principal '*' \
  --function-url-auth-type NONE --region "$AWS_REGION" 2>/dev/null || true

echo "== 6. Upload frontend =="
echo "Set API_URL in api/static/index.html to the Function URL, then:"
echo "  aws s3 cp api/static/index.html s3://$BUCKET-frontend/index.html --content-type text/html"
echo
echo "Done. Function URL:"
aws lambda list-function-url-configs --function-name "$FN_NAME" --region "$AWS_REGION" \
  --query 'FunctionUrlConfigs[0].FunctionUrl' --output text || true