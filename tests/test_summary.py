from __future__ import annotations

from datetime import timedelta, timezone

from radar.cli import main
from radar.scorer import ScoringConfig, build_lead
from radar.store import Store
from radar.summary import already_sent_today, build_summary, format_summary, mark_sent_today

from .helpers import NOW, mention

IST = timezone(timedelta(hours=5, minutes=30))


def seed(settings, store, *specs):
    cfg = ScoringConfig.from_settings(settings)
    for title, snippet, kw in specs:
        m = mention(title, snippet, sub="CustomerSuccess", keyword=kw)
        store.upsert_mentions([m], now=NOW - timedelta(hours=2))
        store.save_lead(build_lead(m, cfg, NOW))


def scan_run(store, emails, errors=()):
    run = store.start_run("scan", NOW - timedelta(hours=1))
    store.finish_run(run, emails_read=emails, errors=list(errors), now=NOW)


def test_quiet_day_says_working_and_shows_closest_calls(settings):
    store = Store.memory()
    scan_run(store, 4)
    scan_run(store, 2, ["imap: cannot connect"])
    seed(settings, store, ("Career advice please", "SDR or CSM?", "customersuccess"),
         ("Friday vent", "rough week", "customersuccess"), ("NPS survey of park visitors", "", "nps survey"))
    s = build_summary(store, NOW)
    text = format_summary(s, NOW, IST)
    assert "Working. Last 24h: 2 scans (1 couldn't reach the inbox), 6 emails, 3 mentions." in text
    assert "Leads: none today -> nothing to reply to." in text
    assert "customersuccess 2" in text and "nps survey 1" in text
    assert "Closest calls:" in text and text.count("reddit.com") == 3


def test_lead_day_reports_leads_not_closest_calls(settings):
    store = Store.memory()
    scan_run(store, 1)
    seed(settings, store, ("What do you use for NPS surveys?", "small team", "nps tool"))
    text = format_summary(build_summary(store, NOW), NOW, IST)
    assert "Leads: High 1, Medium 0" in text
    assert "Closest calls" not in text


def test_no_scans_is_called_out(settings):
    text = format_summary(build_summary(Store.memory(), NOW), NOW, IST)
    assert "No scan ran in the last 24h" in text


def test_all_scans_failed_is_called_out(settings):
    store = Store.memory()
    scan_run(store, 0, ["imap: timed out"])
    assert "All 1 scans in the last 24h failed" in format_summary(build_summary(store, NOW), NOW, IST)


def test_old_activity_is_outside_the_window(settings):
    store = Store.memory()
    run = store.start_run("scan", NOW - timedelta(hours=30))
    store.finish_run(run, emails_read=9, now=NOW - timedelta(hours=30))
    assert build_summary(store, NOW).scans == 0


def test_once_per_day_guard():
    store = Store.memory()
    assert not already_sent_today(store, NOW, IST)
    mark_sent_today(store, NOW, IST)
    assert already_sent_today(store, NOW + timedelta(hours=3), IST)
    assert not already_sent_today(store, NOW + timedelta(days=1), IST)


def test_cli_sends_once_then_skips(settings, capsys):
    with Store.open(settings.db_path) as store:
        scan_run(store, 3)
    assert main(["daily-summary"], settings=settings) == 0
    assert "Radar daily check" in capsys.readouterr().out
    # Telegram is unreachable in tests, so the summary waits in delivery_failures, like any message.
    assert len(list(settings.delivery_failures_dir.glob("*_summary.txt"))) == 1
    assert main(["daily-summary"], settings=settings) == 0
    assert "already sent today" in capsys.readouterr().out
    assert len(list(settings.delivery_failures_dir.glob("*_summary.txt"))) == 1


def test_cli_dry_run_does_not_mark_sent(settings, capsys):
    with Store.open(settings.db_path) as store:
        scan_run(store, 3)
    assert main(["daily-summary", "--dry-run"], settings=settings) == 0
    with Store.open(settings.db_path) as store:
        assert store.get_state("daily_summary_date") is None
