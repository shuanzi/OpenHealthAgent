"""Observer parser tests use artificial clocks; they never count as a real sleep."""
import json
from pathlib import Path
import sys

import pytest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from rm3_power_check import observed_sleep


def events(tmp_path,awake=2_000_000_000,continuous=17_000_000_000):
    path=tmp_path/'events.jsonl'
    values=[dict(event='ready'),dict(event='will_sleep',unix_time=100,absolute_ticks=0,continuous_ticks=0,numer=1,denom=1),
        dict(event='did_wake',unix_time=117,absolute_ticks=awake,continuous_ticks=continuous,numer=1,denom=1)]
    path.write_text('\n'.join(json.dumps(x) for x in values)+'\n')
    return path


def test_notification_pair_and_sleep_clock_delta_required(tmp_path):
    result=observed_sleep(events(tmp_path))
    assert result['system_sleep_seconds']==15
    assert result['did_wake_unix']==117


def test_process_pause_or_screen_lock_is_not_system_sleep(tmp_path):
    with pytest.raises(RuntimeError,match='system sleep'):observed_sleep(events(tmp_path,continuous=2_000_000_000))
    path=tmp_path/'events.jsonl';path.write_text('{"event":"screen_locked"}\n')
    assert observed_sleep(path) is None


def test_incomplete_event_write_keeps_waiting(tmp_path):
    path=events(tmp_path);path.write_text('{"event":')
    assert observed_sleep(path) is None
