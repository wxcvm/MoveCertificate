#!/system/bin/sh
# Shared library. Sourcing this file must not modify the device.

init_paths() {
    [ -n "${MODDIR:-}" ] && [ "$MODDIR" != / ] && [ -d "$MODDIR" ] || return 1
    SDK=$(getprop ro.build.version.sdk)
    case "$SDK" in ''|*[!0-9]*) return 1 ;; esac
    BOOT_ID=$(cat /proc/sys/kernel/random/boot_id) || return 1
    MODULE_CERT_DIR="$MODDIR/state/certs"
    MANIFEST="$MODDIR/state/certificate-sources.tsv"
    SELECTION_PATH="$MODDIR/cert-selection.tsv"
    RUNTIME="$MODDIR/runtime.conf"
    LOG_PATH="$MODDIR/install.log"
    CUSTOM_CERT_DIR=/data/local/tmp/cert
    SYSTEM_CERT_DIR=/system/etc/security/cacerts
    APEX_CERT_DIR=/apex/com.android.conscrypt/cacerts
    TEMP_DIR=/mnt/movecertificate
    SYSTEM_SOURCE="$SYSTEM_CERT_DIR"
    [ "$SDK" -lt 34 ] || SYSTEM_SOURCE="$APEX_CERT_DIR"
    CONFIGURED_MODE=compatible
    if [ -f "$MODDIR/mode.conf" ]; then
        value=$(sed -n 's/^[[:space:]]*mode[[:space:]]*=[[:space:]]*//p' "$MODDIR/mode.conf" | head -n1 | tr -d '\r' | sed 's/[[:space:]]*$//')
        case "$value" in builtin|compatible) CONFIGURED_MODE="$value" ;; esac
    fi
    CURRENT_MODE="$CONFIGURED_MODE"
    MODE_REASON=none
    CERT_OPENSSL=$(command -v openssl 2>/dev/null)
    return 0
}

print_log() { printf '[MoveCertificate] %s\n' "$*" >> "$LOG_PATH"; }

# /proc/uptime provides boot-relative time without spawning date/cat.
# Diagnostics are best effort and must not alter the boot decision.
boot_mark() {
    local stamp idle
    if read -r stamp idle < /proc/uptime; then
        case "$stamp" in ''|*[!0-9.]*) ;; *) print_log "timing phase=$1 uptime_s=$stamp" || : ;; esac
    fi
    return 0
}

write_runtime() {
    local state="$1" reason="${2:-none}"
    {
        printf 'boot_id=%s\nconfigured_mode=%s\neffective_mode=%s\nmode_reason=%s\nstate=%s\nreason=%s\n' \
            "$BOOT_ID" "$CONFIGURED_MODE" "$CURRENT_MODE" "$MODE_REASON" "$state" "$reason"
    } > "$RUNTIME.tmp" && chmod 600 "$RUNTIME.tmp" && mv -f "$RUNTIME.tmp" "$RUNTIME"
}

valid_cert_hash() {
    case "$1" in
        [0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]) return 0 ;;
        *) return 1 ;;
    esac
}
valid_cert_name() {
    case "$1" in *.*) ;; *) return 1 ;; esac
    valid_cert_hash "${1%.*}" || return 1
    case "${1##*.}" in ''|*[!0123456789]*) return 1 ;; *) return 0 ;; esac
}

