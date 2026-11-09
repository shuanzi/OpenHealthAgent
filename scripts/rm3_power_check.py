"""Validate real power notifications plus sleep time excluded from absolute ticks."""
import json


def observed_sleep(path):
    try:events=[json.loads(line) for line in path.read_text().splitlines()]
    except (OSError,ValueError):return None
    sleeping=None
    for event in events:
        if event.get('event')=='will_sleep':sleeping=event
        elif event.get('event')=='did_wake' and sleeping:
            if event['numer']!=sleeping['numer'] or event['denom']!=sleeping['denom']:raise RuntimeError('power clock mismatch')
            delta=((event['continuous_ticks']-sleeping['continuous_ticks'])-(event['absolute_ticks']-sleeping['absolute_ticks']))
            seconds=delta*event['numer']/event['denom']/1_000_000_000
            if seconds<5:raise RuntimeError('no five-second system sleep observed')
            return {'source':'NSWorkspace notifications and mach continuous/absolute clocks',
                'will_sleep_unix':sleeping['unix_time'],'did_wake_unix':event['unix_time'],
                'system_sleep_seconds':round(seconds,3)}
    return None
