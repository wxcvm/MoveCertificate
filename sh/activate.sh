#!/system/bin/sh
MODDIR=${0%/sh/*}
. "$MODDIR/sh/runtime.sh"
init_paths && load_runtime_mode || exit 1
if [ "$CURRENT_MODE" = compatible ]; then
    boot_mark mount_source_start
    prepare_mount_source || exit 1
    boot_mark mount_source_end
    boot_mark bind_verify_start
    mount_in_current_namespace "$TEMP_DIR" || exit 1
    boot_mark bind_verify_end
else
    verify_cert_mount "$SYSTEM_SOURCE" builtin
fi