# Fingerprints use canonical DER, so PEM and DER copies of the same CA deduplicate.
# Android already validates user-store certificates. Untrusted custom files need
# a real X.509 parser; do not guess from one ASN.1 byte when openssl is unavailable.
cert_to_der() {
    local input="$1" output="$2" origin="${3:-system}" byte payload extra
    [ -f "$input" ] && [ ! -L "$input" ] && [ -s "$input" ] || return 1
    if [ -n "$CERT_OPENSSL" ]; then
        "$CERT_OPENSSL" x509 -in "$input" -outform DER -out "$output" 2>/dev/null || \
            "$CERT_OPENSSL" x509 -inform DER -in "$input" -outform DER -out "$output" 2>/dev/null || return 1
        if [ "$origin" = custom ]; then
            "$CERT_OPENSSL" x509 -inform DER -in "$output" -text -noout 2>/dev/null | grep -q 'CA:TRUE' || return 1
        fi
    else
        [ "$origin" != custom ] || return 2
        if grep -q -- '-----BEGIN CERTIFICATE-----' "$input"; then
            # Match the previous sed range and first/last-line removal, but
            # extract the payload in one pass and check the extractor status.
            payload=$(awk '
                !active && /-----BEGIN CERTIFICATE-----/ {active=1; starting=1}
                active {
                    if (seen > 1) {gsub(/[ \r]/, "", previous); printf "%s", previous}
                    previous=$0; seen++
                    if (!starting && /-----END CERTIFICATE-----/) active=0
                    starting=0
                }
            ' "$input") || return 1
            printf '%s' "$payload" | base64 -d > "$output" || return 1
        else
            cp -f "$input" "$output" || return 1
        fi
    fi
    byte=$(od -An -tx1 -N1 "$output") || return 1
    read -r byte extra <<EOF
$byte
EOF
    [ "$byte" = 30 ] && [ -z "$extra" ] && [ -s "$output" ]
}

file_digest() {
    local digest
    digest=$(sha256sum "$1") || return 1
    digest=${digest%% *}
    [ "${#digest}" -eq 64 ] || return 1
    case "$digest" in *[!0123456789abcdef]*) return 1 ;; esac
    printf '%s\n' "$digest"
}

validate_selections() {
    [ -f "$SELECTION_PATH" ] || return 0
    [ ! -L "$SELECTION_PATH" ] || return 1
    awk -F '\t' 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ || $2 !~ /^[01]$/ {bad=1} END {exit bad}' "$SELECTION_PATH"
}

certificate_enabled() {
    local digest="$1" hash="$2" der="$3" selected=''
    if [ -f "$SELECTION_PATH" ]; then
        selected=$(awk -F '\t' -v d="$digest" '$1 == d {value=$2} END {print value}' "$SELECTION_PATH")
    fi
    case "$selected" in 1) return 0 ;; 0) return 1 ;; esac
    # Preserve the existing default for AdGuard's personal intermediate only.
    # An explicit WebUI selection overrides this default; root CAs remain on.
    if [ "$hash" = 47ec1af8 ] && grep -aEq 'AdGuard Personal Intermediate|AdGuard Intermediate CA' "$der"; then return 1; fi
    return 0
}

# Cache only native DER identities, never a previously assembled trust store.
# OpenSSL builds retain the full parser path; their implementation can change
# independently of this module. Raw native bytes are copied from this boot.
native_cache_key() (
    local stage="$1" parser raw
    [ -z "$CERT_OPENSSL" ] || return 1
    parser=$(file_digest "$MODDIR/sh/runtime.sh") || return 1
    cd "$stage/certs" || return 1
    raw=$(sha256sum *) || return 1
    printf '%s\n' "$parser" "$SDK" "$raw" > "$stage/native-inputs.tmp" || return 1
    file_digest "$stage/native-inputs.tmp"
)

native_cache_restore() (
    local stage="$1" key="$2" cache="$MODDIR/state/native-cache.tsv" seal="$MODDIR/state/native-cache.sha256" actual expected uid
    [ ! -L "$MODDIR/state" ] && [ -f "$cache" ] && [ ! -L "$cache" ] &&
        [ -f "$seal" ] && [ ! -L "$seal" ] || return 1
    uid=$(id -u) || return 1
    [ "$(stat -c '%u:%a' "$cache")" = "$uid:600" ] &&
        [ "$(stat -c '%u:%a' "$seal")" = "$uid:600" ] || return 1
    IFS= read -r expected < "$seal" || return 1
    actual=$(file_digest "$cache") || return 1
    [ "$actual" = "$expected" ] || return 1
    awk -F '\t' -v key="$key" '
        NR==FNR {names[++n]=$0; next}
        FNR==1 {if ($0!=key) bad=1; next}
        {i++; if (NF!=2 || length($1)!=64 || $1 ~ /[^0-9a-f]/ || $2!=names[i]) bad=1; print}
        END {if (bad || n==0 || i!=n) exit 1}
    ' "$stage/system.txt" "$cache" > "$stage/index.tsv"
)

native_cache_save() (
    local stage="$1" key="$2" digest
    { printf '%s\n' "$key" && cat "$stage/index.tsv"; } > "$stage/native-cache.tsv" || return 1
    digest=$(file_digest "$stage/native-cache.tsv") || return 1
    printf '%s\n' "$digest" > "$stage/native-cache.sha256" || return 1
    chmod 600 "$stage/native-cache.tsv" "$stage/native-cache.sha256"
)

