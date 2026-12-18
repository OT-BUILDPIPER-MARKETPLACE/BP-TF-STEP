#!/bin/bash

set -Eeuo pipefail

# ==========================================================
# BuildPiper Terraform Execution Script
# GCP Authentication using ADC / Service Account JSON
# ==========================================================

# ----------------------------------------------------------
# Load BuildPiper shell functions
# ----------------------------------------------------------

FUNCTION_DIR="/opt/buildpiper/shell-functions"

for FILE in \
    "${FUNCTION_DIR}/functions.sh" \
    "${FUNCTION_DIR}/log-functions.sh" \
    "${FUNCTION_DIR}/str-functions.sh" \
    "${FUNCTION_DIR}/events.sh"
do
    if [ -f "$FILE" ]; then
        source "$FILE"
    fi
done

# ----------------------------------------------------------
# Logging
# ----------------------------------------------------------

if ! declare -F logInfoMessage >/dev/null 2>&1; then
    logInfoMessage() {
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $*"
    }
fi

if ! declare -F logErrorMessage >/dev/null 2>&1; then
    logErrorMessage() {
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $*" >&2
    }
fi

if [ "${DEBUG:-false}" = "true" ]; then
    set -x
fi

# ----------------------------------------------------------
# Step events (BuildPiper "All Events" panel)
# Common helper: BP-BASE-SHELL-STEPS/events.sh
#   events_stage "NAME" "success reason" "success message"
# A stage turns Successful when the next one starts or the script
# ends cleanly, and Failed if the script exits while it is active.
# ----------------------------------------------------------

# events.sh is loaded with the other shell functions above.
# Keep the step working even if it is missing from the image.
if ! declare -F events_init >/dev/null 2>&1; then
    logInfoMessage "[EVENTS] ${FUNCTION_DIR}/events.sh not found. Events will not be published."
    events_init() { :; }
    events_stage() { :; }
    events_add() { :; }
    events_finish() { :; }
    events_fail() { :; }
    events_publish() { :; }
fi

ACTIVITY_SUB_TASK_CODE="${ACTIVITY_SUB_TASK_CODE:-TF_OPERATION_GCP}"
export ACTIVITY_SUB_TASK_CODE

events_init

trap 'rc=$?; logErrorMessage "Execution failed at line ${LINENO}. Exit code: ${rc}"; exit "$rc"' ERR

# ----------------------------------------------------------
# Configuration
# ----------------------------------------------------------

CLOUD_PROVIDER="${CLOUD_PROVIDER:-gcp}"
INSTRUCTION="${INSTRUCTION:-plan}"

TF_CODE_LOCATION="${TF_CODE_LOCATION:-}"
TFVARS_FILE_LOCATION="${TFVARS_FILE_LOCATION:-terraform.tfvars}"

# BuildPiper workspace
WORKSPACE_DIR="${WORKSPACE_DIR:-/bp/workspace/buildpiper}"

# GCloud configuration directory.
# Override GCP_CONFIG_DIR if your credentials are mounted elsewhere.
GCP_CONFIG_DIR="${GCP_CONFIG_DIR:-${CLOUDSDK_CONFIG:-/home/buildpiper/.config/gcloud}}"

export CLOUDSDK_CONFIG="${GCP_CONFIG_DIR}"

# Use an explicitly supplied credentials file first.
# Otherwise, use the standard ADC credentials file.
GCP_CREDENTIALS_FILE="${GOOGLE_APPLICATION_CREDENTIALS:-${GCP_CONFIG_DIR}/application_default_credentials.json}"

# ----------------------------------------------------------
# Container information
# ----------------------------------------------------------

BP_SCRIPT_VERSION="events-v5-common-lib"
logInfoMessage "=========================================="
logInfoMessage "BuildPiper Terraform Execution"
logInfoMessage "Script version: ${BP_SCRIPT_VERSION}"
logInfoMessage "=========================================="

logInfoMessage "Current user: $(whoami)"
logInfoMessage "Current directory: $(pwd)"
logInfoMessage "Terraform workspace: ${WORKSPACE_DIR}"
logInfoMessage "GCloud configuration: ${GCP_CONFIG_DIR}"
logInfoMessage "Terraform instruction: ${INSTRUCTION}"
logInfoMessage "Terraform configured path: ${TF_CODE_LOCATION}"

# ----------------------------------------------------------
# Validate workspace
# ----------------------------------------------------------

