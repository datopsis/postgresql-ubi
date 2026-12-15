#!/bin/sh
set -eu

postgres_major=18
initialization_lock=
password_file=

fatal() {
    printf 'postgresql-entrypoint: %s\n' "$*" >&2
    exit 1
}

# Profile data is parsed, never executed. Operators can mount a replacement at
# this fixed path; one selector controls all managed TLS algorithm settings.
resolve_crypto_profile() {
    crypto_profile=${POSTGRESQL_CRYPTO_PROFILE-hybrid-pq}
    case "${crypto_profile}" in
        hybrid-pq|classical-compat) ;;
        *) fatal "unknown or unavailable crypto profile: ${crypto_profile}" ;;
    esac
    profiles_file=/usr/local/share/postgresql-ubi/crypto-profiles.conf
    require_regular_file "${profiles_file}" crypto-profiles.conf
    require_public_file_permissions "${profiles_file}" crypto-profiles.conf
    profile_found=false
    seen_profiles=':'
    while IFS= read -r profile_line || test -n "${profile_line}"; do
        case "${profile_line}" in ''|'#'*) continue ;; esac
        columns=$(printf '%s' "${profile_line}" | tr -cd '|' | wc -c)
        test "${columns}" -eq 6 || fatal "invalid crypto profile schema"
        IFS='|' read -r name version groups minimum maximum tls13 tls12 <<EOF
${profile_line}
EOF
        case "${name}" in
            hybrid-pq|classical-compat) ;;
            *) fatal "unknown profile in crypto-profiles.conf: ${name}" ;;
        esac
        case "${seen_profiles}" in
            *":${name}:"*) fatal "duplicate crypto profile: ${name}" ;;
        esac
        seen_profiles="${seen_profiles}${name}:"
        test "${version}" = 1 || fatal "invalid crypto profile schema"
        test "${minimum}" = TLSv1.3 && test "${maximum}" = TLSv1.3 || \
            fatal "crypto profiles require TLSv1.3 bounds"
        validate_algorithm_list "${groups}" group
        case "${name}:${groups}" in
            hybrid-pq:X25519MLKEM768:*) ;;
            hybrid-pq:*) fatal "hybrid-pq must prefer X25519MLKEM768 with classical fallback" ;;
            classical-compat:*X25519MLKEM768*) fatal "classical-compat excludes ML-KEM" ;;
        esac
        case ":${groups}:" in
            *:X25519:*|*:prime256v1:*) ;;
            *) fatal "profile requires explicit classical fallback" ;;
        esac
        validate_algorithm_list "${tls13}" tls13
        validate_algorithm_list "${tls12}" tls12
        if test "${name}" = "${crypto_profile}"; then
            profile_found=true
            crypto_groups=${groups}
            crypto_minimum=${minimum}
            crypto_maximum=${maximum}
            crypto_tls13=${tls13}
            crypto_tls12=${tls12}
        fi
    done <"${profiles_file}"
    test "${profile_found}" = true || fatal "selected crypto profile is missing"
    case "${POSTGRESQL_TLS_LEGACY_OUTSIDE_CLIENTS-off}" in
        off) ;;
        outside-only) crypto_minimum=TLSv1.2 ;;
        *) fatal "POSTGRESQL_TLS_LEGACY_OUTSIDE_CLIENTS must be off or outside-only" ;;
    esac
    crypto_digest=$(sha256sum "${profiles_file}")
    crypto_digest=${crypto_digest%% *}
}

validate_algorithm_list() {
    algorithms=$1
    kind=$2
    case "${algorithms}" in
        ''|:*|*:|*::*|*' '*|*'?'*|*'@'*|*'+'*|*'!'*) fatal "invalid ${kind} allowlist" ;;
    esac
    remaining=${algorithms}
    seen=':'
    while test -n "${remaining}"; do
        algorithm=${remaining%%:*}
        case "${kind}:${algorithm}" in
            group:X25519MLKEM768|group:X25519|group:prime256v1|\
            tls13:TLS_AES_256_GCM_SHA384|tls13:TLS_AES_128_GCM_SHA256|\
            tls13:TLS_CHACHA20_POLY1305_SHA256|\
            tls12:ECDHE-RSA-AES256-GCM-SHA384|tls12:ECDHE-ECDSA-AES256-GCM-SHA384|\
            tls12:ECDHE-RSA-AES128-GCM-SHA256|tls12:ECDHE-ECDSA-AES128-GCM-SHA256) ;;
            *) fatal "unknown or weak ${kind}: ${algorithm}" ;;
        esac
        case "${seen}" in *":${algorithm}:"*) fatal "duplicate ${kind}: ${algorithm}" ;; esac
        seen="${seen}${algorithm}:"
        case "${remaining}" in
            *:*) remaining=${remaining#*:} ;;
            *) remaining= ;;
        esac
    done
}