# Compare the original file contents, not the canonical DER fingerprints.
# Names are identical and ordered in both batches. Fall back to exact cmp
# only if hashing is unavailable or fails, not after a confirmed mismatch.
compare_cert_files() {
    local first="$1" second="$2" name expected actual
    shift 2
    [ "$#" -gt 0 ] || return 1
    for name do
        valid_cert_name "$name" && [ -f "$first/$name" ] && [ -f "$second/$name" ] || return 1
    done
    if expected=$(cd "$first" && sha256sum "$@") &&
       actual=$(cd "$second" && sha256sum "$@") &&
       [ -n "$expected" ] && [ -n "$actual" ]; then
        [ "$expected" = "$actual" ] || return 1
        # Equal truncated or malformed output is not proof of equal files.
        if printf '%s\n' "$expected" | awk -v names="$*" '
            BEGIN {n=split(names, want, " ")}
            NF!=2 || length($1)!=64 || $1 ~ /[^0-9a-f]/ || $2!=want[NR] {bad=1}
            END {if (bad || NR!=n) exit 1}
        '; then
            return 0
        fi
        # An incomplete digest list must use the exact comparison below.
    fi
    # Retain byte-for-byte verification when batch hashing is unavailable.
    for name do
        cmp -s "$first/$name" "$second/$name" || return 1
    done
    return 0
}

