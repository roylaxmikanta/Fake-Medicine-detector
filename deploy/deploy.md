# AWS Deployment — S3 + Lambda (serverless)

This guide deploys the Medicine Authenticity Checker as a serverless app:

```text
Browser -> S3 static website (index.html) -> Lambda Function URL -> Lambda (container)
        -> S3 uploads bucket (images + result JSON) -> JSON back to browser
```

Two S3 buckets are used:

| Bucket                     | Purpose              | Access  |
|----------------------------|----------------------|---------|
| `<name>-frontend`          | Static website (UI)  | Public  |
| `<name>-uploads`           | Images + results     | Private |

> Replace every `<YOUR_BUCKET_NAME>` / `<YOUR_...>` placeholder with your own value.
> Pick a globally unique bucket name (e.g. `pharmacheck-<yourname>-frontend`).

---

## 0. Prerequisites

- AWS account with permission to create S3, ECR, Lambda, IAM.
- AWS CLI v2 installed and configured (`aws configure`), **or** use the Console.
- Docker installed (to build the container image).
- Region used below: `us-east-1` (change to your nearest region if you like).

```bash
export AWS_REGION=ap-southeast-2
export BUCKET=pharmacheck-<yourname>      # used to build both bucket names
aws configure   # if not already configured
```

---

## 1. Create the two S3 buckets

### 1a. Frontend bucket (public static website)

Console: S3 -> Create bucket -> name `<BUCKET>-frontend` -> uncheck "Block all
public access" for this bucket -> Create.

Enable static website hosting: open the bucket -> Properties -> Static website
hosting -> Edit -> Enable, Index document `index.html` -> Save.

Attach the bucket policy (public read on this bucket only). Use
[`s3-frontend-bucket-policy.json`](s3-frontend-bucket-policy.json), replacing
`<YOUR_BUCKET_NAME>` with `$BUCKET`:

```bash
sed "s/<YOUR_BUCKET_NAME>/$BUCKET/g" deploy/s3-frontend-bucket-policy.json > /tmp/frontend-policy.json
aws s3api put-bucket-policy --bucket "$BUCKET-frontend" --policy file:///tmp/frontend-policy.json
```

### 1b. Uploads bucket (PRIVATE)

Console: S3 -> Create bucket -> name `<BUCKET>-uploads` -> **keep** "Block all
public access" ON -> Create. Do **not** attach any public policy.

```bash
aws s3api create-bucket --bucket "$BUCKET-uploads" --region "$AWS_REGION"
# keep all public access blocked (default)
```

---

## 2. Push the Lambda container image to ECR

Create the repo:

```bash
aws ecr create-repository --repository-name pharmacheck-lambda --region "$AWS_REGION" \
  || true   # ignore "already exists"
```

Log in, build, and push (from the repository root):

```bash
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin \
    <AWS_ACCOUNT_ID>.dkr.ecr.$AWS_REGION.amazonaws.com

docker build -f Dockerfile.lambda -t pharmacheck-lambda:latest .

docker tag pharmacheck-lambda:latest \
  <AWS_ACCOUNT_ID>.dkr.ecr.$AWS_REGION.amazonaws.com/pharmacheck-lambda:latest

docker push \
  <AWS_ACCOUNT_ID>.dkr.ecr.$AWS_REGION.amazonaws.com/pharmacheck-lambda:latest
```

> `<AWS_ACCOUNT_ID>` = your account id (shown in the Console top-right, or `aws sts get-caller-identity`).

---

## 3. IAM role for the Lambda function

Create a role with the least-privilege policy in
[`iam-policy.json`](iam-policy.json) (S3 uploads bucket + basic CloudWatch Logs).

Console: IAM -> Policies -> Create policy -> JSON -> paste
`iam-policy.json` (replace `<YOUR_BUCKET_NAME>` with `$BUCKET`) -> name
`pharmacheck-lambda-s3`.

