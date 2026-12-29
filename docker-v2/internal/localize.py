"""One-time import from the original docker-v2 external services (Python 3.9+)."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess as sp
import sys
import tempfile
import time
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

SERVICES = ("postgres", "redis", "clickhouse", "minio")


def run(args, *, data=None, env=None, timeout=None):
    # Never echo command arguments, credentials, or the full Compose model.
    return sp.run(args, input=data, stdout=sp.PIPE, stderr=sp.PIPE, check=True,
                  env={**os.environ, **(env or {})}, timeout=timeout).stdout


def model(directory):
    return json.loads(sp.check_output(["docker", "compose", "config", "--no-path-resolution", "--format", "json"],
                                      cwd=directory))["services"]


def external(services):
    server = services["swanlab-server"]["environment"]
    house = services["swanlab-house"]["environment"]
    remote = {
        "postgres": urlsplit(server["DATABASE_URL"]).hostname != "postgres",
        "redis": urlsplit(server["REDIS_URL"]).hostname != "redis",
        "clickhouse": house["SH_DB_HOST"] != "clickhouse",
        "minio": server["SS_STORAGE_TYPE"] == "remote",
    }
    # The installer disabled exactly the profiles for external services.
    if any(remote[k] == (k in services) for k in SERVICES):
        raise ValueError("外接连接与启用的服务不一致，请核对 COMPOSE_PROFILES")
    return [k for k in SERVICES if remote[k]]


def stream(source, target, env):
    with sp.Popen(source, stdout=sp.PIPE, stderr=sp.DEVNULL,
                  env={**os.environ, **env}) as reader:
        try:
            sp.run(target, stdin=reader.stdout, stdout=sp.DEVNULL,
                   stderr=sp.DEVNULL, check=True)
        finally:
            reader.stdout.close()
        if reader.wait():
            raise RuntimeError("读取源数据失败")


def pg_url(url):
    parts = urlsplit(url)
    options = []
    for key, val in parse_qsl(parts.query):
        if key == "schema" and val != "public":
            raise ValueError("非 public schema 需手动迁移")
        if key not in ("schema", "connection_limit", "pool_timeout"):
            options.append((key, val))
    return urlunsplit(parts._replace(query=urlencode(options)))


def identifier(name):
    if not re.fullmatch(r"[A-Za-z_][A-Za-z_0-9]*", name):
        raise ValueError("不支持的 ClickHouse 标识符")
    return name


class Importer:
    def __init__(self, current, stage):
        self.source = model(current)
        self.names = external(self.source)
        self.local = model(stage)
        self.server = self.source["swanlab-server"]["environment"]
        self.house = self.source["swanlab-house"]["environment"]
        mount = self.local["redis"]["volumes"][0]
        if mount["type"] != "bind":
            raise ValueError("DATA_PATH 必须是绑定挂载路径")
        self.root = (current / mount["source"]).parent.resolve()
        for name in SERVICES:
            if name not in self.names:
                old = self.source[name]["volumes"][0]
                new = self.local[name]["volumes"][0]
                if old["type"] != "bind" or (current / old["source"]).resolve() != (current / new["source"]).resolve():
                    raise ValueError(f"{name} 本地挂载路径改变，已中止")

    def client(self, name, program, *args, env=None, network="swanlab-net"):
        cmd = ["docker", "run", "--rm", "--pull", "never", "--network", network,
               "--label", "traefik.enable=false", "--entrypoint", program]
        for key in env or {}:
            cmd.extend(["-e", key])
        return cmd + [self.local[name]["image"], *args]

    def postgres(self, dest=None):
        env = {"SOURCE_URL": pg_url(self.server["DATABASE_URL"])}
        cmd = self.client("postgres", "sh", "-ec",
                          'exec pg_dump --no-owner --no-acl "$@" --dbname="$SOURCE_URL"',
                          "dump", env=env)
        if not dest:
            run(cmd + ["--schema-only", "--file=/dev/null"], env=env, timeout=90)
            size = self.client("postgres", "sh", "-ec",
                               'exec psql -XAt --dbname="$SOURCE_URL" -c "SELECT pg_database_size(current_database())"',
                               env=env)
            return int(run(size, env=env, timeout=30))
        # pg_restore commits only after the entire archive has been restored.
        stream(cmd + ["-Fc"], dest + ["pg_restore", "--single-transaction", "--exit-on-error",
                                     "--no-owner", "--no-acl", "-U", "swanlab", "-d", "app"], env)
        if run(dest + ["psql", "-U", "swanlab", "-d", "app", "-Atc",
                       "SELECT to_regclass('public._prisma_migrations')"]).strip() == b"":
            raise ValueError("未找到业务迁移记录")

    def redis(self, dest=None):
        env = {"SOURCE_URL": self.server["REDIS_URL"]}
        cmd = self.client("redis", "sh", "-ec",
                          'exec redis-cli -e -u "$SOURCE_URL" "$@"', "redis", env=env)
        if not dest:
            run(cmd + ["SCAN", "0", "COUNT", "1"], env=env, timeout=45)
            return
        # Use the client in the temporary Redis container for repeated requests.
        src = ["docker", "exec", "-e", "SOURCE_URL", dest[-1], "sh", "-ec",
               'exec redis-cli -e -u "$SOURCE_URL" "$@"', "redis"]
        cursor = "0"
        while True:
            cursor, keys = json.loads(run(src + ["--json", "SCAN", cursor, "COUNT", "500"], env=env))
            for key in keys:
                ttl = int(run(src + ["PTTL", key], env=env))
                if ttl in (-2, 0):
                    continue
                start = time.monotonic()
                dump = run(src + ["--raw", "-D", "", "DUMP", key], env=env)
                if not dump:
                    continue
                if ttl > 0:
                    ttl -= int((time.monotonic() - start) * 1000)
                    if ttl <= 0:
                        continue
                result = run(dest + ["redis-cli", "-e", "-X", "payload", "RESTORE", key,
                                     str(max(0, ttl)), "payload", "REPLACE"], data=dump)
                if result.strip() != b"OK":
                    raise RuntimeError("Redis RESTORE 失败")
            if str(cursor) == "0":
                break
        run(dest + ["redis-cli", "-e", "SAVE"])

    def clickhouse(self, dest=None):
        h = self.house
        database = identifier(h["SH_DB_NAME"])
        env = {"CLICKHOUSE_PASSWORD": h["SH_DB_PASSWORD"]}
        src = self.client("clickhouse", "sh", "-ec",
                          'exec clickhouse-client --password "$CLICKHOUSE_PASSWORD" "$@"',
                          "source", "--host", h["SH_DB_HOST"],
                          "--port", h["SH_DB_PORT"], "--user", h["SH_DB_USERNAME"],
                          "--database", database, "--query", env=env)
        tables = json.loads(run(src + [
            "SELECT name,engine,create_table_query FROM system.tables WHERE database=currentDatabase() "
            "ORDER BY engine IN ('View','MaterializedView'),name FORMAT JSON"], env=env, timeout=60))["data"]
        if not tables:
            raise ValueError("未找到可读取的表")
        for table in tables:
            identifier(table["name"])
            if not re.fullmatch(r"(?:Replacing|Aggregating|Summing|Collapsing)?MergeTree|View|MaterializedView", table["engine"]):
                raise ValueError("不支持的 ClickHouse 表引擎")
        if not dest:
            return int(run(src + ["SELECT sum(bytes_on_disk) FROM system.parts "
                                  "WHERE active AND database=currentDatabase()"], env=env, timeout=45))
        local = dest + ["sh", "-ec", 'exec clickhouse-client --user swanlab --password "$CLICKHOUSE_PASSWORD" --query "$1"', "local"]
        run(local + ["CREATE DATABASE IF NOT EXISTS app"])
        # Load physical tables before creating views so inserts are not replayed twice.
        for table in tables:
            name = identifier(table["name"])
            ddl = re.sub(r'(?<![\w])`?' + database + r'`?\.', "app.", table["create_table_query"])
            if not re.match(r"^CREATE (?:TABLE|VIEW|MATERIALIZED VIEW) app\.", ddl):
                raise ValueError("无法确认 ClickHouse 建表语句的目标数据库")
            run(local + [ddl])
            if table["engine"].endswith("View"):
                continue
            stream(src + [f"SELECT * FROM {name} FORMAT Native"],
                   local + [f"INSERT INTO app.{name} FORMAT Native"], env)
            if run(src + [f"SELECT count() FROM {name}"], env=env) != run(local + [f"SELECT count() FROM app.{name}"]):
                raise RuntimeError("ClickHouse 行数不一致")

    def minio(self, dest=None):
        total = 0
        for scope in ("PUBLIC", "PRIVATE"):
            prefix = f"SS_{scope}_STORAGE_"
            def get(key):
                return self.server[prefix + key]
            scheme = "https" if get("USE_SSL") == "true" else "http"
            env = {"ENDPOINT": f"{scheme}://{get('ENDPOINT')}:{get('PORT')}",
                   "BUCKET": get("BUCKET"), "KEY": self.server["ACCESS_KEY"],
                   "SECRET": self.server["SECRET_KEY"],
                   "STYLE": "on" if get("PATH_STYLE") == "true" else "off"}
            network = "swanlab-net"
            script = '''mc alias set src "$ENDPOINT" "$KEY" "$SECRET" --path "$STYLE" >/dev/null
mc du --json "src/$BUCKET"'''
            if dest:
                network = "container:" + dest[-1]
                env.update(PASSWORD=self.local["minio"]["environment"]["MINIO_ROOT_PASSWORD"],
                           TARGET="swanlab-" + scope.lower())
                script += '''
mc alias set dst http://127.0.0.1:9000 swanlab "$PASSWORD" >/dev/null
mc mb "dst/$TARGET" >/dev/null
mc mirror --quiet "src/$BUCKET" "dst/$TARGET" >/dev/null
diff=$(mc diff "src/$BUCKET" "dst/$TARGET")
test -z "$diff"
mc du --json "dst/$TARGET"'''
            output = run(self.client("minio-init", "sh", "-ec", script, env=env, network=network),
                         env=env, timeout=None if dest else 120)
            stats = [json.loads(line) for line in output.splitlines()]
            if len(stats) != (2 if dest else 1) or any(row["status"] != "success" for row in stats):
                raise ValueError("对象统计失败")
            if any(stats[0][key] != stats[-1][key] for key in ("size", "objects")):
                raise ValueError("对象数量或总大小不一致")
            total += stats[0]["size"]
        return total

    def check_paths(self):
        for name in self.names:
            path = self.root / name
            if path.is_symlink() or (path.exists() and any(path.iterdir())):
                raise ValueError(f"{path} 已有数据，不能覆盖")

    def check(self):
        self.check_paths()
        parent = next(p for p in (self.root, *self.root.parents) if p.exists())
        free = shutil.disk_usage(parent).free
        print(f"本地数据目录 {self.root}，可用空间 {free // 2**30} GiB")
        estimate = 0
        for name in self.names:
            try:
                estimate += getattr(self, name)() or 0
                print(f"{name} 源端读取检查通过")
            except (sp.SubprocessError, ValueError, RuntimeError, KeyError):
                print(f"警告：{name} 源端检查未通过或本机缺少客户端镜像。正式操作会重试，失败则启用空实例。")

        print(f"已统计的源数据约 {estimate / 2**30:.2f} GiB，不含 Redis、未能读取的服务和导入临时空间")
        if estimate >= free:
            raise ValueError("本机可用空间不足，请先扩容")

    def copy(self, report, copy_redis):
        self.check_paths()
        self.root.mkdir(parents=True, exist_ok=True)
        work = Path(tempfile.mkdtemp(prefix=".localize-", dir=self.root))
        ready = []
        for name in self.names:
            print(f"正在迁移 {name}", flush=True)
            if name == "redis" and not copy_redis:
                report.write("redis：未确认独占，需手动迁移本部署的键。\n")
                continue
            service = self.local[name]
            mount = service["volumes"][0]["target"]
            path = work / name
            source = path / "data" if name == "postgres" else path
            source.mkdir(parents=True)
            env = service.get("environment", {})
            network = "swanlab-net" if name in ("redis", "minio") else "none"
            cmd = ["docker", "run", "--pull", "never", "-d", "--network", network,
                   "--label", "traefik.enable=false", "-v", f"{source}:{mount}"]
            for key in env:
                cmd.extend(["-e", key])
            cid = run(cmd + [service["image"], *(service.get("command") or [])], env=env).decode().strip()
            try:
                dest = ["docker", "exec", "-i", cid]
                health = service["healthcheck"]["test"]
                probe = ["sh", "-c", health[1]] if health[0] == "CMD-SHELL" else health[1:]
                if name == "postgres":
                    # The entrypoint runs a temporary socket-only server during initdb.
                    probe = ["pg_isready", "-h", "127.0.0.1", "-U", "swanlab", "-d", "app"]
                for _ in range(90):
                    try:
                        run(dest + probe, timeout=8)
                        break
                    except sp.SubprocessError:
                        time.sleep(2)
                else:
                    raise RuntimeError(f"临时 {name} 实例无法启动")
                try:
                    getattr(self, name)(dest)
                    ready.append(name)
                except (sp.SubprocessError, ValueError, RuntimeError, KeyError):
                    report.write(f"{name}：复制或校验失败，需手动迁移。未启用的临时数据位于 {path}\n")
                    report.flush()
                    print(f"警告：{name} 将启用空实例", flush=True)
            finally:
                run(["docker", "stop", "-t", "60", cid])
                run(["docker", "rm", cid])
        self.check_paths()
        for name in ready:
            (work / name).rename(self.root / name)
        if not any(work.iterdir()):
            work.rmdir()


def main(action, current, *args):
    if action == "plan":
        print(*external(model(current)))
        return
    job = Importer(Path(current), Path(args[0]))
    if action == "check":
        job.check()
    elif action == "copy":
        if job.names != args[3].split():
            raise ValueError("预检后外接服务发生改变，请重新执行")
        with open(args[1], "x") as report:
            job.copy(report, args[2] == "yes")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (sp.SubprocessError, OSError, KeyError, ValueError, RuntimeError) as error:
        sys.exit(str(error) if isinstance(error, (ValueError, RuntimeError)) else
                 f"本地化失败 ({type(error).__name__})，请检查 Compose 配置、镜像及目录权限")
