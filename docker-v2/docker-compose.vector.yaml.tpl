# Vector 服务：每个实例独占缓冲目录（${DATA_PATH}/vector-N），禁止使用 --scale
# 调整实例数请执行 ./configure.sh <运行目录> --vector N
x-vector: &vector
  networks:
    - swanlab-net
  restart: unless-stopped
  logging:
    options:
      max-size: 50m
      max-file: "3"
  image: repo.swanlab.cn/public/vector:0.61.0-debian
  # 0.57 起默认关闭配置内环境变量插值，启动前渲染环境变量占位符
  entrypoint: ["/bin/bash", "/etc/vector/render.sh"]
  stop_grace_period: 60s
  depends_on:
    clickhouse:
      condition: service_healthy
      required: false
  environment:
    CLICKHOUSE_HOST: ${CLICKHOUSE_HOST:-clickhouse}
    CLICKHOUSE_PORT: ${CLICKHOUSE_HTTP_PORT:-8123}
    CLICKHOUSE_USER: ${CLICKHOUSE_USER:-swanlab}
    CLICKHOUSE_PASSWORD: ${CLICKHOUSE_PASSWORD}
    CLICKHOUSE_DB: ${CLICKHOUSE_DATABASE:-app}
    VECTOR_BUFFER_MAX_SIZE: ${VECTOR_BUFFER_MAX_SIZE:-10737418240}
  labels:
    - "traefik.enable=true"
    - "traefik.http.routers.swanlab-vector.rule=Path(`/vector`) || PathPrefix(`/vector/`)"
    - "traefik.http.routers.swanlab-vector.entrypoints=internal"
    - "traefik.http.routers.swanlab-vector.service=swanlab-vector"
    - "traefik.http.routers.swanlab-vector.middlewares=swanlab-vector-strip@docker"
    - "traefik.http.middlewares.swanlab-vector-strip.stripprefix.prefixes=/vector"
    - "traefik.http.services.swanlab-vector.loadbalancer.server.port=8686"
    - "traefik.http.services.swanlab-vector.loadbalancer.healthcheck.path=/ping"
    - "traefik.http.services.swanlab-vector.loadbalancer.healthcheck.interval=5s"
    - "traefik.http.services.swanlab-vector.loadbalancer.healthcheck.timeout=2s"
  healthcheck:
    test:
      - CMD-SHELL
      - >-
        bash -ec 'exec 3<>/dev/tcp/127.0.0.1/8686;
        printf "GET /ping HTTP/1.0\r\nHost: localhost\r\n\r\n" >&3;
        IFS= read -r status <&3; [[ "$$status" == *" 200 "* ]]'
    interval: 10s
    timeout: 5s
    retries: 3

services:
@@VECTOR_SERVICES@@