render_client_crypto_config() {
    # Retain UBI's providers and every other system policy setting. Override only
    # the TLS fields owned by this profile in the existing system_default section.
    system_config=/etc/pki/tls/openssl.cnf
    grep -Eq '^[[:space:]]*system_default[[:space:]]*=[[:space:]]*crypto_policy([[:space:]]|$)' "${system_config}" || \
        fatal "unqualified OpenSSL system_default configuration layout"
    client_config=$(mktemp /tmp/postgresql-client-openssl.XXXXXX)
    cat >"${client_config}" <<EOF
# Managed by postgresql-ubi: ${crypto_profile}, schema 1, ${crypto_digest}
.include ${system_config}
[crypto_policy]
Groups = ${crypto_groups}
MinProtocol = TLSv1.3
MaxProtocol = ${crypto_maximum}
Ciphersuites = ${crypto_tls13}
EOF
    chmod 0444 "${client_config}"
    mv -fT "${client_config}" /tmp/postgresql-client-openssl.cnf
    OPENSSL_CONF=/tmp/postgresql-client-openssl.cnf openssl ciphers -s -tls1_3 >/dev/null || \
        fatal "generated client TLS policy is unavailable"
}

cleanup_initialization() {
    test -z "${password_file}" || rm -f -- "${password_file}"
    test -z "${initialization_lock}" || rmdir -- "${initialization_lock}" 2>/dev/null || true
}

on_initialization_signal() {
    cleanup_initialization
    trap - EXIT HUP INT TERM
    exit 1
}

reject_line_breaks() {
    value=$1
    label=$2
    newline='
'
    carriage_return=$(printf '\r')
    case "${value}" in
        *"${newline}"*|*"${carriage_return}"*) fatal "${label} must not contain line breaks" ;;
    esac
}

require_regular_file() {
    path=$1
    label=$2
    test ! -L "${path}" || fatal "${label} must not be a symbolic link"
    test -f "${path}" || fatal "${label} must be a regular file"
    test -r "${path}" || fatal "${label} is not readable"
}

require_secret_permissions() {
    path=$1
    label=$2
    permissions=$(stat -c '%a' "${path}")
    owner=$(stat -c '%u' "${path}")
    group=$(stat -c '%g' "${path}")

    case "${permissions}" in
        400|440|600|640) ;;
        *) fatal "${label} permissions must be 0400, 0440, 0600, or 0640" ;;
    esac
    current_uid=$(id -u)
    test "${owner}" = 0 || test "${owner}" = "${current_uid}" || \
        fatal "${label} must be owned by UID 0 or the runtime UID"
    case "${permissions}" in
        440|640)
            test "${group}" = 0 || \
                fatal "${label} group-readable files must be owned by GID 0"
            ;;
    esac
}

require_public_file_permissions() {
    path=$1
    label=$2
    permissions=$(stat -c '%a' "${path}")
    test $((0${permissions} & 07022)) -eq 0 || \
        fatal "${label} must not be group/other writable or have special permission bits"
}

configure_arbitrary_uid() {
    if id -un >/dev/null 2>&1; then
        return
    fi

    wrapper=/usr/lib64/libnss_wrapper.so
    test -r "${wrapper}" || fatal "current UID is unknown and nss_wrapper is unavailable"

    passwd_file=/tmp/postgresql-passwd
    cp /etc/passwd "${passwd_file}"
    printf 'postgres:x:%s:0:PostgreSQL Server:%s:/sbin/nologin\n' \
        "$(id -u)" "${PGDATA}" >>"${passwd_file}"
    export NSS_WRAPPER_PASSWD="${passwd_file}"
    export NSS_WRAPPER_GROUP=/etc/group
    export LD_PRELOAD="${wrapper}${LD_PRELOAD:+:${LD_PRELOAD}}"
}