Then IAM -> Roles -> Create role -> AWS Lambda -> attach the policy above plus
`AWSLambdaBasicExecutionRole` (or rely on the policy's logs statement) -> name
`pharmacheck-lambda-role`.

CLI alternative:

```bash
aws iam create-policy --policy-name pharmacheck-lambda-s3 \
  --policy-document file://<(sed "s/<YOUR_BUCKET_NAME>/$BUCKET/g" deploy/iam-policy.json)

aws iam create-role --role-name pharmacheck-lambda-role \
  --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}'

aws iam attach-role-policy --role-name pharmacheck-lambda-role \
  --policy-arn arn:aws:iam::<AWS_ACCOUNT_ID>:policy/pharmacheck-lambda-s3
```

---

## 4. Create the Lambda function (container image)

Console: Lambda -> Create function -> Container image -> reference the ECR image
URI -> name `pharmacheck`.

Settings:

- Memory: **2048–3008 MB**
- Timeout: **60 s**
- Ephemeral storage: **1024 MB**

Environment variables (Configuration -> Environment variables):

| Key             | Value                                   |
|-----------------|-----------------------------------------|
| `UPLOAD_BUCKET` | `<BUCKET>-uploads`                     |
| `GROQ_API_KEY`  | your Groq key (optional)                |
| `ALLOWED_ORIGIN`| `http://<BUCKET>-frontend.s3-website-<region>.amazonaws.com` (or `*` for testing) |

CLI alternative:

```bash
aws lambda create-function \
  --function-name pharmacheck \
  --package-type Image \
  --code ImageUri=<AWS_ACCOUNT_ID>.dkr.ecr.$AWS_REGION.amazonaws.com/pharmacheck-lambda:latest \
  --role arn:aws:iam::<AWS_ACCOUNT_ID>:role/pharmacheck-lambda-role \
  --memory-size 2048 \
  --timeout 60 \
  --ephemeral-storage Size=1024 \
  --environment "Variables={UPLOAD_BUCKET=$BUCKET-uploads,GROQ_API_KEY=<your-key>,ALLOWED_ORIGIN=*}"
```

---

## 5. Enable a Lambda Function URL

Console: Lambda -> `pharmacheck` -> Configuration -> Function URL -> Create ->
Auth type **NONE** -> enable CORS (allow all origins/methods for testing) ->
save. Copy the URL, e.g.
`https://<url-id>.lambda-url.us-east-1.on.aws`.

CLI alternative:

```bash
aws lambda create-function-url-config \
  --function-name pharmacheck \
  --auth-type NONE \
  --cors '{"AllowCredentials":false,"AllowOrigins":["*"],"AllowMethods":["*"],"AllowHeaders":["*"]}'
```

---

## 6. Configure and upload the frontend

Edit `api/static/index.html` and set the API base to your Function URL:

```js
const API_URL = "https://<url-id>.lambda-url.us-east-1.on.aws";
```

Upload the file to the frontend bucket:

```bash
aws s3 cp api/static/index.html "s3://$BUCKET-frontend/index.html" \
  --content-type text/html
```

Open the website endpoint (S3 -> frontend bucket -> Properties -> Static website
hosting -> Endpoint), e.g.
`http://<BUCKET>-frontend.s3-website.us-east-1.amazonaws.com`.

---

## 7. Test

```bash
# Health
curl https://<url-id>.lambda-url.us-east-1.on.aws/health

# Predict
curl -X POST "https://<url-id>.lambda-url.us-east-1.on.aws/predict" \
  -F "file=@data/Real/example.jpg"

# History (from S3)
curl "https://<url-id>.lambda-url.us-east-1.on.aws/history?limit=5"
```

---

## Troubleshooting

- **Cold start delay (first request slow):** the container loads PyTorch + the
  model at import. Keep memory at 2048+ MB and expect a few seconds on the first
  call; later calls are warm.
- **Timeouts:** raise the Lambda timeout (60 s) and memory. OCR + Groq can take
  several seconds.
- **CORS errors in the browser:** set `ALLOWED_ORIGIN` to the exact S3 website
  origin (or `*` for testing) and confirm the Function URL CORS allows the
  origin. Redeploy after changing env vars.
- **`tesseract not found` / OCR fails:** the image installs tesseract and sets
  `TESSDATA_PREFIX=/opt/tessdata`. If you rebuild on a different base, verify
  `tesseract --version` and that `eng.traineddata` exists in that path.
- **Lambda memory errors (Runtime.OutOfMemory):** increase memory to 3008 MB.
- **S3 access denied:** check the IAM policy resource ARNs match
  `<BUCKET>-uploads` and `<BUCKET>-uploads/*`.
- **History empty:** confirm `UPLOAD_BUCKET` is set and the role can
  `s3:ListBucket` + `s3:GetObject` on the uploads bucket.