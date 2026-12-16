#!/usr/bin/env python3
"""Pulse MCP server (stdio JSON-RPC 2.0): machine/AI status plus timestamp-based timers and stopwatches."""
import contextlib, fcntl, json, math, os, pathlib, sys, tempfile, time, uuid
from datetime import datetime

def data_dir():
    return pathlib.Path(os.environ.get('PULSE_DATA_DIR') or (pathlib.Path.home() / 'Library/Application Support/Pulse'))

def clocks_path():
    return data_dir() / 'clocks.json'

def status_path():
    return data_dir() / 'agent-status.json'

@contextlib.contextmanager
def clocks_lock():
    root = data_dir()
    root.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(root / 'clocks.lock'), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)

def load_clocks():
    path = clocks_path()
    if not path.exists():
        return []
    try:
        raw = json.loads(path.read_text())
    except (OSError, ValueError):
        return []
    clocks = raw.get('clocks') if isinstance(raw, dict) else None
    return [c for c in clocks if isinstance(c, dict) and c.get('id')] if isinstance(clocks, list) else []

def save_clocks(clocks):
    root = data_dir()
    root.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=root, prefix='clocks-')
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump({'version': 1, 'clocks': clocks}, f)
        os.replace(tmp, clocks_path())
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)

def elapsed_seconds(clock, now):
    acc = float(clock.get('accumulatedSeconds') or 0.0)
    if clock.get('state') == 'running' and clock.get('startedAt') is not None:
        return acc + max(0.0, now - float(clock['startedAt']))
    return acc

def format_duration(seconds):
    total = int(round(max(0.0, seconds)))
    h, rem = divmod(total, 3600)
    m, s = divmod(rem, 60)
    return f'{h}:{m:02d}:{s:02d}' if h else f'{m}:{s:02d}'

def clock_view(clock, now):
    elapsed = elapsed_seconds(clock, now)
    view = {
        'id': clock['id'],
        'kind': clock['kind'],
        'label': clock.get('label') or '',
        'state': clock['state'],
        'elapsedSeconds': round(elapsed, 2),
        'elapsedFormatted': format_duration(elapsed),
        'laps': clock.get('laps') or [],
    }
    if clock['kind'] == 'timer':
        dur = float(clock.get('durationSeconds') or 0.0)
        rem = max(0.0, dur - elapsed)
        over = max(0.0, elapsed - dur)
        view['durationSeconds'] = dur
        view['remainingSeconds'] = round(rem, 2)
        view['remainingFormatted'] = format_duration(rem)
        view['expired'] = elapsed >= dur
        if over > 0:
            view['overtimeSeconds'] = round(over, 2)
            view['overtimeFormatted'] = '+' + format_duration(over)
    return view

def now_info(now=None):
    now = time.time() if now is None else now
    local = datetime.fromtimestamp(now).astimezone()
    return {'unix': round(now, 3), 'localIso': local.isoformat(timespec='seconds')}

def resolve_clock(clocks, clock_id):
    if clock_id:
        for c in clocks:
            if c['id'] == clock_id:
                return c
        raise ValueError(f'No clock with id "{clock_id}".')
    running = [c for c in clocks if c.get('state') == 'running']
    if len(running) == 1:
        return running[0]
    if len(clocks) == 1:
        return clocks[0]
    if not clocks:
        raise ValueError('No clocks exist.')
    raise ValueError('Multiple clocks exist; pass "id".')

def tool_pulse_status(args, now=None):
    now = time.time() if now is None else now
    machine = None
    sp = status_path()
    if sp.exists():
        try:
            machine = json.loads(sp.read_text())
            if isinstance(machine, dict) and isinstance(machine.get('updatedAt'), (int, float)):
                machine['ageSeconds'] = round(max(0.0, now - machine['updatedAt']), 1)
                machine['stale'] = machine['ageSeconds'] > float(machine.get('staleAfterSeconds') or 15)
        except (OSError, ValueError):
            machine = None
    with clocks_lock():
        clocks = [clock_view(c, now) for c in load_clocks()]
    return {'now': now_info(now), 'status': machine, 'clocks': clocks}