prepare_cert_store() {
    local stage input name hash digest target index prior rc owner origin user_dir cache_key='' original_count=0
    validate_selections || { print_log 'ERROR: invalid certificate selections'; return 1; }
    prior="$MODDIR/.state.previous"
    if [ -d "$prior" ]; then
        if [ -d "$MODDIR/state" ]; then rm -rf "$prior"; else mv "$prior" "$MODDIR/state"; fi
    fi
    stage=$(mktemp -d "$MODDIR/.stage.XXXXXX") || return 1
    mkdir -p "$stage/certs" || return 1
    : > "$stage/sources.tsv"
    : > "$stage/index.tsv"
    : > "$stage/system.txt"
    printf '%s\n' "$BOOT_ID" > "$stage/boot_id"
    # Always snapshot the current native files; only the DER index is reusable.
    set --
    for input in "$SYSTEM_SOURCE"/*; do
        [ -f "$input" ] || continue
        name=${input##*/}
        valid_cert_name "$name" || continue
        if [ -L "$input" ] || [ ! -s "$input" ]; then
            print_log "ERROR: cannot read native certificate $input"
            remove_stage "$stage"; return 1
        fi
        set -- "$@" "$input"
        printf '%s\n' "$name" >> "$stage/system.txt" || { remove_stage "$stage"; return 1; }
        original_count=$((original_count + 1))
    done
    if [ "$original_count" -eq 0 ]; then
        print_log "ERROR: native trust store is empty; refusing to replace it"
        remove_stage "$stage"
        return 1
    fi
    cp -p "$@" "$stage/certs/" || { remove_stage "$stage"; return 1; }
    cache_key=$(native_cache_key "$stage") || cache_key=''
    rm -f "$stage/native-inputs.tmp" || { remove_stage "$stage"; return 1; }
    if [ -n "$cache_key" ] && native_cache_restore "$stage" "$cache_key"; then
        print_log 'Native DER index cache hit'
    else
        print_log 'Native DER index cache miss'
        : > "$stage/index.tsv" || { remove_stage "$stage"; return 1; }
        for input in "$stage/certs"/*; do
            name=${input##*/}
            if ! cert_to_der "$input" "$stage/current.der" system; then
                print_log "ERROR: cannot read native certificate $name"
                remove_stage "$stage"; return 1
            fi
            digest=$(file_digest "$stage/current.der") || { remove_stage "$stage"; return 1; }
            printf '%s\t%s\n' "$digest" "$name" >> "$stage/index.tsv" || { remove_stage "$stage"; return 1; }
        done
    fi
    if [ -n "$cache_key" ] && ! native_cache_save "$stage" "$cache_key"; then
        rm -f "$stage/native-cache.tsv" "$stage/native-cache.sha256" || { remove_stage "$stage"; return 1; }
        print_log 'WARN: native DER cache not saved'
    fi
    cp "$stage/index.tsv" "$stage/native.tsv" || { remove_stage "$stage"; return 1; }
    # Validate native hash sequences before adding any files.
    for input in "$stage/certs"/*; do
        name=${input##*/}; hash=${name%.*}; index=${name##*.}
        [ "$index" -eq 0 ] || [ -f "$stage/certs/$hash.$((index - 1))" ] || {
            print_log "ERROR: native hash sequence has a gap: $name"
            remove_stage "$stage"; return 1
        }
    done
    for user_dir in ${USER_CERT_DIRS:-/data/misc/user/*/cacerts-added} "$CUSTOM_CERT_DIR"; do
        [ -d "$user_dir" ] || continue
        origin=user
        [ "$user_dir" != "$CUSTOM_CERT_DIR" ] || origin=custom
        for input in "$user_dir"/*; do
            [ -f "$input" ] && [ ! -L "$input" ] || continue
            name=${input##*/}
            if [ "$origin" = user ]; then
                valid_cert_name "$name" || { print_log "SKIP invalid user filename: $input"; continue; }
            else
                printf '%s\n' "$name" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9_.-]*$' || continue
                owner=$(stat -c '%u' "$input")
                [ "$owner" = 0 ] || { print_log "SKIP non-root custom file: $input"; continue; }
            fi
            cert_to_der "$input" "$stage/current.der" "$origin"
            rc=$?
            if [ "$rc" -ne 0 ]; then
                digest=$(file_digest "$input") || { remove_stage "$stage"; return 1; }
                printf '%s\t-\t%s\t%s\n' "$digest" "$input" "unverified" >> "$stage/sources.tsv"
                print_log "SKIP $input: X.509 validation unavailable or failed (status=$rc); input preserved"
                continue
            fi
            digest=$(file_digest "$stage/current.der") || { remove_stage "$stage"; return 1; }
            hash=${name%.*}
            if [ -n "$CERT_OPENSSL" ]; then
                hash=$("$CERT_OPENSSL" x509 -inform DER -in "$stage/current.der" -subject_hash_old -noout) || { remove_stage "$stage"; return 1; }
            fi
            valid_cert_hash "$hash" || { remove_stage "$stage"; return 1; }
            target=$(awk -F '\t' -v d="$digest" '$1 == d {print $2; exit}' "$stage/native.tsv")
            if [ -n "$target" ]; then
                printf '%s\t%s\t%s\tnative\n' "$digest" "$target" "$input" >> "$stage/sources.tsv"
                continue
            fi
            if ! certificate_enabled "$digest" "$hash" "$stage/current.der"; then
                printf '%s\t-\t%s\tdisabled\n' "$digest" "$input" >> "$stage/sources.tsv"
                print_log "Disabled migration for $input; input preserved"
                continue
            fi
            target=$(awk -F '\t' -v d="$digest" '$1 == d {print $2; exit}' "$stage/index.tsv")
            if [ -z "$target" ]; then
                index=0
                while [ -e "$stage/certs/$hash.$index" ]; do index=$((index + 1)); done
                target="$hash.$index"
                # Hashed CA directories are also read by PEM-only consumers.
                # DER is only the fingerprint representation, never the output format.
                { printf '%s\n' '-----BEGIN CERTIFICATE-----'; base64 "$stage/current.der";
                  printf '%s\n' '-----END CERTIFICATE-----'; } > "$stage/certs/$target" || { remove_stage "$stage"; return 1; }
                printf '%s\t%s\n' "$digest" "$target" >> "$stage/index.tsv"
            fi
            printf '%s\t%s\t%s\tpending\n' "$digest" "$target" "$input" >> "$stage/sources.tsv"
        done
    done
    # Recheck the original bytes of every native file before publishing.
    set --
    while IFS= read -r name; do
        set -- "$@" "$name"
    done < "$stage/system.txt"
    compare_cert_files "$SYSTEM_SOURCE" "$stage/certs" "$@" || { remove_stage "$stage"; return 1; }
    if ! set_cert_permissions "$stage/certs" "$SYSTEM_SOURCE"; then
        remove_stage "$stage"; return 1
    fi
    mv "$stage/sources.tsv" "$stage/certificate-sources.tsv" && \
        mv "$stage/system.txt" "$stage/system_certs.txt" && \
        chmod 600 "$stage/certificate-sources.tsv" "$stage/system_certs.txt" || { remove_stage "$stage"; return 1; }
    rm -f "$stage/current.der" "$stage/index.tsv" "$stage/native.tsv"
    if [ -d "$MODDIR/state" ]; then mv "$MODDIR/state" "$prior" || { remove_stage "$stage"; return 1; }; fi
    if ! mv "$stage" "$MODDIR/state"; then
        [ ! -d "$prior" ] || mv "$prior" "$MODDIR/state"
        remove_stage "$stage"; return 1
    fi
    [ ! -d "$prior" ] || rm -rf "$prior"
    remove_stage "$stage"
    print_log "Prepared trust store: native=$original_count total=$(ls -1 "$MODULE_CERT_DIR" | wc -l)"
    return 0
}