read_initial_password() {
    if test -n "${POSTGRES_PASSWORD:-}" && test -n "${POSTGRES_PASSWORD_FILE:-}"; then
        fatal "set only one of POSTGRES_PASSWORD or POSTGRES_PASSWORD_FILE"
    fi

    if test -n "${POSTGRES_PASSWORD_FILE:-}"; then
        require_regular_file "${POSTGRES_PASSWORD_FILE}" POSTGRES_PASSWORD_FILE
        require_secret_permissions "${POSTGRES_PASSWORD_FILE}" POSTGRES_PASSWORD_FILE
        password_lines=$(wc -l <"${POSTGRES_PASSWORD_FILE}")
        test "${password_lines}" -eq 0 || \
            fatal "POSTGRES_PASSWORD_FILE must contain exactly one value without a line break"
        POSTGRES_PASSWORD=$(cat -- "${POSTGRES_PASSWORD_FILE}")
    fi

    test -n "${POSTGRES_PASSWORD:-}" || \
        fatal "initialization requires POSTGRES_PASSWORD or POSTGRES_PASSWORD_FILE"
    reject_line_breaks "${POSTGRES_PASSWORD}" POSTGRES_PASSWORD
}

write_host_authentication() {
    umask 077
    {
        printf '# Managed by postgresql-ubi; replaced on every start.\n'
        printf 'local all all trust\n'
        if test -n "${POSTGRESQL_TLS_CERT_FILE:-}"; then
            printf 'hostssl all all 0.0.0.0/0 scram-sha-256\n'
            printf 'hostssl all all ::/0 scram-sha-256\n'
        else
            printf 'host all all 0.0.0.0/0 scram-sha-256\n'
            printf 'host all all ::/0 scram-sha-256\n'
        fi
    } >"${PGDATA}/pg_hba.conf"
}

initialize_database() {
    database=${POSTGRES_DB:-${POSTGRES_USER}}
    reject_line_breaks "${database}" POSTGRES_DB
    case "${database}" in
        template0|template1) fatal "POSTGRES_DB must not be template0 or template1" ;;
    esac
    read_initial_password
    initialization_lock="${PGDATA}.postgresql-ubi.init.lock"
    mkdir -- "${initialization_lock}" 2>/dev/null || \
        fatal "initialization is already running or a stale initialization lock exists: ${initialization_lock}"
    umask 077
    password_file="/tmp/postgresql-password.$$"
    printf '%s' "${POSTGRES_PASSWORD}" >"${password_file}"
    trap cleanup_initialization EXIT
    trap on_initialization_signal HUP INT TERM

    initdb \
        --pgdata="${PGDATA}" \
        --username="${POSTGRES_USER}" \
        --pwfile="${password_file}" \
        --auth-host=scram-sha-256 \
        --auth-local=trust \
        --data-checksums \
        --encoding=UTF8

    write_host_authentication

    pg_ctl --pgdata="${PGDATA}" \
        --options="-c listen_addresses='' -c unix_socket_directories=/tmp -c password_encryption=scram-sha-256 -c hba_file=${PGDATA}/pg_hba.conf -c logging_collector=off" \
        --wait start

    if test "${database}" != postgres; then
        createdb --host=/tmp --username="${POSTGRES_USER}" -- "${database}"
    fi

    pg_ctl --pgdata="${PGDATA}" --mode=fast --wait stop
    cleanup_initialization
    initialization_lock=
    password_file=
    trap - EXIT HUP INT TERM
    unset POSTGRES_PASSWORD
}

validate_runtime_files() {
    if test -n "${POSTGRESQL_CONFIG_FILE:-}"; then
        require_regular_file "${POSTGRESQL_CONFIG_FILE}" POSTGRESQL_CONFIG_FILE
        require_public_file_permissions "${POSTGRESQL_CONFIG_FILE}" POSTGRESQL_CONFIG_FILE
    fi

    if test -n "${POSTGRESQL_TLS_CERT_FILE:-}" || test -n "${POSTGRESQL_TLS_KEY_FILE:-}"; then
        test -n "${POSTGRESQL_TLS_CERT_FILE:-}" && test -n "${POSTGRESQL_TLS_KEY_FILE:-}" || \
            fatal "set both POSTGRESQL_TLS_CERT_FILE and POSTGRESQL_TLS_KEY_FILE"
        require_regular_file "${POSTGRESQL_TLS_CERT_FILE}" POSTGRESQL_TLS_CERT_FILE
        require_public_file_permissions "${POSTGRESQL_TLS_CERT_FILE}" POSTGRESQL_TLS_CERT_FILE
        require_regular_file "${POSTGRESQL_TLS_KEY_FILE}" POSTGRESQL_TLS_KEY_FILE
        require_secret_permissions "${POSTGRESQL_TLS_KEY_FILE}" POSTGRESQL_TLS_KEY_FILE
        effective_tls13=$(openssl ciphers -s -tls1_3 -ciphersuites "${crypto_tls13}") || \
            fatal "TLS 1.3 suites unavailable in active provider"
        test "${effective_tls13}" = "${crypto_tls13}" || \
            fatal "TLS 1.3 suites differ from selected profile in active provider"
        effective_tls12=$(openssl ciphers -s -tls1_2 "${crypto_tls12}") || \
            fatal "legacy suites unavailable in active provider"
        test "${effective_tls12}" = "${crypto_tls12}" || \
            fatal "legacy suites differ from selected profile in active provider"
    fi
}

