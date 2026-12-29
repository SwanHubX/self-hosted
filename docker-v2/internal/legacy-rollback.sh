#!/bin/bash
# 由 upgrade.sh 加载。仅处理恢复到 Fluent Bit 的备份。
set -e
validate_legacy_deployment "$ROLLBACK_DIR"
CURRENT_STATE=$(detect_deployment_state "$TARGET_DIR")
case "$CURRENT_STATE" in
  legacy) validate_legacy_deployment "$TARGET_DIR" ;;
  v2)
    # 旧版 Redis、MinIO 和业务 schema 不能假定兼容新版数据。
    [ "${ROLLBACK_DIR%/*}" = "$TARGET_DIR/backups" ] &&
      grep -Fxq "dir=$TARGET_DIR" "$ROLLBACK_DIR/metadata.txt" &&
      grep -Fxq 'snapshot=complete' "$ROLLBACK_DIR/metadata.txt" \
      || die "跨架构回滚需要本部署使用 --snapshot 生成的迁移备份"
    check_snapshot_layout "$TARGET_DIR"
    check_snapshot_layout "$ROLLBACK_DIR"
    [ "$(env_get COMPOSE_PROFILES "$TARGET_DIR/.env")" = postgres,redis,clickhouse,minio ] \
      || die "跨架构回滚不支持外接数据服务"
    ;;
  *) die "无法识别当前部署架构" ;;
esac
if grep -q 'fluent-bit.conf:/conf/' "$ROLLBACK_DIR/docker-compose.yaml"; then
  [ -f "$ROLLBACK_DIR/fluent-bit.conf" ] || die "备份缺少 fluent-bit.conf"
fi
(cd "$ROLLBACK_DIR" && docker compose config --quiet) || die "旧版备份配置无效"
log_info "运行目录: $TARGET_DIR"
log_info "旧版备份: $ROLLBACK_DIR"
if [ "$CURRENT_STATE" = v2 ]; then
  log_warn "将停服并恢复迁移时的数据库和对象存储。迁移后的写入将不再可见，当前数据会保存在回滚前备份中。"
else
  log_warn "将重启服务并恢复旧版配置，不会回退数据库。"
fi
read -r -p "确认回滚? (y/N): " CONFIRM || die "已取消"
[[ "$CONFIRM" =~ ^[Yy]$ ]] || die "已取消"
pull_images "$ROLLBACK_DIR" "$OFFLINE" || die "旧版镜像不可用"

PRE_ROLLBACK="$TARGET_DIR/backups/pre-rollback-$(date +%Y%m%d%H%M%S)"
mkdir -p "$TARGET_DIR/backups"
mkdir -m 700 "$PRE_ROLLBACK"
cp "$TARGET_DIR/docker-compose.yaml" "$TARGET_DIR/.env" "$PRE_ROLLBACK/"
for file in docker-compose.vector.yaml docker-compose.override.yaml fluent-bit.conf config; do
  if [ -e "$TARGET_DIR/$file" ]; then cp -a "$TARGET_DIR/$file" "$PRE_ROLLBACK/"; fi
done
log_info "回滚前备份: $PRE_ROLLBACK"
if [ "$CURRENT_STATE" = v2 ]; then
  # 先复制到临时位置，空间不足或权限错误时不触碰运行中的部署。
  cp -a "$ROLLBACK_DIR/data" "$PRE_ROLLBACK/restore" || die "无法准备数据快照，服务未停止"
  pause_house "$TARGET_DIR" || die "暂停写入失败"
  if ! wait_vector_buffers_drained "$TARGET_DIR"; then
    resume_house "$TARGET_DIR" || log_warn "请手动恢复 swanlab-house"
    die "Vector 缓冲尚未排空，已中止回滚"
  fi
  stop_vector_services "$TARGET_DIR" || die "停止 Vector 失败"
  (cd "$TARGET_DIR" && docker compose down) || die "停止 docker-v2 失败"
  mv "$TARGET_DIR/data" "$PRE_ROLLBACK/data"
  if ! mv "$PRE_ROLLBACK/restore" "$TARGET_DIR/data"; then
    mv "$PRE_ROLLBACK/data" "$TARGET_DIR/data"
    die "快照恢复失败，已放回原数据目录"
  fi
  rm -f "$TARGET_DIR/docker-compose.vector.yaml"
fi
cp "$ROLLBACK_DIR/docker-compose.yaml" "$ROLLBACK_DIR/.env" "$TARGET_DIR/"
for file in fluent-bit.conf docker-compose.override.yaml; do
  if [ -f "$ROLLBACK_DIR/$file" ]; then
    cp "$ROLLBACK_DIR/$file" "$TARGET_DIR/"
  elif [ "$file" = docker-compose.override.yaml ]; then
    rm -f "$TARGET_DIR/$file"
  fi
done
start_legacy_services "$TARGET_DIR" || die "旧版启动失败，回滚前备份位于 $PRE_ROLLBACK"
log_ok "旧版 Docker 已恢复，回滚前备份位于 $PRE_ROLLBACK"
