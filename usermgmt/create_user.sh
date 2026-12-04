#!/bin/bash
#
# Copyright 2025 Black-Lights
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

#!/usr/bin/env bash

# Exit codes matter here. user_management.py inserts the user's database rows,
# runs this script, and deletes those rows again when the script exits with a
# non-zero code. So every step below checks its own result and stops the script
# with exit 1 when it fails. set -e is not used because the sourced libraries
# are not written for it: many of their helpers return non-zero as an ordinary
# answer, which would end the script in the wrong places.

# Report a fatal error and exit with status 1. The message goes to stderr,
# which the API passes back in its error response, and to the platform log
# once common.sh is loaded. The EXIT trap below undoes what this run created.
fail() {
    local message="$1"

    if declare -F log_message > /dev/null; then
        log_message "${message}" "error" >&2
    else
        echo "Error: ${message}" >&2
    fi
    exit 1
}

# Source the Distribution Abstraction Layer
source /opt/diycloud/lib/detect_distro.sh || fail "Could not load /opt/diycloud/lib/detect_distro.sh"
source /opt/diycloud/lib/package_manager.sh || fail "Could not load /opt/diycloud/lib/package_manager.sh"
source /opt/diycloud/lib/service_manager.sh || fail "Could not load /opt/diycloud/lib/service_manager.sh"
source /opt/diycloud/lib/path_resolver.sh || fail "Could not load /opt/diycloud/lib/path_resolver.sh"
source /opt/diycloud/lib/resource_adapter.sh || fail "Could not load /opt/diycloud/lib/resource_adapter.sh"
source /opt/diycloud/lib/common.sh || fail "Could not load /opt/diycloud/lib/common.sh"

# Default values
DB_FILE="/opt/diycloud/usermgmt/db/users.db"
DEFAULT_CPU_LIMIT="1.0"
DEFAULT_MEM_LIMIT="2048"  # 2GB in MB
DEFAULT_DISK_QUOTA="5120"  # 5GB in MB
DEFAULT_ROLE="user"

# Function to show usage
usage() {
    echo "Usage: $0 [OPTIONS]"
    echo "Create a new user for DIY Cloud Platform"
    echo ""
    echo "Options:"
    echo "  --username USERNAME    Username (required)"
    echo "  --password PASSWORD    Password (if not provided, will be generated)"
    echo "  --email EMAIL          Email address"
    echo "  --cpu LIMIT            CPU limit (cores, default: ${DEFAULT_CPU_LIMIT})"
    echo "  --memory LIMIT         Memory limit (MB, default: ${DEFAULT_MEM_LIMIT})"
    echo "  --disk QUOTA           Disk quota (MB, default: ${DEFAULT_DISK_QUOTA})"
    echo "  --role ROLE            User role (user/admin, default: ${DEFAULT_ROLE})"
    echo "  --gpu                  Enable GPU access (disabled by default)"
    echo "  --help                 Show this help message"
    exit 1
}

# Parse arguments
USERNAME=""
PASSWORD=""
EMAIL=""
CPU_LIMIT="${DEFAULT_CPU_LIMIT}"
MEM_LIMIT="${DEFAULT_MEM_LIMIT}"
DISK_QUOTA="${DEFAULT_DISK_QUOTA}"
ROLE="${DEFAULT_ROLE}"
GPU_ACCESS="false"

while [[ $# -gt 0 ]]; do
    key="$1"
    case $key in
        --username)
        USERNAME="$2"
        shift
        shift
        ;;
        --password)
        PASSWORD="$2"
        shift
        shift
        ;;
        --email)
        EMAIL="$2"
        shift
        shift
        ;;
        --cpu)
        CPU_LIMIT="$2"
        shift
        shift
        ;;
        --memory)
        MEM_LIMIT="$2"
        shift
        shift
        ;;
        --disk)
        DISK_QUOTA="$2"
        shift
        shift
        ;;
        --role)
        ROLE="$2"
        shift
        shift
        ;;
        --gpu)
        GPU_ACCESS="true"
        shift
        ;;
        --help)
        usage
        ;;
        *)
        echo "Unknown option: $1"
        usage
        ;;
    esac