if test "${1:-}" = postgres; then
    # Supported by the UBI /bin/sh; POSIX leaves ulimit options unspecified.
    # shellcheck disable=SC3045
    ulimit -c 0 || fatal "cannot disable core dumps"
    reject_line_breaks "${POSTGRES_USER}" POSTGRES_USER
    resolve_crypto_profile
    configure_arbitrary_uid
    test ! -L "${PGDATA}" || fatal "PGDATA must not be a symbolic link"
    mkdir -p -- "${PGDATA}" 2>/dev/null || fatal "cannot create PGDATA: ${PGDATA}"
    test -d "${PGDATA}" || fatal "PGDATA is not a directory: ${PGDATA}"
    test -w "${PGDATA}" || fatal "PGDATA is not writable: ${PGDATA}"
    writability_probe="${PGDATA}/.postgresql-ubi-write-test.$$"
    (umask 077 && : >"${writability_probe}") 2>/dev/null || \
        fatal "PGDATA cannot accept a validation write: ${PGDATA}"
    rm -f -- "${writability_probe}" || \
        fatal "PGDATA validation file cannot be removed: ${PGDATA}"

    if test ! -s "${PGDATA}/PG_VERSION"; then
        if test -n "$(find "${PGDATA}" -mindepth 1 -maxdepth 1 -print -quit)"; then
            fatal "PGDATA is non-empty but has no PG_VERSION file; refusing automatic recovery or reinitialization"
        fi
        initialize_database
    else
        installed_major=$(cat "${PGDATA}/PG_VERSION")
        test "${installed_major}" = "${postgres_major}" || \
            fatal "PGDATA major ${installed_major} is incompatible with PostgreSQL ${postgres_major}"
        write_host_authentication
    fi

    unset POSTGRES_PASSWORD POSTGRES_PASSWORD_FILE
    validate_runtime_files
    if test -n "${POSTGRESQL_TLS_CERT_FILE:-}"; then
        render_client_crypto_config
    fi

    if test -n "${POSTGRESQL_CONFIG_FILE:-}"; then
        set -- "$@" -c "config_file=${POSTGRESQL_CONFIG_FILE}"
    fi
    if test -n "${POSTGRESQL_TLS_CERT_FILE:-}"; then
        set -- "$@" \
            -c ssl=on \
            -c "ssl_cert_file=${POSTGRESQL_TLS_CERT_FILE}" \
            -c "ssl_key_file=${POSTGRESQL_TLS_KEY_FILE}" \
            -c "ssl_groups=${crypto_groups}" \
            -c "ssl_min_protocol_version=${crypto_minimum}" \
            -c "ssl_max_protocol_version=${crypto_maximum}" \
            -c "ssl_tls13_ciphers=${crypto_tls13}" \
            -c "ssl_ciphers=${crypto_tls12}" \
            -c ssl_prefer_server_ciphers=on
        # Native library/provider validation happens before PostgreSQL listens;
        # an unavailable group/cipher fails startup, never falls back to defaults.
        printf 'postgresql-entrypoint: crypto_profile=%s schema=1 digest=%s groups=%s min=%s max=%s tls13=%s tls12=%s library="%s"\n' \
            "${crypto_profile}" "${crypto_digest}" "${crypto_groups}" \
            "${crypto_minimum}" "${crypto_maximum}" "${crypto_tls13}" "${crypto_tls12}" "$(openssl version)" >&2
    else
        set -- "$@" -c ssl=off
    fi
    set -- "$@" \
        -c "data_directory=${PGDATA}" \
        -c listen_addresses='*' \
        -c port=5432 \
        -c password_encryption=scram-sha-256 \
        -c "hba_file=${PGDATA}/pg_hba.conf" \
        -c unix_socket_directories=/tmp \
        -c logging_collector=off \
        -c log_destination=stderr \
        -c log_statement=none \
        -c log_min_duration_statement=-1 \
        -c log_parameter_max_length=0 \
        -c log_parameter_max_length_on_error=0 \
        -c log_connections=on \
        -c log_disconnections=on \
        -c log_checkpoints=on
fi

exec "$@"
