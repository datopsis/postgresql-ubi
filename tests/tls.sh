#!/usr/bin/env bash
set -Eeuo pipefail

runtime=${CONTAINER_RUNTIME:-podman}
image=${IMAGE:-localhost/postgresql-ubi:development}
prefix="postgresql-ubi-tls-${RANDOM}-$$"
password="tls-${RANDOM}-OnlyForTesting"
data_volume="${prefix}-data"
tls_volume="${prefix}-material"
container="${prefix}-server"
fixture=$(mktemp -d)
no_new_privileges=no-new-privileges:true

if grep -qi podman <<<"$("${runtime}" --version 2>&1)"; then
    no_new_privileges=no-new-privileges
fi

cleanup() {
    "${runtime}" rm --force --volumes "${container}" >/dev/null 2>&1 || true
    "${runtime}" volume rm --force "${data_volume}" "${tls_volume}" >/dev/null 2>&1 || true
    rm -rf -- "${fixture}"
}
trap cleanup EXIT
report_error() {
    failure_status=$?
    printf 'tls test failed at line %s\n' "${BASH_LINENO[0]}" >&2
    for report in libpq openssl legacy rejected libpq-rejected; do
        if test -f "${fixture}/${report}.txt"; then
            cat "${fixture}/${report}.txt" >&2
        fi
    done
    exit "${failure_status}"
}
trap report_error ERR

make_ca() {
    local stem=$1
    openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 2 \
        -subj "/CN=${stem} test CA" \
        -keyout "${fixture}/${stem}-ca.key" \
        -out "${fixture}/${stem}-ca.crt" >/dev/null 2>&1
}

make_server() {
    local stem=$1
    local ca=$2
    local serial=$3
    openssl req -newkey rsa:3072 -nodes -sha256 \
        -subj '/CN=localhost' \
        -addext 'subjectAltName=DNS:localhost' \
        -keyout "${fixture}/${stem}.key" \
        -out "${fixture}/${stem}.csr" >/dev/null 2>&1
    printf 'subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\n' >"${fixture}/${stem}.ext"
    openssl x509 -req -sha256 -days 2 -set_serial "${serial}" \
        -in "${fixture}/${stem}.csr" \
        -CA "${fixture}/${ca}-ca.crt" \
        -CAkey "${fixture}/${ca}-ca.key" \
        -out "${fixture}/${stem}.crt" \
        -extfile "${fixture}/${stem}.ext" >/dev/null 2>&1
}

