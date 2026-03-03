#!/usr/bin/env bash

# Test: DuckDB hive-style partitioned reads/writes against versitygw
#
# Hive partitioning uses paths like: year=2024/month=01/data.parquet
# The "=" in the path may cause AWS SigV4 signature issues if the
# gateway handles URL encoding of "=" (%3D) differently from the client.
#
# Usage:
#   ./tests/test_duckdb_hive.sh
#
# Prerequisites:
#   - versitygw binary built (make build)
#   - duckdb CLI installed (brew install duckdb / or downloaded)
#   - aws CLI installed
#
# Environment variables (with defaults):
#   VERSITY_EXE     - path to versitygw binary (default: ./versitygw)
#   DUCKDB_EXE      - path to duckdb binary (default: duckdb)
#   PORT            - port for versitygw (default: 7070)
#   AWS_ACCESS_KEY  - S3 access key (default: testuser)
#   AWS_SECRET_KEY  - S3 secret key (default: testpassword)

set -euo pipefail

VERSITY_EXE="${VERSITY_EXE:-./versitygw}"
DUCKDB_EXE="${DUCKDB_EXE:-duckdb}"
PORT="${PORT:-7070}"
ACCESS_KEY="${AWS_ACCESS_KEY:-testuser}"
SECRET_KEY="${AWS_SECRET_KEY:-testpassword}"
REGION="us-east-1"
ENDPOINT="http://127.0.0.1:${PORT}"
BUCKET="duckdb-hive-test"
LOCAL_FOLDER=""
GW_PID=""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

pass_count=0
fail_count=0

cleanup() {
  if [ -n "$GW_PID" ] && kill -0 "$GW_PID" 2>/dev/null; then
    echo "Stopping versitygw (PID $GW_PID)..."
    kill "$GW_PID" 2>/dev/null || true
    wait "$GW_PID" 2>/dev/null || true
  fi
  if [ -n "$LOCAL_FOLDER" ] && [ -d "$LOCAL_FOLDER" ]; then
    rm -rf "$LOCAL_FOLDER"
  fi
}
trap cleanup EXIT

log_pass() {
  echo -e "${GREEN}PASS${NC}: $1"
  pass_count=$((pass_count + 1))
}

log_fail() {
  echo -e "${RED}FAIL${NC}: $1"
  fail_count=$((fail_count + 1))
}

log_info() {
  echo -e "${YELLOW}INFO${NC}: $1"
}

# --- Preflight checks ---
echo "=== DuckDB Hive Partitioning Test ==="
echo ""

if [ ! -x "$VERSITY_EXE" ]; then
  echo "Building versitygw..."
  make build
fi

if ! command -v "$DUCKDB_EXE" &>/dev/null; then
  echo "ERROR: duckdb not found. Install with: brew install duckdb"
  exit 1
fi

if ! command -v aws &>/dev/null; then
  echo "ERROR: aws CLI not found."
  exit 1
fi

echo "duckdb version: $($DUCKDB_EXE --version)"
echo ""

# --- Start versitygw ---
LOCAL_FOLDER=$(mktemp -d)
IAM_DIR=$(mktemp -d)

log_info "Starting versitygw on port $PORT (posix backend: $LOCAL_FOLDER)"

"$VERSITY_EXE" \
  --access="$ACCESS_KEY" \
  --secret="$SECRET_KEY" \
  --region="$REGION" \
  --port=":$PORT" \
  --iam-dir="$IAM_DIR" \
  posix "$LOCAL_FOLDER" &
GW_PID=$!
sleep 2

if ! kill -0 "$GW_PID" 2>/dev/null; then
  echo "ERROR: versitygw failed to start"
  exit 1
fi
log_info "versitygw started (PID $GW_PID)"

# --- Configure AWS CLI ---
export AWS_ACCESS_KEY_ID="$ACCESS_KEY"
export AWS_SECRET_ACCESS_KEY="$SECRET_KEY"
export AWS_DEFAULT_REGION="$REGION"
export AWS_ENDPOINT_URL="$ENDPOINT"

# --- Create test bucket ---
log_info "Creating bucket: $BUCKET"
aws s3 mb "s3://${BUCKET}" --endpoint-url "$ENDPOINT" 2>&1 || true

# ============================================================
# Test 1: Put object with "=" in key using aws cli
# ============================================================
log_info "--- Test 1: aws s3api put-object with = in key ---"
tmpput=$(mktemp)
echo "hello" > "$tmpput"
aws s3api put-object \
  --bucket "$BUCKET" \
  --key "year=2024/month=01/data.txt" \
  --body "$tmpput" \
  --endpoint-url "$ENDPOINT" 2>&1 && \
  log_pass "put-object with = in key" || \
  log_fail "put-object with = in key"

