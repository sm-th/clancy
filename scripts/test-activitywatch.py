import datetime as dt
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen


def exercise(watcher: Path, work: Path) -> None:
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    archive = work / "history.sqlite3"
    state = work / "cursor.json"
    identity = "8d6e850f-aae6-4da9-837f-20e166c35189"
    start = 1_700_000_000
    env = {**os.environ, "HOME": str(work), "AW_API_KEY": ""}
    args = [str(watcher), "--once", "--archive", str(archive), "--state", str(state), "--port", str(port)]

    def request(path: str, data=None):
        body = None if data is None else json.dumps(data).encode()
        req = Request(f"http://127.0.0.1:{port}/api/0/{path}", data=body, headers={"Content-Type": "application/json"})
        try:
            with urlopen(req, timeout=3) as response:
                return json.load(response)
        except HTTPError as error:
            details = error.read(4_096).decode(errors="replace")
            raise RuntimeError(f"ActivityWatch HTTP {error.code} for {path}: {details}") from error

    db = sqlite3.connect(archive)
    db.executescript("""
        CREATE TABLE archive (archive_id TEXT NOT NULL);
        CREATE TABLE readings (
            id INTEGER PRIMARY KEY, app_name TEXT, bundle_id TEXT, text TEXT,
            first_seen REAL, last_seen REAL, closed INTEGER
        );
        CREATE VIEW clancy_archive_v1 AS SELECT archive_id FROM archive;
        CREATE VIEW clancy_export_v1 AS
            SELECT archive_id, id, app_name, bundle_id, text, first_seen, last_seen
            FROM readings CROSS JOIN archive WHERE closed = 1 AND text != '';
    """)
    db.execute("INSERT INTO archive VALUES (?)", (identity,))
    db.executemany("INSERT INTO readings VALUES (?, 'Editor', 'example.editor', ?, ?, ?, ?)", [
        (1, "First context", start, start + 6, 1),
        (2, "Single capture", start + 20, start + 20, 1),
        (3, "Still being observed", start + 40, start + 42, 0),
    ])
    db.commit()
    failed = subprocess.run(args, env=env, timeout=15, capture_output=True)
    assert failed.returncode != 0, "An offline server must not be treated as successful delivery"

    # The upstream SQLite storage opens its connection on the startup thread.
    # Serve the real ActivityWatch application on that thread for this test.
    serve = """
import sys
from aw_datastore import get_storage_methods
from aw_server.server import create_app

host = "127.0.0.1"
app = create_app(host, testing=True, storage_method=get_storage_methods()["sqlite"])
app.run(host=host, port=int(sys.argv[1]), threaded=False, debug=False, use_reloader=False)
"""
    with (work / "server.log").open("w+") as logs:
        server = subprocess.Popen(
            [sys.executable, "-c", serve, str(port)],
            cwd=work, env=env, stdout=logs, stderr=subprocess.STDOUT,
        )
        try:
            for _ in range(100):
                try:
                    host = request("info")["hostname"]
                    break
                except OSError:
                    if server.poll() is not None:
                        logs.seek(0)
                        raise RuntimeError(logs.read())
                    time.sleep(0.1)
            else:
                raise RuntimeError("ActivityWatch did not start")

            bucket = f"buckets/aw-watcher-clancy_{host}"
            events = f"{bucket}/events"
            window_bucket = f"buckets/aw-watcher-window_{host}"
            request(window_bucket, {"hostname": host, "type": "currentwindow", "client": "aw-watcher-window"})
            stamp = dt.datetime.fromtimestamp(start, dt.timezone.utc).isoformat()
            request(f"{window_bucket}/events", [{"timestamp": stamp, "duration": 60, "data": {"app": "Editor", "title": "Existing window"}}])

            def sync() -> None:
                subprocess.run(args, env=env, timeout=25, check=True)

            def by_id() -> dict:
                result = request(events)
                records = {e["data"]["source_id"]: e for e in result}
                assert len(records) == len(result), "Watcher duplicated an existing source id"
                return records

            sync()
            assert request(bucket)["type"] == "app.clancy.ocr"
            records = by_id()
            assert set(records) == {f"{identity}:1", f"{identity}:2"}, "A still-open observation must not be exported"
            single = records[f"{identity}:2"]
            assert single["duration"] == 1
            assert single["data"]["single_capture"] and single["data"]["confirmed_seconds"] == 0
            assert single["data"]["text"] == "Single capture"
            assert dt.datetime.fromisoformat(single["data"]["captured_at"].replace("Z", "+00:00")).timestamp() == start + 20

            db.execute("UPDATE readings SET closed=1, last_seen=? WHERE id=3", (start + 47,))
            db.commit()
            sync()
            final = by_id()[f"{identity}:3"]
            assert final["duration"] == 7
            assert final["data"]["confirmed_seconds"] == 7 and not final["data"]["single_capture"]
            assert final["data"]["app"] == "Editor" and final["data"]["bundle_id"] == "example.editor"
            assert dt.datetime.fromisoformat(final["data"]["last_confirmed_at"].replace("Z", "+00:00")).timestamp() == start + 47

            state.unlink()
            sync()
            assert len(by_id()) == 3, "Losing the local cursor must not duplicate remote observations"
            existing = request(f"{window_bucket}/events")
            assert len(existing) == 1 and existing[0]["data"] == {"app": "Editor", "title": "Existing window"}
            print("ActivityWatch received confirmed spans and single-capture markers, recovered after outage and cursor loss, and kept window history untouched.")
        except Exception:
            logs.seek(0)
            print(logs.read(), file=sys.stderr)
            raise
        finally:
            server.terminate()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
            db.close()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="clancy-aw-test-") as folder:
        exercise(Path(sys.argv[1]).resolve(), Path(folder))