remove_stage() {
    case "$1" in "$MODDIR"/.stage.*) [ ! -L "$1" ] && rm -rf "$1" ;; *) return 1 ;; esac
}

set_cert_permissions() {
    local directory="$1" reference="$2" context
    chown -R root:root "$directory" && chmod 755 "$directory" || return 1
    chmod 644 "$directory"/* || return 1
    if [ "$(getenforce)" = Enforcing ]; then
        context=$(ls -Zd "$reference" | awk '{print $1}')
        case "$context" in u:object_r:*:s0*) ;; *) context=u:object_r:system_security_cacerts_file:s0 ;; esac
        chcon -R "$context" "$directory" || return 1
    fi
}

# Compare the complete set and file contents. builtin overlays may contain extra
# native files; bind mounts must contain exactly the prepared set.
verify_cert_mount() {
    local target="$1" mode="${2:-$CURRENT_MODE}" file name want got
    [ -d "$target" ] && [ -d "$MODULE_CERT_DIR" ] || return 1
    want=$(ls -1 "$MODULE_CERT_DIR" | wc -l)
    [ "$want" -gt 0 ] || return 1
    set --
    for file in "$MODULE_CERT_DIR"/*; do
        set -- "$@" "${file##*/}"
    done
    compare_cert_files "$MODULE_CERT_DIR" "$target" "$@" || return 1
    if [ "$mode" = compatible ]; then
        got=$(ls -1 "$target" | wc -l)
        [ "$got" -eq "$want" ] || return 1
    fi
    return 0
}

ns_run() {
    local pid="$1" target self binary actual
    shift
    target=$(readlink "/proc/$pid/ns/mnt") || return 1
    self=$(readlink /proc/self/ns/mnt) || return 1
    if [ "$target" = "$self" ]; then "$@"; return $?; fi
    for binary in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
        [ -x "$binary" ] || continue
        actual=$("$binary" nsenter -t "$pid" -m -- readlink /proc/self/ns/mnt 2>/dev/null)
        if [ "$actual" = "$target" ]; then "$binary" nsenter -t "$pid" -m -- "$@"; return $?; fi
    done
    if [ -x /system/bin/toybox ]; then
        actual=$(/system/bin/toybox nsenter -t "$pid" -m -- readlink /proc/self/ns/mnt 2>/dev/null)
        if [ "$actual" = "$target" ]; then /system/bin/toybox nsenter -t "$pid" -m -- "$@"; return $?; fi
    fi
    printf 'reason=namespace_entry_failed pid=%s namespace=%s\n' "$pid" "$target" >&2
    return 1
}

