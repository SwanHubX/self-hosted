#!/bin/bash
# 由 upgrade.sh 加载。仅处理恢复到 Fluent Bit 的备份。
set -e

validate_legacy_deployment "$ROLLBACK_DIR"
CURRENT_STATE=$(detect_deployment_state "$TARGET_DIR")
RESTORE_DIR="$ROLLBACK_DIR"
MODE=legacy
case "$CURRENT_STATE" in
  legacy)
    validate_legacy_deployment "$TARGET_DIR"
    if grep -q 'legacy-storage.service=swanlab-s3' "$TARGET_DIR/docker-compose.yaml" &&
       ! grep -q 'legacy-storage.service=swanlab-s3' "$ROLLBACK_DIR/docker-compose.yaml"; then
      die "不能使用旧数据服务配置覆盖当前数据服务，请使用回滚后的业务配置备份"
    fi
    ;;
  v2)
    [ "${ROLLBACK_DIR%/*}" = "$TARGET_DIR/backups" ] &&
      grep -Fxq "dir=$TARGET_DIR" "$ROLLBACK_DIR/metadata.txt" &&
      grep -Fq 'from=docker(fluent-bit)' "$ROLLBACK_DIR/metadata.txt" \
      || die "请使用本部署的 backups/pre-migrate-<时间戳> 备份"
    check_no_cross_arch_override "$TARGET_DIR"
    check_no_cross_arch_override "$ROLLBACK_DIR"
    validate_env "$TARGET_DIR/.env" || die "当前配置无效"
    stage_transition
    RESTORE_DIR="$STAGE"
    prepare_legacy_app "$TARGET_DIR" "$ROLLBACK_DIR" "$RESTORE_DIR"
    before=$(data_service_hashes "$TARGET_DIR" "$TARGET_DIR") || die "无法解析当前数据服务"
    after=$(data_service_hashes "$TARGET_DIR" "$RESTORE_DIR") || die "无法解析回滚后的数据服务"
    [ "$before" = "$after" ] || die "回滚会改变当前数据服务配置，已中止，当前服务未修改"
    MODE=to_legacy
    if [ -f "$ROLLBACK_DIR/fluent-bit.conf" ]; then cp "$ROLLBACK_DIR/fluent-bit.conf" "$RESTORE_DIR/"; fi
    ;;
  *) die "无法识别当前部署架构" ;;
esac
preflight_transition "$RESTORE_DIR" legacy
log_info "运行目录: $TARGET_DIR"
log_info "旧版备份: $ROLLBACK_DIR"
if [ "$CURRENT_STATE" = v2 ]; then
  log_warn "回滚期间网页和实验上传会中断，请先暂停上报。"
  log_warn "只回退业务版本，保留当前数据库、实验、指标和文件。已删除的数据不会恢复。"
  log_warn "旧版可能无法显示新版创建的部分图表和指标，包含这些图表的分组也可能无法加载。"
  log_warn "访问端口和业务配置将恢复到升级前的设置。新版的域名、网关、实例数量和指标采集设置将不再生效。"
else
  log_warn "将重启服务并恢复旧版配置，不会回退数据库。"
fi
if [ "$CURRENT_STATE" = legacy ] && [ -f "$ROLLBACK_DIR/fluent-bit.conf" ]; then
  log_warn "实验指标将按备份时的规则采集，之后修改的采集规则不再生效。"
fi
read -r -p "确认回滚? (y/N): " CONFIRM || die "已取消"
[[ "$CONFIRM" =~ ^[Yy]$ ]] || die "已取消"
backup_transition "$TARGET_DIR" rollback
run_transition "$TARGET_DIR" "$RESTORE_DIR" "$MODE"
log_ok "已恢复旧版业务，操作前配置备份位于 $BACKUP_DIR"