def tool_clock_list(args, now=None):
    now = time.time() if now is None else now
    with clocks_lock():
        clocks = [clock_view(c, now) for c in load_clocks()]
    return {'now': now_info(now), 'clocks': clocks}

def tool_clock_start(args, now=None):
    now = time.time() if now is None else now
    kind = args.get('kind')
    if kind not in ('stopwatch', 'timer'):
        raise ValueError('"kind" must be "stopwatch" or "timer".')
    duration = args.get('duration_seconds')
    if kind == 'timer':
        if isinstance(duration, bool) or not isinstance(duration, (int, float)) or not math.isfinite(duration) or duration <= 0:
            raise ValueError('"duration_seconds" must be a positive number for a timer.')
    label = str(args.get('label') or ('Timer' if kind == 'timer' else 'Stopwatch')).strip()[:80]
    clock_id = str(args.get('id') or uuid.uuid4().hex[:8]).strip()
    if not clock_id:
        raise ValueError('"id" cannot be empty.')
    entry = {
        'id': clock_id,
        'kind': kind,
        'label': label,
        'state': 'running',
        'createdAt': now,
        'startedAt': now,
        'accumulatedSeconds': 0.0,
        'laps': [],
    }
    if kind == 'timer':
        entry['durationSeconds'] = float(duration)
    with clocks_lock():
        clocks = [c for c in load_clocks() if c['id'] != clock_id]
        clocks.append(entry)
        save_clocks(clocks)
    return {'now': now_info(now), 'clock': clock_view(entry, now)}

def tool_clock_lap(args, now=None):
    now = time.time() if now is None else now
    lap_label = str(args.get('label') or '').strip()[:80]
    with clocks_lock():
        clocks = load_clocks()
        clock = resolve_clock(clocks, args.get('id'))
        elapsed = elapsed_seconds(clock, now)
        laps = clock.setdefault('laps', [])
        lap = {
            'label': lap_label or f'Lap {len(laps) + 1}',
            'elapsedSeconds': round(elapsed, 2),
            'at': now,
        }
        laps.append(lap)
        save_clocks(clocks)
        view = clock_view(clock, now)
    return {'now': now_info(now), 'lap': lap, 'clock': view}

def tool_clock_control(args, now=None):
    now = time.time() if now is None else now
    action = args.get('action')
    if action not in ('pause', 'resume', 'stop', 'delete', 'clear_finished'):
        raise ValueError('"action" must be pause, resume, stop, delete, or clear_finished.')
    with clocks_lock():
        clocks = load_clocks()
        if action == 'clear_finished':
            kept = [c for c in clocks if c['state'] != 'stopped' and not (c['kind'] == 'timer' and elapsed_seconds(c, now) >= float(c.get('durationSeconds') or 0))]
            removed = len(clocks) - len(kept)
            save_clocks(kept)
            return {'now': now_info(now), 'removed': removed, 'clocks': [clock_view(c, now) for c in kept]}
        clock = resolve_clock(clocks, args.get('id'))
        if action == 'delete':
            clocks = [c for c in clocks if c['id'] != clock['id']]
            save_clocks(clocks)
            return {'now': now_info(now), 'deleted': clock['id'], 'clocks': [clock_view(c, now) for c in clocks]}
        if action == 'pause' and clock['state'] == 'running':
            clock['accumulatedSeconds'] = elapsed_seconds(clock, now)
            clock['startedAt'] = None
            clock['state'] = 'paused'
        elif action == 'resume' and clock['state'] != 'running':
            clock['startedAt'] = now
            clock['state'] = 'running'
        elif action == 'stop' and clock['state'] != 'stopped':
            clock['accumulatedSeconds'] = elapsed_seconds(clock, now)
            clock['startedAt'] = None
            clock['state'] = 'stopped'
        save_clocks(clocks)
        return {'now': now_info(now), 'clock': clock_view(clock, now)}

