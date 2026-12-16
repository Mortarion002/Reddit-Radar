"""Daily summary: a short Telegram note that the radar ran, even on days with nothing to reply to.

Without it, a day with no leads looks exactly like a day the radar was broken.
"""

from __future__ import annotations

import json
from collections import Counter
from dataclasses import dataclass, field
from datetime import datetime, timedelta, tzinfo

from .digest import esc
from .store import Store, iso

SUMMARY_STATE_KEY = "daily_summary_date"
CLOSEST_CALLS = 3


@dataclass
class DailySummary:
    hours: float
    scans: int = 0
    failed_scans: int = 0
    emails_read: int = 0
    mentions: int = 0
    tiers: Counter = field(default_factory=Counter)
    keywords: Counter = field(default_factory=Counter)
    drafts_sent: int = 0
    closest: list[tuple[str, float, str, str, str]] = field(default_factory=list)  # tier, score, sub, title, url
    waiting_messages: int = 0


def build_summary(store: Store, now: datetime, hours: float = 24, waiting_messages: int = 0) -> DailySummary:
    since = iso(now - timedelta(hours=hours))
    s = DailySummary(hours=hours, waiting_messages=waiting_messages)
    for emails, errors in store.conn.execute(
        "SELECT COALESCE(emails_read, 0), errors FROM runs WHERE command = 'scan' AND started_at >= ?", (since,)
    ):
        s.scans += 1
        s.emails_read += int(emails)
        if any(str(e).startswith("imap:") for e in json.loads(errors or "[]")):
            s.failed_scans += 1
    rows = store.conn.execute(
        "SELECT l.tier, l.score, m.subreddit, m.title, m.url, m.keyword FROM mentions m"
        " JOIN leads l ON l.mention_id = m.mention_id WHERE m.first_seen >= ? ORDER BY l.score DESC",
        (since,),
    ).fetchall()
    s.mentions = len(rows)
    for tier, score, sub, title, url, keyword in rows:
        s.tiers[tier] += 1
        s.keywords[(keyword or "(none)").lower()] += 1
    s.closest = [(r[0], float(r[1] or 0), r[2], r[3] or "", r[4]) for r in rows if r[0] != "Dropped"][:CLOSEST_CALLS]
    s.drafts_sent = int(
        store.conn.execute("SELECT COUNT(*) FROM drafts WHERE sent_at >= ?", (since,)).fetchone()[0]
    )
    return s


def format_summary(s: DailySummary, now: datetime, tz: tzinfo) -> str:
    hours = f"{s.hours:g}h"
    lines = [f"<b>Radar daily check</b> | {now.astimezone(tz).strftime('%d %b %H:%M')}"]
    if s.scans == 0:
        lines.append(f"No scan ran in the last {hours}. Check the PC was on and the tasks are registered.")
    elif s.failed_scans == s.scans:
        lines.append(f"All {s.scans} scans in the last {hours} failed to reach the F5Bot inbox.")
    else:
        failed = f" ({s.failed_scans} couldn't reach the inbox)" if s.failed_scans else ""
        lines.append(f"Working. Last {hours}: {s.scans} scans{failed}, {s.emails_read} emails, {s.mentions} mentions.")

    leads = s.tiers.get("High", 0) + s.tiers.get("Medium", 0)
    if leads:
        lines.append(f"Leads: High {s.tiers.get('High', 0)}, Medium {s.tiers.get('Medium', 0)} | drafts sent: {s.drafts_sent}")
    elif s.mentions:
        lines.append("Leads: none today -> nothing to reply to.")
    noise = s.tiers.get("Low", 0) + s.tiers.get("Dropped", 0)
    if noise:
        top = ", ".join(f"{esc(k)} {v}" for k, v in s.keywords.most_common(3))
        lines.append(f"Not leads: {noise} (by F5Bot keyword: {top})")
    if s.closest and not leads:
        lines.append("")
        lines.append("Closest calls:")
        for i, (tier, score, sub, title, url) in enumerate(s.closest, 1):
            lines.append(f"{i}. {tier.upper()} {score:.0f} | r/{esc(sub)} | {esc(title[:80])}")
            lines.append(esc(url))
    if s.waiting_messages:
        lines.append(f"{s.waiting_messages} message(s) still waiting to reach Telegram.")
    return "\n".join(lines)


def already_sent_today(store: Store, now: datetime, tz: tzinfo) -> bool:
    return store.get_state(SUMMARY_STATE_KEY) == now.astimezone(tz).date().isoformat()


def mark_sent_today(store: Store, now: datetime, tz: tzinfo) -> None:
    store.set_state(SUMMARY_STATE_KEY, now.astimezone(tz).date().isoformat())
