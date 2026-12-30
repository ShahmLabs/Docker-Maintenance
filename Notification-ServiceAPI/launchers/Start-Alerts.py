"""Run the installed notification service in its named Windows host."""
import json
import os
from pathlib import Path
import runpy
import sys


def main():
    root = Path(__file__).resolve().parent
    role = sys.argv[1]
    check = sys.argv[2:] == ['--check']
    if role == 'api':
        settings = json.loads((root / 'service-settings.json').read_text(encoding='utf-8-sig'))
        if settings['HOST'] != '127.0.0.1' or len(settings['TOKEN']) < 32:
            raise ValueError('Invalid notification API configuration')
        os.environ.update(SERVICEAPI_HOST=settings['HOST'], SERVICEAPI_PORT=str(int(settings['PORT'])),
                          SERVICEAPI_TOKEN=settings['TOKEN'], SERVICEAPI_CONFIG=str(root / 'destinations.json'),
                          SERVICEAPI_DB=str(root / 'events.sqlite3'),
                          SERVICEAPI_KUMA_DB='D:/Docker/Volumes/uptime-kuma/kuma.db')
        sys.argv = [str(root / 'service_api.py')]
    elif role == 'bridge':
        sys.argv = [str(root / 'serviceapi_bridge.py'), str(root / 'bridge-settings.json')]
    else:
        raise ValueError('Unknown notification service')
    sys.path.insert(0, str(root))
    service = runpy.run_path(sys.argv[0], run_name='preflight' if check else '__main__')
    if check and role == 'bridge' and (len(service['SECRET']) < 40 or
                                      service['SETTINGS'].get('HOST') not in ('127.0.0.1', '::1')):
        raise ValueError('Invalid notification bridge configuration')


if __name__ == '__main__':
    main()