# Test 1b: Get it back
tmpget=$(mktemp)
aws s3api get-object \
  --bucket "$BUCKET" \
  --key "year=2024/month=01/data.txt" \
  --endpoint-url "$ENDPOINT" \
  "$tmpget" 2>/dev/null && \
  log_pass "get-object with = in key" || \
  log_fail "get-object with = in key"
rm -f "$tmpput" "$tmpget"

# Test 1c: List objects with prefix containing =
aws s3api list-objects-v2 \
  --bucket "$BUCKET" \
  --prefix "year=2024/" \
  --endpoint-url "$ENDPOINT" 2>&1 | grep -q "data.txt" && \
  log_pass "list-objects with = in prefix" || \
  log_fail "list-objects with = in prefix"

# ============================================================
# Test 2: DuckDB write hive-partitioned parquet
# ============================================================
log_info "--- Test 2: DuckDB COPY ... PARTITION_BY (hive-style write) ---"

$DUCKDB_EXE -c "
INSTALL httpfs;
LOAD httpfs;
SET s3_endpoint='127.0.0.1:${PORT}';
SET s3_access_key_id='${ACCESS_KEY}';
SET s3_secret_access_key='${SECRET_KEY}';
SET s3_region='${REGION}';
SET s3_use_ssl=false;
SET s3_url_style='path';

CREATE TABLE sample AS
  SELECT
    i AS id,
    CASE WHEN i % 2 = 0 THEN 'A' ELSE 'B' END AS category,
    2024 + (i % 2) AS year,
    (i % 12) + 1 AS month,
    random() AS value
  FROM range(100) t(i);

COPY sample TO 's3://${BUCKET}/hive_test/'
  (FORMAT PARQUET, PARTITION_BY (year, month));
" 2>&1 && \
  log_pass "DuckDB hive-partitioned write" || \
  log_fail "DuckDB hive-partitioned write"

# Verify the files were written with hive-style paths
log_info "Checking written files..."
file_list=$(aws s3 ls "s3://${BUCKET}/hive_test/" --recursive --endpoint-url "$ENDPOINT" 2>&1)
echo "$file_list"

if echo "$file_list" | grep -q "year="; then
  log_pass "Hive-style partition directories created"
else
  log_fail "Hive-style partition directories not found"
fi

# ============================================================
# Test 3: DuckDB read hive-partitioned parquet
# ============================================================
log_info "--- Test 3: DuckDB read_parquet with hive_partitioning ---"

