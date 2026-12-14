"""Only exchanges test messages in an isolated directory. No core, network or authorization."""
import json
import pathlib
import sys
import time

folder = pathlib.Path(sys.argv[1])
assert folder.parent.name.startswith('test-') and folder.parent.parent.name == '.build'
if sys.argv[2] == 'cancel':
    sys.exit('mock authorization cancelled (-128)')

generation = None
def publish(state, clean):
    result = dict(state=state, clean=clean, generation=generation, sessionID=folder.name, message='mock ' + state)
    staged = folder / 'test-status'
    staged.write_text(json.dumps(result))
    staged.replace(folder / 'status.json')

deadline = time.monotonic() + 15
while time.monotonic() < deadline:
    if (folder / 'stop').exists():
        publish('stopped', True)
        sys.exit(0)
    cmd = json.loads((folder / 'command.json').read_text())
    if generation != cmd['generation']:
        generation = cmd['generation']
        if 'network' not in cmd:
            if (folder / 'fail-cleanup').exists():
                publish('error', False)
                sys.exit(1)
            publish('parked', True)
        else:
            if sys.argv[2] == 'late':
                (folder / 'started').touch()
                time.sleep(.35)
            publish('ready', False)
    time.sleep(.01)
sys.exit('mock watchdog timeout')