copy_material() {
    local stem=$1
    # Positional parameters expand inside the copy container.
    # shellcheck disable=SC2016
    "${runtime}" run --rm --user 0 \
        --mount "type=bind,src=${fixture},dst=/source,readonly" \
        --mount "type=volume,src=${tls_volume},dst=/tls" \
        --entrypoint sh "${image}" -ceu '
            cp "/source/$1.crt" /tls/server.crt
            cp "/source/$1.key" /tls/server.key
            cp /source/trusted-ca.crt /tls/ca.crt
            cp /source/untrusted-ca.crt /tls/untrusted-ca.crt
            cp /source/tls-evidence.so /tls/tls-evidence.so
            chmod 0555 /tls/tls-evidence.so
            chown 0:0 /tls/*
            chmod 0444 /tls/*.crt
            chmod 0440 /tls/server.key
        ' sh "${stem}"
}

wait_tls() {
    local _
    for _ in {1..90}; do
        if "${runtime}" exec --env "PGPASSWORD=${password}" "${container}" \
            psql -qAt 'host=localhost user=postgres dbname=postgres sslmode=verify-full sslrootcert=/run/tls/ca.crt connect_timeout=2' \
            --command='SELECT 1' >/dev/null 2>&1; then
            return
        fi
        sleep 1
    done
    "${runtime}" logs "${container}" >&2
    return 1
}

served_serial() {
    "${runtime}" exec "${container}" sh -c \
        "openssl s_client -starttls postgres -connect localhost:5432 </dev/null 2>/dev/null | openssl x509 -noout -serial" \
        | tr -d '\r'
}

# Native CI runner compiler, no image/compiler dependency and no TLS reimplementation.
cc -shared -fPIC -Wall -Wextra -Werror -O2 tests/libpq-tls-evidence.c -ldl -o "${fixture}/tls-evidence.so"

make_ca trusted
make_ca untrusted
make_server server-one trusted 1001
make_server server-two trusted 1002

cp "${fixture}/trusted-ca.crt" "${fixture}/trusted-ca-copy.crt"
cp "${fixture}/untrusted-ca.crt" "${fixture}/untrusted-ca-copy.crt"
mv "${fixture}/trusted-ca-copy.crt" "${fixture}/trusted-ca.crt"
mv "${fixture}/untrusted-ca-copy.crt" "${fixture}/untrusted-ca.crt"

# The same valid fixture is rejected outside its validity interval.
not_before=$(date -u -d '1 day ago' +%s)
after_expiry=$(date -u -d '4 days' +%s)
if openssl verify -attime "${not_before}" -CAfile "${fixture}/trusted-ca.crt" \
    "${fixture}/server-one.crt" >/dev/null 2>&1; then
    echo 'not-yet-valid certificate fixture was accepted' >&2
    exit 1
fi
if openssl verify -attime "${after_expiry}" -CAfile "${fixture}/trusted-ca.crt" \
    "${fixture}/server-one.crt" >/dev/null 2>&1; then
    echo 'expired certificate fixture was accepted' >&2
    exit 1
fi

"${runtime}" volume create "${data_volume}" >/dev/null
"${runtime}" volume create "${tls_volume}" >/dev/null
copy_material server-one

start_server() {
    current_profile=hybrid-pq
    current_minimum=TLSv1.3
    for option in "$@"; do
        case "${option}" in
            POSTGRESQL_CRYPTO_PROFILE=*) current_profile=${option#*=} ;;
            POSTGRESQL_TLS_LEGACY_OUTSIDE_CLIENTS=outside-only) current_minimum=TLSv1.2 ;;
        esac
    done
    "${runtime}" run --detach --name "${container}" \
        --read-only \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m,mode=1777 \
        --mount "type=volume,src=${data_volume},dst=/var/lib/pgsql" \
        --mount "type=volume,src=${tls_volume},dst=/run/tls,readonly" \
        --cap-drop ALL \
        --security-opt "${no_new_privileges}" \
        --env "POSTGRES_PASSWORD=${password}" \
        --env POSTGRESQL_TLS_CERT_FILE=/run/tls/server.crt \
        --env POSTGRESQL_TLS_KEY_FILE=/run/tls/server.key \
        "$@" "${image}" >/dev/null
    wait_tls
    "${runtime}" logs "${container}" 2>&1 | grep 'crypto_profile='
}

libpq_evidence() {
    local expected_group=$1
    local expected_protocol=${2:-TLSv1.3}
    "${runtime}" exec --env "PGPASSWORD=${password}" \
        --env LD_PRELOAD=/run/tls/tls-evidence.so \
        --env "OPENSSL_CONF=${3:-/tmp/postgresql-client-openssl.cnf}" "${container}" \
        psql -qAt 'host=localhost user=postgres dbname=postgres sslmode=verify-full sslrootcert=/run/tls/ca.crt ssl_min_protocol_version=TLSv1.3 ssl_max_protocol_version=TLSv1.3 connect_timeout=5' \
        --command="SELECT ssl || '|' || version FROM pg_stat_ssl WHERE pid=pg_backend_pid();" \
        >"${fixture}/libpq.txt" 2>&1
    cat "${fixture}/libpq.txt"
    grep -Fx "true|${expected_protocol}" "${fixture}/libpq.txt"
    grep -Fi "libpq-negotiated protocol=${expected_protocol} group=${expected_group} cipher=" "${fixture}/libpq.txt"
    local effective expected
    effective=$("${runtime}" exec "${container}" psql -h /tmp -U postgres -qAt \
        --command="SELECT name || '=' || setting FROM pg_settings WHERE name IN ('ssl_groups','ssl_min_protocol_version','ssl_max_protocol_version','ssl_tls13_ciphers','ssl_ciphers') ORDER BY name;")
    expected=$(awk -F '|' -v profile="${current_profile}" -v minimum="${current_minimum}" '
        $1 == profile {
            print "ssl_ciphers=" $7
            print "ssl_groups=" $3
            print "ssl_max_protocol_version=" $5
            print "ssl_min_protocol_version=" minimum
            print "ssl_tls13_ciphers=" $6
        }' container/crypto-profiles.conf)
    printf '%s\n' "${effective}"
    test "${effective}" = "${expected}"
}

openssl_evidence() {
    local group=$1
    local protocol=${2:--tls1_3}
    "${runtime}" exec -i "${container}" openssl s_client -starttls postgres \
        -connect localhost:5432 -servername localhost -verify_hostname localhost \
        -CAfile /run/tls/ca.crt -verify_return_error -brief "${protocol}" -groups "${group}" \
        </dev/null >"${fixture}/openssl.txt" 2>&1 || return 1
    cat "${fixture}/openssl.txt"
    grep -F 'Verification: OK' "${fixture}/openssl.txt" || return 1
    if test "${protocol}" = -tls1_3; then
        grep -F 'Protocol version: TLSv1.3' "${fixture}/openssl.txt" || return 1
        grep -Ei "(Negotiated TLS1.3 group:|Peer Temp Key:|Server Temp Key:) ${group}(,|$)" "${fixture}/openssl.txt"
    else
        grep -F 'Protocol version: TLSv1.2' "${fixture}/openssl.txt"
    fi
}

reject_openssl() {
    if "${runtime}" exec -i "${container}" openssl s_client -starttls postgres \
        -connect localhost:5432 -CAfile /run/tls/ca.crt -verify_return_error \
        -verify_hostname localhost -brief -groups "$1" "$2" \
        </dev/null >"${fixture}/rejected.txt" 2>&1; then
        echo "forbidden TLS negotiation succeeded: $*" >&2
        exit 1
    fi
    grep -E 'alert protocol version|alert handshake failure|no suitable key share' "${fixture}/rejected.txt"
}

# Resolver rejection must happen before initialization/listening on both CPUs.
reject_startup() {
    local message=$1
    shift
    if "${runtime}" run --rm "$@" "${image}" >"${fixture}/startup-rejected.txt" 2>&1; then
        echo 'invalid crypto policy started successfully' >&2
        exit 1
    fi
    grep -F "${message}" "${fixture}/startup-rejected.txt"
}
reject_startup 'unknown or unavailable crypto profile' --env POSTGRESQL_CRYPTO_PROFILE=cnsa2
reject_startup 'unknown or unavailable crypto profile' --env POSTGRESQL_CRYPTO_PROFILE=unknown
for mutation in group cipher protocol; do
    case "${mutation}" in
        group) sed 's/X25519:prime256v1/X25519:secp192r1/g' container/crypto-profiles.conf >"${fixture}/bad-profile"; message='unknown or weak group' ;;
        cipher) sed 's/TLS_AES_256_GCM_SHA384/TLS_UNKNOWN/g' container/crypto-profiles.conf >"${fixture}/bad-profile"; message='unknown or weak tls13' ;;
        protocol) sed 's/TLSv1.3|TLSv1.3/TLSv1.2|TLSv1.3/g' container/crypto-profiles.conf >"${fixture}/bad-profile"; message='require TLSv1.3 bounds' ;;
    esac
    chmod 0444 "${fixture}/bad-profile"
    reject_startup "${message}" \
        --mount "type=bind,src=${fixture}/bad-profile,dst=/usr/local/share/postgresql-ubi/crypto-profiles.conf,readonly"
    rm "${fixture}/bad-profile"
done

# Default selector, fresh verified SQL and independently constrained probes.
start_server
libpq_evidence X25519MLKEM768
openssl_evidence X25519MLKEM768
openssl_evidence X25519
# Override only the offered group for an intentionally classical-only client;
# include the generated profile to retain the same provider and cipher policy.
"${runtime}" exec "${container}" sh -ceu '
    umask 077
    printf ".include /tmp/postgresql-client-openssl.cnf\n[crypto_policy]\nGroups = X25519\n" > /tmp/postgresql-classical-client.cnf
'
libpq_evidence X25519 TLSv1.3 /tmp/postgresql-classical-client.cnf
reject_openssl X25519 -tls1_2
if "${runtime}" exec --env "PGPASSWORD=${password}" "${container}" \
    psql -qAt 'host=localhost user=postgres dbname=postgres sslmode=verify-full sslrootcert=/run/tls/ca.crt ssl_max_protocol_version=TLSv1.2 connect_timeout=2' \
    --command='SELECT 1' >"${fixture}/libpq-rejected.txt" 2>&1; then
    echo 'TLS 1.2 libpq client accepted by default' >&2
    exit 1
fi
grep -i 'alert protocol version' "${fixture}/libpq-rejected.txt"

if "${runtime}" exec --env "PGPASSWORD=${password}" "${container}" \
    psql -qAt 'host=localhost user=postgres dbname=postgres sslmode=disable connect_timeout=2' \
    --command='SELECT 1' >/dev/null 2>&1; then
    echo 'clear-text network connection was accepted by the TLS profile' >&2
    exit 1
fi
if "${runtime}" exec --env "PGPASSWORD=${password}" "${container}" \
    psql -qAt 'host=127.0.0.1 user=postgres dbname=postgres sslmode=verify-full sslrootcert=/run/tls/ca.crt connect_timeout=2' \
    --command='SELECT 1' >/dev/null 2>&1; then
    echo 'certificate hostname mismatch was accepted' >&2
    exit 1
fi
if "${runtime}" exec --env "PGPASSWORD=${password}" "${container}" \
    psql -qAt 'host=localhost user=postgres dbname=postgres sslmode=verify-full sslrootcert=/run/tls/untrusted-ca.crt connect_timeout=2' \
    --command='SELECT 1' >/dev/null 2>&1; then
    echo 'untrusted certificate chain was accepted' >&2
    exit 1
fi

test "$(served_serial)" = serial=03E9
copy_material server-two
"${runtime}" kill --signal HUP "${container}" >/dev/null
sleep 2
test "$(served_serial)" = serial=03EA
wait_tls
copy_material server-one
"${runtime}" kill --signal HUP "${container}" >/dev/null
sleep 2
test "$(served_serial)" = serial=03E9
wait_tls

# PGDATA expands inside the database container.
# shellcheck disable=SC2016
test "$("${runtime}" exec "${container}" sh -c 'cat "$PGDATA/pg_hba.conf"')" = \
"# Managed by postgresql-ubi; replaced on every start.
local all all trust
hostssl all all 0.0.0.0/0 scram-sha-256
hostssl all all ::/0 scram-sha-256"

# Recreate against preserved PGDATA; profile change is configuration + restart.
"${runtime}" rm --force "${container}" >/dev/null
start_server --env POSTGRESQL_CRYPTO_PROFILE=classical-compat
libpq_evidence X25519
openssl_evidence X25519
reject_openssl X25519MLKEM768 -tls1_3
reject_openssl X25519 -tls1_2

"${runtime}" rm --force "${container}" >/dev/null
start_server --env POSTGRESQL_TLS_LEGACY_OUTSIDE_CLIENTS=outside-only
openssl_evidence X25519 -tls1_2
# Actual legacy libpq negotiation with verified identity.
"${runtime}" exec --env "PGPASSWORD=${password}" \
    --env LD_PRELOAD=/run/tls/tls-evidence.so "${container}" \
    psql -qAt 'host=localhost user=postgres dbname=postgres sslmode=verify-full sslrootcert=/run/tls/ca.crt ssl_min_protocol_version=TLSv1.2 ssl_max_protocol_version=TLSv1.2' \
    --command="SELECT version FROM pg_stat_ssl WHERE pid=pg_backend_pid();" \
    >"${fixture}/legacy.txt" 2>&1
cat "${fixture}/legacy.txt"
grep -Fx TLSv1.2 "${fixture}/legacy.txt"
grep -Fi 'libpq-negotiated protocol=TLSv1.2 group=X25519 ' "${fixture}/legacy.txt"
libpq_evidence X25519MLKEM768

"${runtime}" rm --force "${container}" >/dev/null
start_server
libpq_evidence X25519MLKEM768
reject_openssl X25519 -tls1_2

echo "PostgreSQL hybrid-pq, classical-compat and outside-only TLS contracts passed for ${image}"
