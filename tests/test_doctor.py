"""Tests for totalray doctor (no systemd / network / real install needed)."""
import os
import sqlite3
import sys

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from totalray.doctor import FAIL, OK, WARN, format_report, run_checks


def _fake_run_factory(active=True):
    def run(cmd, timeout=5):
        if cmd[:2] == ["systemctl", "is-active"]:
            return (0, "active") if active else (3, "inactive")
        if cmd[:2] == ["sing-box", "version"]:
            return 0, "sing-box version 1.13.14"
        return 1, ""
    return run


def _make_db(path, subs=1, pool_b=2):
    con = sqlite3.connect(path)
    con.execute("CREATE TABLE subscriptions (id INTEGER, enabled INTEGER)")
    con.execute("CREATE TABLE configs (id INTEGER, removed INTEGER, pool TEXT)")
    for i in range(subs):
        con.execute("INSERT INTO subscriptions VALUES (?, 1)", (i,))
    for i in range(pool_b):
        con.execute("INSERT INTO configs VALUES (?, 0, 'b')", (i,))
    con.commit()
    con.close()


def test_missing_everything_reports_failures_with_hints(tmp_path):
    results = run_checks(
        config_path=str(tmp_path / "nope.yaml"),
        db_path=str(tmp_path / "nope.db"),
        data_dir=str(tmp_path),
        clash_listen="127.0.0.1:1",
        run=_fake_run_factory(active=False),
    )
    statuses = [s for s, _, _ in results]
    assert FAIL in statuses
    # every failure carries a next step
    assert all(hint for s, _, hint in results if s == FAIL)
    report, code = format_report(results)
    assert code == 1
    assert "problem(s) to fix" in report


def test_no_subscription_is_a_failure(tmp_path):
    cfg = tmp_path / "config.yaml"
    cfg.write_text("subscriptions: []\n")
    db = tmp_path / "totalray.db"
    _make_db(str(db), subs=0, pool_b=0)
    results = run_checks(
        config_path=str(cfg), db_path=str(db), data_dir=str(tmp_path),
        clash_listen="127.0.0.1:1", run=_fake_run_factory(active=True),
    )
    labels = {label: s for s, label, _ in results}
    assert labels["no subscription configured"] == FAIL
    assert any(s == WARN and "pool B" in label for s, label, _ in results)


def test_healthy_pool_and_subs_pass(tmp_path):
    cfg = tmp_path / "config.yaml"
    cfg.write_text("subscriptions: ['x']\n")
    db = tmp_path / "totalray.db"
    _make_db(str(db), subs=1, pool_b=3)
    results = run_checks(
        config_path=str(cfg), db_path=str(db), data_dir=str(tmp_path),
        clash_listen="127.0.0.1:1", run=_fake_run_factory(active=True),
    )
    labels = {label: s for s, label, _ in results}
    assert labels["1 subscription(s) configured"] == OK
    assert labels["verified pool has 3 config(s)"] == OK
    assert labels["totalray service running"] == OK