done

# Check required arguments
if [[ -z "${USERNAME}" ]]; then
    echo "Error: Username is required"
    usage
fi

# Validate every caller-supplied value before it reaches useradd, chpasswd or SQL
if ! is_valid_username "${USERNAME}"; then
    fail "Invalid username: use a lowercase letter or underscore first, then lowercase letters, digits, underscores or hyphens, at most 32 characters"
fi
if [[ "${PASSWORD}" == *[$'\n\r']* ]]; then
    # chpasswd reads one "user:password" per line, so a line break would let
    # the password set a second account's password
    fail "Invalid password: line breaks are not allowed"
fi
if [[ "${EMAIL}" == *[[:cntrl:]]* ]]; then
    fail "Invalid email: control characters are not allowed"
fi
if [[ "${ROLE}" != "user" && "${ROLE}" != "admin" ]]; then
    fail "Invalid role: must be user or admin"
fi
if [[ ! "${CPU_LIMIT}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    fail "Invalid CPU limit: must be a number of cores, such as 1 or 1.5"
fi
if [[ ! "${MEM_LIMIT}" =~ ^[0-9]+$ ]]; then
    fail "Invalid memory limit: must be a whole number of MB"
fi
if [[ ! "${DISK_QUOTA}" =~ ^[0-9]+$ ]]; then
    fail "Invalid disk quota: must be a whole number of MB"
fi

# Generate password if not provided
if [[ -z "${PASSWORD}" ]]; then
    PASSWORD=$(generate_password 12)
    echo "Generated password: ${PASSWORD}"
fi

# Function to create system user
create_system_user() {
    local username="$1"
    local password="$2"
    
    log_message "Creating system user: ${username}" "info"
    
    # Check if user already exists
    if id "${username}" &>/dev/null; then
        log_message "User already exists: ${username}" "error"
        return 1
    fi
    
    # Create home directory
    local home_dir="/home/${username}"
    
    # A home directory left over from an earlier account must survive a
    # rollback, so only remove it on failure if this run created it
    if [[ -e "${home_dir}" ]]; then
        HOME_DIR_EXISTED="true"
    fi

    # Create user with home directory
    if ! useradd -m -s /bin/bash "${username}"; then
        log_message "useradd failed for: ${username}" "error"
        return 1
    fi
    SYSTEM_USER_CREATED="true"
    
    # Set password
    if ! printf '%s:%s\n' "${username}" "${password}" | chpasswd; then
        log_message "Failed to set the password for: ${username}" "error"
        return 1
    fi
    
    # Create necessary directories. "user:" (no group after the colon) gives
    # the directory to the user's own login group.
    local dir
    for dir in "${home_dir}/notebooks" "${home_dir}/data"; do
        if ! { mkdir -p "${dir}" && chown "${username}:" "${dir}" && chmod 750 "${dir}"; }; then
            log_message "Failed to create directory: ${dir}" "error"
            return 1
        fi
    done
    
    return 0
}

# Function to add user to database
add_user_to_db() {
    local username="$1"
    local password="$2"
    local email="$3"
    local role="$4"
    
    log_message "Adding user to database: ${username}" "info"
    
    # Check if database exists
    if [[ ! -f "${DB_FILE}" ]]; then
        log_message "Database file not found: ${DB_FILE}" "error"
        return 1
    fi
    
    # Skip if the user is already in the database (the user management API
    # inserts the user and its resource allocation before calling this script).
    # Text values go through sql_quote; the numbers were validated above.
    local existing_id
    if ! existing_id=$(sqlite3 "${DB_FILE}" "SELECT id FROM users WHERE username=$(sql_quote "${username}");"); then
        log_message "Could not read the users table in: ${DB_FILE}" "error"
        return 1
    fi
    if [[ -n "${existing_id}" ]]; then
        log_message "User already in database, skipping insert: ${username}" "info"
        return 0
    fi
    
    # Hash the password (simple hash for example, use bcrypt in production).
    # printf, because echo would swallow a password such as "-n" or "-e".
    local password_hash
    password_hash=$(printf '%s' "${password}" | sha256sum | cut -d' ' -f1)
    
    # Insert the user and its resource allocation in one transaction. -bail
    # stops at the first error, so the transaction is never committed half done.
    if ! sqlite3 -bail "${DB_FILE}" <<EOF
BEGIN;
INSERT INTO users (username, password_hash, email, role) 
VALUES ($(sql_quote "${username}"), $(sql_quote "${password_hash}"), $(sql_quote "${email}"), $(sql_quote "${role}"));
INSERT INTO resource_allocations (user_id, cpu_limit, mem_limit, disk_quota, gpu_access)
VALUES (last_insert_rowid(), ${CPU_LIMIT}, $(sql_quote "${MEM_LIMIT}M"), $(sql_quote "${DISK_QUOTA}M"), ${GPU_ACCESS});
COMMIT;
EOF
    then
        log_message "Failed to add user to database: ${username}" "error"
        return 1
    fi
    DB_ROWS_CREATED="true"
    
    return 0
}

# What this run has created, so a failed run can undo exactly that and no more
HOME_DIR_EXISTED="false"
SYSTEM_USER_CREATED="false"
DB_ROWS_CREATED="false"
USER_CREATION_DONE="false"

# Undo this run's work when the script exits before the user is complete.
# The API deletes only the database rows it inserted itself; without this, a
# failed run would leave the Linux user behind and every retry would then stop
# at "User already exists".
rollback_on_exit() {
    if [[ "${USER_CREATION_DONE}" == "true" ]]; then
        return 0
    fi

    if [[ "${DB_ROWS_CREATED}" == "true" ]]; then
        echo "Rolling back: removing database rows for ${USERNAME}" >&2
        local quoted_username
        quoted_username=$(sql_quote "${USERNAME}")
        sqlite3 -bail "${DB_FILE}" "BEGIN; DELETE FROM resource_allocations WHERE user_id IN (SELECT id FROM users WHERE username=${quoted_username}); DELETE FROM users WHERE username=${quoted_username}; COMMIT;" \
            || echo "Rollback incomplete: could not remove database rows for ${USERNAME}" >&2
    fi

    if [[ "${SYSTEM_USER_CREATED}" == "true" ]]; then
        echo "Rolling back: removing system user ${USERNAME}" >&2
        if [[ "${HOME_DIR_EXISTED}" == "true" ]]; then
            userdel "${USERNAME}" \
                || echo "Rollback incomplete: could not remove system user ${USERNAME}" >&2
        else
            userdel -r "${USERNAME}" \
                || echo "Rollback incomplete: could not remove system user ${USERNAME}" >&2
        fi
    fi
}

# Main function
main() {
    log_message "Creating user: ${USERNAME}" "info"
    
    # Create system user
    create_system_user "${USERNAME}" "${PASSWORD}" \
        || fail "Could not create system user: ${USERNAME}"
    
    # Add user to database
    add_user_to_db "${USERNAME}" "${PASSWORD}" "${EMAIL}" "${ROLE}" \
        || fail "Could not add user to the database: ${USERNAME}"
    
    # Apply resource limits
    source /opt/diycloud/resources/apply_limits.sh \
        || fail "Could not load /opt/diycloud/resources/apply_limits.sh"
    apply_user_resource_limits "${USERNAME}" "${CPU_LIMIT}" "${MEM_LIMIT}" "${DISK_QUOTA}" "${GPU_ACCESS}" \
        || fail "Could not apply resource limits for: ${USERNAME}"
    
    USER_CREATION_DONE="true"
    log_message "User created successfully: ${USERNAME}" "info"
    
    return 0
}

trap rollback_on_exit EXIT

# Run the main function. Its status becomes the script's exit code, which is
# also non-zero if bash abandons main part way (for example on an arithmetic
# error in a sourced helper).
main
exit $?