read_output=$($DUCKDB_EXE -c "
INSTALL httpfs;
LOAD httpfs;
SET s3_endpoint='127.0.0.1:${PORT}';
SET s3_access_key_id='${ACCESS_KEY}';
SET s3_secret_access_key='${SECRET_KEY}';
SET s3_region='${REGION}';
SET s3_use_ssl=false;
SET s3_url_style='path';

SELECT count(*) AS cnt FROM read_parquet('s3://${BUCKET}/hive_test/**/*.parquet', hive_partitioning=true);
" 2>&1) && \
  log_pass "DuckDB hive-partitioned read" || \
  log_fail "DuckDB hive-partitioned read"

echo "$read_output"

# ============================================================
# Test 4: DuckDB read specific partition (= in glob path)
# ============================================================
log_info "--- Test 4: DuckDB read specific partition year=2024 ---"

partition_output=$($DUCKDB_EXE -c "
INSTALL httpfs;
LOAD httpfs;
SET s3_endpoint='127.0.0.1:${PORT}';
SET s3_access_key_id='${ACCESS_KEY}';
SET s3_secret_access_key='${SECRET_KEY}';
SET s3_region='${REGION}';
SET s3_use_ssl=false;
SET s3_url_style='path';

SELECT count(*) AS cnt FROM read_parquet('s3://${BUCKET}/hive_test/year=2024/**/*.parquet', hive_partitioning=true);
" 2>&1) && \
  log_pass "DuckDB read partition with = in path" || \
  log_fail "DuckDB read partition with = in path"

echo "$partition_output"

# ============================================================
# Test 5: DuckDB read nested partition (multiple = in path)
# ============================================================
log_info "--- Test 5: DuckDB read nested partition year=2024/month=1 ---"

nested_output=$($DUCKDB_EXE -c "
INSTALL httpfs;
LOAD httpfs;
SET s3_endpoint='127.0.0.1:${PORT}';
SET s3_access_key_id='${ACCESS_KEY}';
SET s3_secret_access_key='${SECRET_KEY}';
SET s3_region='${REGION}';
SET s3_use_ssl=false;
SET s3_url_style='path';

SELECT count(*) AS cnt FROM read_parquet('s3://${BUCKET}/hive_test/year=2024/month=1/*.parquet', hive_partitioning=true);
" 2>&1) && \
  log_pass "DuckDB read nested partition with multiple = in path" || \
  log_fail "DuckDB read nested partition with multiple = in path"

echo "$nested_output"

# ============================================================
# Test 6: Raw HTTP signing test with %3D encoded = in path
# ============================================================
log_info "--- Test 6: aws s3api with URL-encoded = (%3D) in key ---"

# Write a file with a key that has multiple = signs
tmpput6=$(mktemp)
echo "test-data" > "$tmpput6"
aws s3api put-object \
  --bucket "$BUCKET" \
  --key "partition_key=value/sort_key=123/file.txt" \
  --body "$tmpput6" \
  --endpoint-url "$ENDPOINT" 2>&1 && \
  log_pass "put-object with multiple = in key" || \
  log_fail "put-object with multiple = in key"

tmpget6=$(mktemp)
aws s3api get-object \
  --bucket "$BUCKET" \
  --key "partition_key=value/sort_key=123/file.txt" \
  --endpoint-url "$ENDPOINT" \
  "$tmpget6" 2>/dev/null && \
  log_pass "get-object with multiple = in key" || \
  log_fail "get-object with multiple = in key"
rm -f "$tmpput6" "$tmpget6"

# ============================================================
# Test 7: s3 cp with = in the path
# ============================================================
log_info "--- Test 7: aws s3 cp with hive-style paths ---"

tmpfile=$(mktemp)
echo "hive-test-content" > "$tmpfile"

aws s3 cp "$tmpfile" "s3://${BUCKET}/cp_test/region=us-east/date=2024-01-01/data.csv" \
  --endpoint-url "$ENDPOINT" 2>&1 && \
  log_pass "s3 cp upload with = in path" || \
  log_fail "s3 cp upload with = in path"

download_file=$(mktemp)
aws s3 cp "s3://${BUCKET}/cp_test/region=us-east/date=2024-01-01/data.csv" "$download_file" \
  --endpoint-url "$ENDPOINT" 2>&1 && \
  log_pass "s3 cp download with = in path" || \
  log_fail "s3 cp download with = in path"

if diff -q "$tmpfile" "$download_file" > /dev/null 2>&1; then
  log_pass "Downloaded content matches uploaded content"
else
  log_fail "Downloaded content does not match uploaded content"
fi

rm -f "$tmpfile" "$download_file"

# ============================================================
# Test 8: HTTPS mode - restart gateway with TLS
# ============================================================
log_info "--- Test 8: HTTPS mode tests ---"

# Stop the HTTP gateway
kill "$GW_PID" 2>/dev/null || true
wait "$GW_PID" 2>/dev/null || true
GW_PID=""

# Generate self-signed cert
CERT_DIR=$(mktemp -d)
openssl req -x509 -newkey rsa:2048 -keyout "$CERT_DIR/key.pem" -out "$CERT_DIR/cert.pem" \
  -days 1 -nodes -subj "/CN=localhost" -addext "subjectAltName=IP:127.0.0.1" 2>/dev/null

# Clean up storage for fresh state
rm -rf "${LOCAL_FOLDER:?}"/*

HTTPS_PORT=$((PORT + 1))
HTTPS_ENDPOINT="https://127.0.0.1:${HTTPS_PORT}"

log_info "Starting versitygw with TLS on port $HTTPS_PORT"

"$VERSITY_EXE" \
  --access="$ACCESS_KEY" \
  --secret="$SECRET_KEY" \
  --region="$REGION" \
  --port=":$HTTPS_PORT" \
  --iam-dir="$IAM_DIR" \
  --cert "$CERT_DIR/cert.pem" \
  --key "$CERT_DIR/key.pem" \
  posix "$LOCAL_FOLDER" &
GW_PID=$!
sleep 2

if ! kill -0 "$GW_PID" 2>/dev/null; then
  log_fail "versitygw HTTPS failed to start"
else
  log_info "versitygw HTTPS started (PID $GW_PID)"

  export AWS_ENDPOINT_URL="$HTTPS_ENDPOINT"

  # Create bucket over HTTPS
  aws s3 mb "s3://${BUCKET}" --endpoint-url "$HTTPS_ENDPOINT" --no-verify-ssl 2>&1 || true

  # Test 8a: DuckDB write hive-partitioned over HTTPS
  log_info "DuckDB hive write over HTTPS..."
  $DUCKDB_EXE -c "
INSTALL httpfs;
LOAD httpfs;
SET s3_endpoint='127.0.0.1:${HTTPS_PORT}';
SET s3_access_key_id='${ACCESS_KEY}';
SET s3_secret_access_key='${SECRET_KEY}';
SET s3_region='${REGION}';
SET s3_use_ssl=true;
SET s3_url_style='path';

CREATE TABLE sample_https AS
  SELECT
    i AS id,
    CASE WHEN i % 3 = 0 THEN 'X' WHEN i % 3 = 1 THEN 'Y' ELSE 'Z' END AS category,
    2023 + (i % 3) AS year,
    (i % 6) + 1 AS quarter,
    random() AS value
  FROM range(60) t(i);

COPY sample_https TO 's3://${BUCKET}/hive_https/'
  (FORMAT PARQUET, PARTITION_BY (year, quarter));
" 2>&1 && \
    log_pass "DuckDB hive write over HTTPS" || \
    log_fail "DuckDB hive write over HTTPS"

  # Test 8b: DuckDB read hive-partitioned over HTTPS
  log_info "DuckDB hive read over HTTPS..."
  https_read=$($DUCKDB_EXE -c "
INSTALL httpfs;
LOAD httpfs;
SET s3_endpoint='127.0.0.1:${HTTPS_PORT}';
SET s3_access_key_id='${ACCESS_KEY}';
SET s3_secret_access_key='${SECRET_KEY}';
SET s3_region='${REGION}';
SET s3_use_ssl=true;
SET s3_url_style='path';

SELECT count(*) AS cnt FROM read_parquet('s3://${BUCKET}/hive_https/**/*.parquet', hive_partitioning=true);
" 2>&1) && \
    log_pass "DuckDB hive read over HTTPS" || \
    log_fail "DuckDB hive read over HTTPS"
  echo "$https_read"

  # Test 8c: DuckDB read specific HTTPS partition with = in path
  log_info "DuckDB read specific partition over HTTPS..."
  https_partition=$($DUCKDB_EXE -c "
INSTALL httpfs;
LOAD httpfs;
SET s3_endpoint='127.0.0.1:${HTTPS_PORT}';
SET s3_access_key_id='${ACCESS_KEY}';
SET s3_secret_access_key='${SECRET_KEY}';
SET s3_region='${REGION}';
SET s3_use_ssl=true;
SET s3_url_style='path';

SELECT count(*) AS cnt FROM read_parquet('s3://${BUCKET}/hive_https/year=2023/**/*.parquet', hive_partitioning=true);
" 2>&1) && \
    log_pass "DuckDB read partition over HTTPS with = in path" || \
    log_fail "DuckDB read partition over HTTPS with = in path"
  echo "$https_partition"

  # Test 8d: aws s3api over HTTPS with = in key
  tmpput8=$(mktemp)
  echo "https-hive-test" > "$tmpput8"
  aws s3api put-object \
    --bucket "$BUCKET" \
    --key "env=prod/service=api/config.json" \
    --body "$tmpput8" \
    --endpoint-url "$HTTPS_ENDPOINT" \
    --no-verify-ssl 2>&1 && \
    log_pass "put-object with = in key over HTTPS" || \
    log_fail "put-object with = in key over HTTPS"

  tmpget8=$(mktemp)
  aws s3api get-object \
    --bucket "$BUCKET" \
    --key "env=prod/service=api/config.json" \
    --endpoint-url "$HTTPS_ENDPOINT" \
    --no-verify-ssl \
    "$tmpget8" 2>/dev/null && \
    log_pass "get-object with = in key over HTTPS" || \
    log_fail "get-object with = in key over HTTPS"
  rm -f "$tmpput8" "$tmpget8"

  rm -rf "$CERT_DIR"
fi

# ============================================================
# Summary
# ============================================================
echo ""
echo "=== Results ==="
echo -e "Passed: ${GREEN}${pass_count}${NC}"
echo -e "Failed: ${RED}${fail_count}${NC}"

if [ "$fail_count" -gt 0 ]; then
  echo ""
  echo -e "${RED}Some tests failed. Check versitygw logs for signature errors.${NC}"
  echo "Gateway log (last 30 lines):"
  # Show any relevant error output
  exit 1
fi

echo ""
echo -e "${GREEN}All tests passed!${NC}"
exit 0
