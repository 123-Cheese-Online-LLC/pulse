import importlib.util, json, os, subprocess, sys, tempfile, unittest

spec = importlib.util.spec_from_file_location('pulse_mcp', 'Integrations/pulse_mcp.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class PulseMCPTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.prev = os.environ.get('PULSE_DATA_DIR')
        os.environ['PULSE_DATA_DIR'] = self.tmp.name

    def tearDown(self):
        if self.prev is None:
            os.environ.pop('PULSE_DATA_DIR', None)
        else:
            os.environ['PULSE_DATA_DIR'] = self.prev
        self.tmp.cleanup()

    def test_stopwatch_lap_pause_resume(self):
        started = m.tool_clock_start({'kind': 'stopwatch', 'label': 'Coding round', 'id': 'sw1'}, now=1000.0)
        self.assertEqual(started['clock']['elapsedSeconds'], 0.0)
        lap = m.tool_clock_lap({'label': 'brute force'}, now=1125.5)
        self.assertEqual(lap['lap']['elapsedSeconds'], 125.5)
        paused = m.tool_clock_control({'action': 'pause'}, now=1200.0)
        self.assertEqual(paused['clock']['state'], 'paused')
        self.assertEqual(paused['clock']['elapsedSeconds'], 200.0)
        # Elapsed does not advance while paused.
        listed = m.tool_clock_list({}, now=1500.0)
        self.assertEqual(listed['clocks'][0]['elapsedSeconds'], 200.0)
        resumed = m.tool_clock_control({'action': 'resume'}, now=1500.0)
        self.assertEqual(resumed['clock']['state'], 'running')
        after = m.tool_clock_list({}, now=1530.0)
        self.assertEqual(after['clocks'][0]['elapsedSeconds'], 230.0)

    def test_timer_countdown_and_overtime(self):
        m.tool_clock_start({'kind': 'timer', 'label': 'DP question', 'duration_seconds': 600, 'id': 't1'}, now=2000.0)
        mid = m.tool_clock_list({}, now=2450.0)['clocks'][0]
        self.assertFalse(mid['expired'])
        self.assertEqual(mid['remainingSeconds'], 150.0)
        self.assertEqual(mid['remainingFormatted'], '2:30')
        over = m.tool_clock_list({}, now=2735.0)['clocks'][0]
        self.assertTrue(over['expired'])
        self.assertEqual(over['remainingSeconds'], 0.0)
        self.assertEqual(over['overtimeSeconds'], 135.0)
        self.assertEqual(over['overtimeFormatted'], '+2:15')

    def test_clear_finished_and_delete(self):
        m.tool_clock_start({'kind': 'timer', 'duration_seconds': 60, 'id': 'expired'}, now=100.0)
        m.tool_clock_start({'kind': 'stopwatch', 'id': 'active'}, now=100.0)
        res = m.tool_clock_control({'action': 'clear_finished'}, now=200.0)
        self.assertEqual(res['removed'], 1)
        self.assertEqual([c['id'] for c in res['clocks']], ['active'])
        deleted = m.tool_clock_control({'action': 'delete', 'id': 'active'}, now=200.0)
        self.assertEqual(deleted['deleted'], 'active')
        self.assertEqual(deleted['clocks'], [])

    def test_validation(self):
        with self.assertRaises(ValueError):
            m.tool_clock_start({'kind': 'timer'})
        with self.assertRaises(ValueError):
            m.tool_clock_start({'kind': 'timer', 'duration_seconds': -5})
        with self.assertRaises(ValueError):
            m.tool_clock_control({'action': 'pause', 'id': 'missing'})

    def test_pulse_status_includes_agent_status_and_clocks(self):
        with open(os.path.join(self.tmp.name, 'agent-status.json'), 'w') as f:
            json.dump({'updatedAt': 995.0, 'staleAfterSeconds': 15, 'machine': 'continue', 'cpuPercent': 22.0}, f)
        m.tool_clock_start({'kind': 'stopwatch', 'label': 'Prep', 'id': 'p1'}, now=990.0)
        status = m.tool_pulse_status({}, now=1000.0)
        self.assertEqual(status['status']['machine'], 'continue')
        self.assertFalse(status['status']['stale'])
        self.assertEqual(len(status['clocks']), 1)
        self.assertEqual(status['clocks'][0]['elapsedSeconds'], 10.0)

    def test_stdio_jsonrpc_roundtrip(self):
        env = dict(os.environ, PULSE_DATA_DIR=self.tmp.name)
        messages = [
            {'jsonrpc': '2.0', 'id': 1, 'method': 'initialize', 'params': {'protocolVersion': '2025-03-26'}},
            {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
            {'jsonrpc': '2.0', 'id': 2, 'method': 'tools/list'},
            {'jsonrpc': '2.0', 'id': 3, 'method': 'tools/call', 'params': {'name': 'clock_start', 'arguments': {'kind': 'timer', 'label': 'Mock', 'duration_seconds': 300}}},
            {'jsonrpc': '2.0', 'id': 4, 'method': 'tools/call', 'params': {'name': 'pulse_status', 'arguments': {}}},
        ]
        stdin_text = '\n'.join(json.dumps(x) for x in messages) + '\n'
        proc = subprocess.run([sys.executable, 'Integrations/pulse_mcp.py'], input=stdin_text, capture_output=True, text=True, env=env, timeout=10)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        replies = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
        self.assertEqual([r['id'] for r in replies], [1, 2, 3, 4])
        self.assertEqual(replies[0]['result']['protocolVersion'], '2025-03-26')
        tool_names = [t['name'] for t in replies[1]['result']['tools']]
        self.assertEqual(tool_names, ['pulse_status', 'clock_list', 'clock_start', 'clock_lap', 'clock_control'])
        start_payload = json.loads(replies[2]['result']['content'][0]['text'])
        self.assertEqual(start_payload['clock']['label'], 'Mock')
        status_payload = json.loads(replies[3]['result']['content'][0]['text'])
        self.assertEqual(len(status_payload['clocks']), 1)


if __name__ == '__main__':
    unittest.main()
