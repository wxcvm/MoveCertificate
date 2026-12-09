#!/system/bin/sh
MODDIR=${0%/*}
. "$MODDIR/sh/runtime.sh"
init_paths && load_runtime_mode || exit 1
trap 'cp -f "$LOG_PATH" /data/local/tmp/MoveCertificate.log; chmod 600 /data/local/tmp/MoveCertificate.log' EXIT
# Runtime configuration is a snapshot of this boot, not a newly selected mode.
state=$(sed -n 's/^state=//p' "$RUNTIME")
case "$state" in
    prepared|ready) ;;
    failed)
        reason=$(sed -n 's/^reason=//p' "$RUNTIME")
        case "$reason" in initial_mount_failed|post_mount_failed) ;;
            *) exit 1 ;; esac
        print_log "Retrying early mount failure after boot: $reason"
        ;;
    *) exit 1 ;;
esac
if [ "$(cat "$MODDIR/state/boot_id" 2>/dev/null)" != "$BOOT_ID" ]; then
    write_runtime failed prepared_boot_mismatch
    print_log 'ERROR: prepared certificate store does not belong to this boot'
    exit 1
fi
attempt=0
while [ "$(getprop sys.boot_completed)" != 1 ] && [ "$attempt" -lt 60 ]; do
    sleep 2
    attempt=$((attempt + 1))
done
lock_state || exit 1
if [ "$(getprop sys.boot_completed)" != 1 ]; then
    write_runtime failed boot_timeout
    print_log 'ERROR: boot completion timed out'
    exit 1
fi
boot_mark process_verify_start
if verify_processes; then
    boot_mark process_verify_end
    write_runtime ready
    print_log 'Certificates verified in init and zygote namespaces'
else
    boot_mark process_verify_failed
    write_runtime failed process_verification_failed
    print_log 'ERROR: final namespace verification failed'
    exit 1
fi