events_stage "WORKSPACE VALIDATION" "Workspace Found" "BuildPiper workspace is available: ${WORKSPACE_DIR}"
logInfoMessage "Checking BuildPiper workspace..."

if [ ! -d "${WORKSPACE_DIR}" ]; then
    logErrorMessage "BuildPiper workspace does not exist: ${WORKSPACE_DIR}"
    exit 1
fi

logInfoMessage "BuildPiper workspace found."

# ----------------------------------------------------------
# Resolve Terraform directory
# ----------------------------------------------------------

events_stage "TERRAFORM DIRECTORY" "Directory Found" "Terraform code found at ${TF_CODE_LOCATION:-<empty>}"
if [ -z "${TF_CODE_LOCATION}" ]; then
    logErrorMessage "TF_CODE_LOCATION is empty."
    exit 1
fi

if [[ "${TF_CODE_LOCATION}" = /* ]]; then
    RESOLVED_TF_DIR="${TF_CODE_LOCATION}"
else
    RESOLVED_TF_DIR="${WORKSPACE_DIR}/${TF_CODE_LOCATION}"
fi

logInfoMessage "Resolved Terraform directory: ${RESOLVED_TF_DIR}"

if [ ! -d "${RESOLVED_TF_DIR}" ]; then
    logErrorMessage "Terraform directory not found: ${RESOLVED_TF_DIR}"

    logInfoMessage "Searching for Terraform files..."

    find "${WORKSPACE_DIR}" -maxdepth 5 -type f -name "*.tf" -print 2>/dev/null || true

    exit 1
fi

cd "${RESOLVED_TF_DIR}"

logInfoMessage "Terraform directory found: $(pwd)"

logInfoMessage "Terraform files:"
ls -lah

if ! find . -maxdepth 1 -type f -name "*.tf" | grep -q .; then
    logErrorMessage "No Terraform .tf files found in the configured directory."
    exit 1
fi

# ----------------------------------------------------------
# GCP Authentication
# ----------------------------------------------------------

ACTIVE_ACCOUNT="Not applicable"

if [ "${CLOUD_PROVIDER}" = "gcp" ]; then

    events_stage "GCP AUTHENTICATION" "Credentials Validated" "GCP credentials validated and configured"
    logInfoMessage "=========================================="
    logInfoMessage "GCP Authentication Verification"
    logInfoMessage "=========================================="

    # Check GCloud installation
    if ! command -v gcloud >/dev/null 2>&1; then
        logErrorMessage "GCloud CLI is not installed."
        exit 1
    fi

    logInfoMessage "GCloud version:"
    gcloud version

    # Check Python
    if ! command -v python3 >/dev/null 2>&1; then
        logErrorMessage "Python3 is required to validate GCP credentials."
        exit 1
    fi

    # Check GCloud configuration directory
    if [ ! -d "${GCP_CONFIG_DIR}" ]; then
        logErrorMessage "GCloud configuration directory does not exist:"
        logErrorMessage "${GCP_CONFIG_DIR}"
        exit 1
    fi

    # ------------------------------------------------------
    # Verify GCP credentials
    # ------------------------------------------------------

    logInfoMessage "Checking GCP credentials..."

    if [ ! -f "${GCP_CREDENTIALS_FILE}" ]; then
        logErrorMessage "GCP credentials file not found:"
        logErrorMessage "${GCP_CREDENTIALS_FILE}"
        logErrorMessage "Mount the credentials file into the container or configure GOOGLE_APPLICATION_CREDENTIALS."
        exit 1
    fi

    if [ ! -r "${GCP_CREDENTIALS_FILE}" ]; then
        logErrorMessage "GCP credentials file is not readable:"
        logErrorMessage "${GCP_CREDENTIALS_FILE}"
        exit 1
    fi

    # Validate JSON and identify credential type
    CREDENTIAL_TYPE=$(
        python3 -c '
import json
import sys

try:
    with open(sys.argv[1], "r") as f:
        data = json.load(f)

    credential_type = data.get("type", "")

    allowed_types = {
        "service_account",
        "authorized_user",
        "external_account",
        "external_account_authorized_user",
        "impersonated_service_account"
    }

    if credential_type not in allowed_types:
        print("INVALID")
        sys.exit(1)

    print(credential_type)

except Exception:
    print("INVALID")
    sys.exit(1)
' "${GCP_CREDENTIALS_FILE}"
    ) || {
        logErrorMessage "Invalid or unsupported GCP credentials JSON."
        exit 1
    }

    if [ "${CREDENTIAL_TYPE}" = "INVALID" ]; then
        logErrorMessage "Unsupported GCP credential type."
        exit 1
    fi

    # Export credentials for Terraform Google provider
    export GOOGLE_APPLICATION_CREDENTIALS="${GCP_CREDENTIALS_FILE}"

    logInfoMessage "GCP credentials file found and JSON validation successful."
    logInfoMessage "Credential type: ${CREDENTIAL_TYPE}"
    logInfoMessage "GOOGLE_APPLICATION_CREDENTIALS configured."

    # ------------------------------------------------------
    # Active GCloud user is optional
    # ------------------------------------------------------

    ACTIVE_ACCOUNT=$(
        gcloud auth list \
            --filter="status:ACTIVE" \
            --format="value(account)" 2>/dev/null || true
    )

    if [ -n "${ACTIVE_ACCOUNT}" ]; then
        logInfoMessage "Active GCloud user account: ${ACTIVE_ACCOUNT}"
    else
        logInfoMessage "No active interactive GCloud user account found."
        logInfoMessage "Continuing with the configured GCP credentials."
    fi

    logInfoMessage "GCP credential configuration completed."

fi

# ----------------------------------------------------------
# Terraform installation
# ----------------------------------------------------------

events_stage "TERRAFORM INSTALLATION" "Terraform Available" "Terraform CLI is installed"
if ! command -v terraform >/dev/null 2>&1; then
    logErrorMessage "Terraform is not installed."
    exit 1
fi

logInfoMessage "Terraform version:"
terraform version

# ----------------------------------------------------------
# Terraform variables
# ----------------------------------------------------------

events_stage "TERRAFORM VARIABLES" "Variables Resolved" "tfvars file: ${TFVARS_FILE_LOCATION}"
TFVARS_ARGS=()

if [[ "${TFVARS_FILE_LOCATION}" = /* ]]; then
    RESOLVED_TFVARS="${TFVARS_FILE_LOCATION}"
else
    RESOLVED_TFVARS="$(pwd)/${TFVARS_FILE_LOCATION}"
fi

if [ -f "${RESOLVED_TFVARS}" ]; then
    logInfoMessage "Terraform variables file found: ${RESOLVED_TFVARS}"
    TFVARS_ARGS=(-var-file="${RESOLVED_TFVARS}")
else
    logInfoMessage "Terraform variables file not found."
    logInfoMessage "Continuing without an explicit tfvars file."
fi

# ----------------------------------------------------------
# Terraform initialization
# ----------------------------------------------------------

logInfoMessage "=========================================="
logInfoMessage "Terraform Initialization"
logInfoMessage "=========================================="

events_stage "TERRAFORM INIT" "Init Successful" "Terraform initialized successfully"
terraform init -input=false

# ----------------------------------------------------------
# Terraform validation and execution
# ----------------------------------------------------------

events_stage "TERRAFORM ${INSTRUCTION^^}" "${INSTRUCTION^} Successful" "Terraform ${INSTRUCTION} completed successfully"

case "${INSTRUCTION}" in

    init)
        logInfoMessage "Terraform initialization completed."
        ;;

    validate)
        logInfoMessage "Running Terraform validation..."
        terraform validate
        ;;

    plan)
        logInfoMessage "Running Terraform plan..."
        terraform validate
        terraform plan \
            -input=false \
            "${TFVARS_ARGS[@]}"
        ;;

    apply)
        logInfoMessage "Running Terraform validation..."
        terraform validate

        logInfoMessage "Running Terraform apply..."
        terraform apply \
            -input=false \
            -auto-approve \
            "${TFVARS_ARGS[@]}"
        ;;

    destroy)
        logInfoMessage "Running Terraform destroy..."

        terraform destroy \
            -input=false \
            -auto-approve \
            "${TFVARS_ARGS[@]}"
        ;;

    *)
        logErrorMessage "Unsupported Terraform instruction: ${INSTRUCTION}"
        logErrorMessage "Supported instructions: init, validate, plan, apply, destroy"
        exit 1
        ;;

esac

# ----------------------------------------------------------
# Success
# ----------------------------------------------------------

logInfoMessage "=========================================="
logInfoMessage "Terraform Execution Completed Successfully"
logInfoMessage "GCloud Account: ${ACTIVE_ACCOUNT}"
logInfoMessage "Terraform Directory: $(pwd)"
logInfoMessage "GCloud Configuration: ${GCP_CONFIG_DIR}"
logInfoMessage "=========================================="

exit 0