prepare_mount_source() {
    local source_id mounted_id
    mkdir -p "$TEMP_DIR" || return 1
    if ! grep -q " $TEMP_DIR " /proc/self/mountinfo; then mount -t tmpfs -o mode=0755 tmpfs "$TEMP_DIR" || return 1; fi
    # Refuse to rebuild a source that already has a different live certificate set.
    if [ -n "$(ls -A "$TEMP_DIR")" ]; then verify_cert_mount "$TEMP_DIR" compatible; return $?; fi
    cp -p "$MODULE_CERT_DIR"/* "$TEMP_DIR/" || { umount "$TEMP_DIR"; return 1; }
    set_cert_permissions "$TEMP_DIR" "$SYSTEM_SOURCE" && verify_cert_mount "$TEMP_DIR" compatible || {
        umount "$TEMP_DIR"; return 1
    }
}

mount_in_current_namespace() {
    local source="$1" target source_id target_id targets directory apex_identity apex_parent
    targets="$SYSTEM_SOURCE"
    if [ "$SDK" -ge 34 ]; then
        apex_parent=${APEX_CERT_DIR%/com.android.conscrypt/cacerts}
        apex_identity=$(stat -c '%d:%i' "$apex_parent/com.android.conscrypt") || return 1
        for directory in "$apex_parent"/com.android.conscrypt@*; do
            [ -d "$directory/cacerts" ] || continue
            if [ "$(stat -c '%d:%i' "$directory")" = "$apex_identity" ]; then
                targets="$targets $directory/cacerts"
            fi
        done
    fi
    if [ "$CURRENT_MODE" = builtin ]; then verify_cert_mount "$SYSTEM_SOURCE" builtin; return $?; fi
    [ -d "$source" ] && [ -d "$SYSTEM_SOURCE" ] || return 1
    source_id=$(stat -c '%d:%i' "$source") || return 1
    for target in $targets; do
        [ -d "$target" ] || return 1
        target_id=$(stat -c '%d:%i' "$target") || return 1
        if [ "$source_id" != "$target_id" ]; then
            mount -o bind "$source" "$target" || return 1
            verify_cert_mount "$target" compatible || { umount "$target"; return 1; }
        else
            verify_cert_mount "$target" compatible || return 1
        fi
    done
    return 0
}

prepare_builtin() {
    local destination destinations directory apex_identity apex_parent
    clean_builtin_outputs || return 1
    destinations="$MODDIR/system/etc/security/cacerts"
    if [ "$SDK" -ge 34 ]; then
        # Mountify and other partition-aware providers collect system/apex.
        # Keep root/apex as well for providers that explicitly support it.
        destinations="$MODDIR/apex/com.android.conscrypt/cacerts $MODDIR/system/apex/com.android.conscrypt/cacerts"
        apex_parent=${APEX_CERT_DIR%/com.android.conscrypt/cacerts}
        apex_identity=$(stat -c '%d:%i' "$apex_parent/com.android.conscrypt") || return 1
        for directory in "$apex_parent"/com.android.conscrypt@*; do
            [ -d "$directory/cacerts" ] || continue
            [ "$(stat -c '%d:%i' "$directory")" != "$apex_identity" ] || destinations="$destinations $MODDIR/apex/${directory##*/}/cacerts $MODDIR/system/apex/${directory##*/}/cacerts"
        done
    fi
    for destination in $destinations; do
        mkdir -p "$destination" || return 1
        cp -p "$MODULE_CERT_DIR"/* "$destination/" || return 1
        set_cert_permissions "$destination" "$SYSTEM_SOURCE" || return 1
    done
}

clean_builtin_outputs() {
    local directory file
    for directory in "$MODDIR/system/etc/security/cacerts" "$MODDIR"/apex/*/cacerts "$MODDIR"/system/apex/*/cacerts; do
        [ -d "$directory" ] || continue
        for file in "$directory"/*; do [ ! -f "$file" ] || rm -f "$file" || return 1; done
        # An empty stale APEX alias can still be overlaid by a mount provider.
        # Prune only empty generated directories; retain unrelated content.
        rmdir "$directory" "${directory%/cacerts}" 2>/dev/null || :
    done
}

verify_processes() {
    local pid namespace init_namespace seen result=0 attempt=0 pids detail status name
    local expected_namespace_store namespace_script
    namespace_script=$(cat "$MODDIR/sh/namespace.sh") || return 1
    expected_namespace_store=$(namespace_store_manifest) || {
        print_log 'ERROR: cannot snapshot prepared certificate contents'; return 1;
    }
    # Never repair from a provider result that is missing or corrupt in init.
    namespace=$(readlink /proc/1/ns/mnt) || return 1
    if ! detail=$(check_process_namespace 1 "$namespace" 2>&1); then
        print_log "ERROR: init namespace verification failed namespace=$namespace $detail"
        return 1
    fi
    print_log "Verified namespace $namespace pid=1"
    init_namespace=$namespace
    # Re-snapshot when a zygote exits during verification. A vanished process
    # is neither evidence of a valid mount nor a permanent failed PID.
    while [ "$attempt" -lt 3 ]; do
        attempt=$((attempt + 1))
        seen=" $init_namespace "
        result=0
        pids=$(pidof zygote zygote64) || pids=''
        [ -n "$pids" ] || { print_log 'ERROR: no primary zygote available'; return 1; }
        pids="$pids $(pidof webview_zygote 2>/dev/null) $(ps -A -o PID,NAME | awk '$2 ~ /_zygote$/ {print $1}')"
        for pid in $pids; do
            namespace=$(readlink "/proc/$pid/ns/mnt" 2>/dev/null) || {
                print_log "Retry: process disappeared before namespace check pid=$pid"
                result=1; continue;
            }
            case "$seen" in *" $namespace "*) continue ;; esac
            name=$(process_name "$pid")
            detail=$(check_process_namespace "$pid" "$namespace" 2>&1)
            status=$?
            if [ "$status" -eq 0 ]; then
                seen="$seen$namespace "
                print_log "Verified namespace $namespace pid=$pid name=$name $detail"
            else
                print_log "ERROR: namespace verification failed pid=$pid name=$name namespace=$namespace status=$status $detail"
                result=1
            fi
        done
        pids=$(pidof zygote zygote64) || pids=''
        [ -n "$pids" ] || result=1
        for pid in $pids; do
            namespace=$(readlink "/proc/$pid/ns/mnt" 2>/dev/null) || { result=1; continue; }
            case "$seen" in *" $namespace "*) ;; *) result=1 ;; esac
        done
        [ "$result" -ne 0 ] || return 0
        [ "$attempt" -ge 3 ] || sleep 1
    done
    return 1
}

namespace_store_manifest() (
    local file name hashes
    cd "$MODULE_CERT_DIR" || return 1
    set --
    for file in *; do
        name=$file
        [ -f "$file" ] && valid_cert_name "$name" || return 1
        set -- "$@" "$name"
    done
    [ "$#" -gt 0 ] || return 1
    hashes=$(sha256sum "$@") || return 1
    printf '%s\n' "$hashes" | awk -v expected="$#" 'NF != 2 || length($1) != 64 || $1 ~ /[^0-9a-f]/ {bad=1; next} {print $1 " " $2} END {if (bad || NR != expected) exit 1}'
)

check_process_namespace() {
    local pid="$1" namespace="$2" output
    output=$(ns_run "$pid" /system/bin/sh -c "$namespace_script" namespace-check \
        verify "$SYSTEM_SOURCE" "$expected_namespace_store" "$CURRENT_MODE" "$namespace" 2>&1)
    if [ "$?" -eq 0 ]; then return 0; fi
    printf '%s\n' "$output"
    # A correct store needs no bind or dependency on the module directory in
    # either mode. Only an explicit content failure permits a repair attempt.
    case "$output" in *reason=certificate_missing*|*reason=certificate_mismatch*|*reason=directory_missing*) ;;
        *reason=certificate_count*) [ "$CURRENT_MODE" = compatible ] || return 1 ;;
        *) return 1 ;; esac
    if [ "$pid" = 1 ]; then
        [ "$CURRENT_MODE" = compatible ] || return 1
        ns_run 1 /system/bin/sh "$MODDIR/sh/mount.sh" || return 1
        ns_run 1 /system/bin/sh -c "$namespace_script" namespace-check \
            verify "$SYSTEM_SOURCE" "$expected_namespace_store" compatible "$namespace"
        return $?
    fi
    # Propagate only init's already validated store into a missing child view.
    # The standalone helper revalidates it without reopening module files.
    ns_run "$pid" /system/bin/sh -c "$namespace_script" namespace-repair \
        repair "$SYSTEM_SOURCE" "$expected_namespace_store" "$CURRENT_MODE" "$namespace" "/proc/1/root$SYSTEM_SOURCE"
}

process_name() {
    local name
    name=$(tr '\000' '\n' 2>/dev/null < "/proc/$1/cmdline" | head -n1)
    [ -n "$name" ] || name=$(cat "/proc/$1/comm" 2>/dev/null)
    printf '%s\n' "$name"
}

load_runtime_mode() {
    [ -f "$RUNTIME" ] && [ "$(sed -n 's/^boot_id=//p' "$RUNTIME")" = "$BOOT_ID" ] || return 1
    CURRENT_MODE=$(sed -n 's/^effective_mode=//p' "$RUNTIME")
    CONFIGURED_MODE=$(sed -n 's/^configured_mode=//p' "$RUNTIME")
    MODE_REASON=$(sed -n 's/^mode_reason=//p' "$RUNTIME")
    case "$CURRENT_MODE" in compatible|builtin) ;; *) return 1 ;; esac
}

lock_state() {
    local binary
    exec 9> "$MODDIR/state.lock" || return 1
    for binary in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox; do
        # Android mksh marks persistent descriptors close-on-exec. Explicit
        # duplication exposes the same open file description to flock while
        # keeping its lock alive in this shell after flock exits.
        [ ! -x "$binary" ] || { "$binary" flock -x 9 9>&9; return $?; }
    done
    flock -x 9 9>&9
}
