"""Focused checks for data promotion, source selection and import validation."""
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "docker-v2/internal"))
import localize


class LocalizationTests(unittest.TestCase):
    def setUp(self):
        self.job = localize.Importer.__new__(localize.Importer)
        self.job.local = {name: {"image": name, "volumes": [{"target": "/data"}],
                                 "healthcheck": {"test": ["CMD", "ping"]}}
                          for name in (*localize.SERVICES, "minio-init")}

    def test_partial_failure(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(localize, "run", return_value=b"cid"):
            self.job.root = Path(tmp)
            self.job.names = ["postgres", "redis", "clickhouse"]
            def copy_pg(dest):
                next(Path(tmp).glob(".localize-*/postgres/data")).joinpath("ok").touch()
            def fail_ch(dest):
                raise ValueError("incomplete copy")
            self.job.postgres = copy_pg
            self.job.clickhouse = fail_ch
            report = io.StringIO()
            self.job.copy(report, False)
            self.assertTrue((Path(tmp) / "postgres/data/ok").exists())
            for name in ("redis", "clickhouse"):
                self.assertIn(name, report.getvalue())
                self.assertFalse((Path(tmp) / name).exists())
            with self.assertRaises(ValueError):
                self.job.check_paths()

    def test_clickhouse_views_after_rows(self):
        self.job.house = dict(SH_DB_NAME="custom", SH_DB_PASSWORD="test", SH_DB_USERNAME="user",
                              SH_DB_HOST="ch", SH_DB_PORT="9000")
        events = []
        def client(cmd, **kwargs):
            query = cmd[-1]
            events.append(query)
            if "system.tables" in query:
                return json.dumps({"data": [
                    dict(name="scalar", engine="MergeTree", create_table_query="CREATE TABLE custom.scalar"),
                    dict(name="mv", engine="MaterializedView", create_table_query="CREATE MATERIALIZED VIEW custom.mv")
                ]})
            return b"12"
        with patch.object(localize, "run", client), patch.object(localize, "stream",
                side_effect=lambda src, dst, env: events.append(dst[-1])):
            self.job.clickhouse(["local"])
        self.assertLess(events.index("INSERT INTO app.scalar FORMAT Native"),
                        events.index("CREATE MATERIALIZED VIEW app.mv"))

    def test_separate_buckets_and_count_mismatch(self):
        self.job.server = {"ACCESS_KEY": "key", "SECRET_KEY": "secret"}
        self.job.local["minio"]["environment"] = {"MINIO_ROOT_PASSWORD": "pass"}
        for scope in ("PUBLIC", "PRIVATE"):
            for key, val in dict(ENDPOINT="s3", USE_SSL="true", PORT="443", PATH_STYLE="true",
                                 BUCKET=scope.lower()).items():
                self.job.server[f"SS_{scope}_STORAGE_{key}"] = val
        stat = b'{"status":"success","size":42,"objects":2}\n'
        with patch.object(localize, "run", return_value=stat * 2) as client:
            self.assertEqual(self.job.minio(["local"]), 84)
            for call in client.call_args_list:
                env = call.kwargs["env"]
                self.assertEqual(env["TARGET"], "swanlab-" + env["BUCKET"])
        with patch.object(localize, "run", return_value=stat + stat.replace(b"42", b"41")):
            with self.assertRaises(ValueError):
                self.job.minio(["local"])


if __name__ == "__main__":
    unittest.main()