TOOLS = [
    {
        'name': 'pulse_status',
        'description': 'Get current Mac CPU/memory pressure, AI allowance recommendations, wall-clock time, and all active timers/stopwatches.',
        'inputSchema': {'type': 'object', 'properties': {}, 'additionalProperties': False},
    },
    {
        'name': 'clock_list',
        'description': 'List all timers and stopwatches with live elapsed, remaining, and overtime seconds plus current wall-clock time.',
        'inputSchema': {'type': 'object', 'properties': {}, 'additionalProperties': False},
    },
    {
        'name': 'clock_start',
        'description': 'Start a new stopwatch (count-up) or timer (countdown). Timers continue tracking overtime past zero.',
        'inputSchema': {
            'type': 'object',
            'properties': {
                'kind': {'type': 'string', 'enum': ['stopwatch', 'timer']},
                'label': {'type': 'string', 'description': 'Short task or interview question name.'},
                'duration_seconds': {'type': 'number', 'description': 'Countdown length in seconds (required when kind is timer).'},
                'id': {'type': 'string', 'description': 'Optional custom id; replaces an existing clock with the same id.'},
            },
            'required': ['kind'],
            'additionalProperties': False,
        },
    },
    {
        'name': 'clock_lap',
        'description': 'Record a named checkpoint/split on a running stopwatch or timer.',
        'inputSchema': {
            'type': 'object',
            'properties': {
                'id': {'type': 'string', 'description': 'Clock id (optional if only one clock is running).'},
                'label': {'type': 'string', 'description': 'Checkpoint name, e.g. "finished brute force".'},
            },
            'additionalProperties': False,
        },
    },
    {
        'name': 'clock_control',
        'description': 'Pause, resume, stop, or delete a clock, or clear_finished clocks.',
        'inputSchema': {
            'type': 'object',
            'properties': {
                'action': {'type': 'string', 'enum': ['pause', 'resume', 'stop', 'delete', 'clear_finished']},
                'id': {'type': 'string', 'description': 'Clock id (optional when only one clock exists or for clear_finished).'},
            },
            'required': ['action'],
            'additionalProperties': False,
        },
    },
]

HANDLERS = {
    'pulse_status': tool_pulse_status,
    'clock_list': tool_clock_list,
    'clock_start': tool_clock_start,
    'clock_lap': tool_clock_lap,
    'clock_control': tool_clock_control,
}

def handle_message(msg):
    req_id = msg.get('id')
    method = msg.get('method')
    params = msg.get('params') or {}
    if method == 'initialize':
        client_ver = params.get('protocolVersion')
        version = client_ver if isinstance(client_ver, str) and client_ver else '2024-11-05'
        return {
            'jsonrpc': '2.0',
            'id': req_id,
            'result': {
                'protocolVersion': version,
                'capabilities': {'tools': {}},
                'serverInfo': {'name': 'pulse', 'version': '1.8'},
            },
        }
    if method == 'notifications/initialized' or req_id is None:
        return None
    if method == 'ping':
        return {'jsonrpc': '2.0', 'id': req_id, 'result': {}}
    if method == 'tools/list':
        return {'jsonrpc': '2.0', 'id': req_id, 'result': {'tools': TOOLS}}
    if method == 'tools/call':
        name = params.get('name')
        args = params.get('arguments') or {}
        handler = HANDLERS.get(name)
        if not handler:
            return {'jsonrpc': '2.0', 'id': req_id, 'error': {'code': -32601, 'message': f'Unknown tool: {name}'}}
        try:
            payload = handler(args)
            return {
                'jsonrpc': '2.0',
                'id': req_id,
                'result': {'content': [{'type': 'text', 'text': json.dumps(payload)}], 'isError': False},
            }
        except ValueError as e:
            return {
                'jsonrpc': '2.0',
                'id': req_id,
                'result': {'content': [{'type': 'text', 'text': str(e)}], 'isError': True},
            }
    return {'jsonrpc': '2.0', 'id': req_id, 'error': {'code': -32601, 'message': f'Method not found: {method}'}}

def main():
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            sys.stdout.write(json.dumps({'jsonrpc': '2.0', 'id': None, 'error': {'code': -32700, 'message': 'Parse error'}}) + '\n')
            sys.stdout.flush()
            continue
        reply = handle_message(msg)
        if reply is not None:
            sys.stdout.write(json.dumps(reply) + '\n')
            sys.stdout.flush()

if __name__ == '__main__':
    main()
