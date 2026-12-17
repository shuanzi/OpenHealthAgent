"""Hermes script for the signed workout-only route, before model admission."""
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
from zoneinfo import ZoneInfo


STATE = Path(__file__).with_suffix('.sqlite3')


def initialize(path, now):
    # Re-installing the script must never reset the activation boundary or deduplication.
    db = sqlite3.connect(path)
    try:
        with db:
            db.execute('CREATE TABLE IF NOT EXISTS activation (id INTEGER PRIMARY KEY, since REAL NOT NULL)')
            db.execute('INSERT OR IGNORE INTO activation VALUES(1,?)', (now.timestamp(),))
            db.execute('CREATE TABLE IF NOT EXISTS admitted (digest TEXT PRIMARY KEY)')
    finally:
        db.close()


def cli(command, *params):
    binary = Path.home() / '.hermes/skills/openhealth-personal-agent/bin/openhealth-cli'
    token = Path.home() / '.config/openhealth/agent.token'
    # Pin the same local Agent endpoint as MCP. Never inherit an arbitrary origin.
    result = subprocess.run([sys.executable, '-B', str(binary), '--token-file', str(token), command, *params],
                            env={'OPENHEALTH_ORIGIN': 'http://127.0.0.1:18789'}, capture_output=True,
                            check=True, timeout=8)
    return json.loads(result.stdout)


def instant(text):
    value = datetime.fromisoformat(text.replace('Z', '+00:00'))
    if value.tzinfo is None:
        raise ValueError('missing timezone')
    return value


def prepare(event, path, read, now):
    if (event.get('protocol') != 'oha-agent-webhook-v1' or event.get('event_type') != 'workout_ingested'
            or event.get('event_types') != ['workout_ingested']):
        return None
    profile = read('profile')
    member = profile['member_id']
    if member != event.get('member_id'):
        return None
    today = now.astimezone(ZoneInfo(profile['timezone'])).date()
    # A late upload can refer to an overnight workout starting the day before yesterday.
    dates = sorted(day for day in event['affected_dates']
                   if (today - timedelta(days=2)).isoformat() <= day <= (today + timedelta(days=1)).isoformat())
    if not dates:
        return None
    db = sqlite3.connect(path.resolve().as_uri() + '?mode=rw', uri=True)
    try:
        since, = db.execute('SELECT since FROM activation WHERE id=1').fetchone()
        args = ('--from', dates[0], '--to', dates[-1], '--limit', '100')
        cursor = ()
        candidates = {}
        while True:
            page = read('workouts', *args, *cursor)
            for row in page['items']:
                if row['local_date'] not in dates:
                    continue
                end = instant(row['end_time_local'])
                if end.timestamp() <= since or not now - timedelta(days=1) <= end <= now:
                    continue
                start = instant(row['start_time_local']).astimezone(timezone.utc)
                # The Agent API omits raw HealthKit IDs. Corrections to load, end time and
                # classification keep the same key, even when the event UUID changes.
                digest = hashlib.sha256((member + '/' + start.isoformat()).encode()).hexdigest()
                candidates[digest] = dict(local_date=row['local_date'], start_time_local=row['start_time_local'],
                                          record_key='workout_' + digest[:24])
            if not page.get('next_cursor'):
                break
            cursor = ('--cursor', page['next_cursor'])
        workouts = []
        with db:
            for digest, item in candidates.items():
                if db.execute('INSERT OR IGNORE INTO admitted VALUES(?)', (digest,)).rowcount:
                    workouts.append(item)
        if workouts:
            return dict(member_id=member, event_id=event['event_id'], event_type='workout_ingested', workouts=workouts)
        return None
    finally:
        db.close()


if __name__ == '__main__':
    os.umask(0o077)
    now = datetime.now(timezone.utc)
    if sys.argv[1:] == ['--initialize']:
        initialize(STATE, now)
    else:
        try:
            batch = prepare(json.load(sys.stdin), STATE, cli, now)
            print(json.dumps(batch, separators=(',', ':')) if batch else '[SILENT]')
        except Exception as error:
            # Raw CLI output and signed event contents do not belong in the gateway log.
            print('OpenHealth workout filter: ' + type(error).__name__, file=sys.stderr)
            sys.exit(1)
