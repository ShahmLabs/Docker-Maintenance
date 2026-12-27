# PerServiceRelayV2
"""Restricted Docker-to-local-ServiceAPI notification relay. Python standard library only."""
import hashlib, hmac, ipaddress, json, logging, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
from datetime import datetime, timezone

CONFIG = json.loads(Path(sys.argv[1]).read_text(encoding='utf-8-sig'))
SETTINGS = json.loads(Path(CONFIG['settings_file']).read_text(encoding='utf-8-sig'))
ALLOWED = [ipaddress.ip_network(x, strict=False) for x in CONFIG['allowed_networks']]
SECRET = CONFIG['secret']
PORT = int(CONFIG['port'])

# KUMA_LEGACY_DISCORD_RESTORE_V1
# Transform only the Kuma Discord payload. Other service formatting remains untouched.
def _restore_legacy_kuma_embed(payload):
    import re
    from datetime import datetime, timezone, timedelta

    embeds = payload.get('embeds') or []
    if len(embeds) != 1 or not isinstance(embeds[0], dict):
        raise ValueError('Unexpected Kuma Discord embed format')
    embed = embeds[0]
    existing = embed.get('fields') or []
    def field(label):
        for item in existing:
            if str(item.get('name','')).lower() == label.lower():
                return str(item.get('value') or '').strip()
        return ''

    title = str(embed.get('title') or '')
    low = title.lower()
    down = ('down' in low or 'went down' in low or 'offline' in low)
    up = ('up' in low or 'recovered' in low or 'back online' in low)
    if down == up:
        # Fallback to an unambiguous standard Discord embed color.
        color = embed.get('color')
        if color in (0xFF0000,0xDC3545,0xE53935,0xF44336):
            down, up = True, False
        elif color in (0x00FF00,0x28A745,0x22C55E,0x4CAF50):
            down, up = False, True
        else:
            raise ValueError('Cannot determine whether Kuma event is UP or DOWN')

    name = field('Service Name')
    if not name:
        m = re.search(r'(?:Kuma\s*\|\s*(?:UP|DOWN)\s*\|\s*|Your service\s+)(.+?)(?:\s+went down|\s+is up|\s+is back up|\s*$)',title,re.I)
        name = m.group(1).strip(' .✅❌') if m else ''
    if not name:
        raise ValueError('Kuma embed has no service name')

    event_time = field('Time (Asia/Amman)')
    tz = timezone(timedelta(hours=3))
    dt = None
    if event_time:
        try:
            dt = datetime.fromisoformat(event_time.replace('Z','+00:00'))
            if dt.tzinfo is None: dt = dt.replace(tzinfo=tz)
            dt = dt.astimezone(tz)
        except (ValueError, TypeError):
            dt = None
    if dt is None:
        raw_ts = embed.get('timestamp')
        if raw_ts:
            try: dt = datetime.fromisoformat(str(raw_ts).replace('Z','+00:00')).astimezone(tz)
            except (ValueError, TypeError): pass

    when = field('Went Offline')
    if not when:
        when = field('Went Online') or field('Came Back Online')
    if not when and dt:
        when = f'{dt:%A}, {dt.day} {dt:%B %Y %H:%M}'

    def add(label, value):
        value = str(value or '').strip()
        if value:
            clean.append({'name':label, 'value':value[:1024], 'inline':False})

    clean = []
    add('Service Name',name)
    service_url = field('Service URL')
    if service_url:
        from urllib.parse import urlsplit
        parsed_service_url = urlsplit(service_url)
        if parsed_service_url.scheme.lower() in ('http', 'https') and parsed_service_url.hostname:
            add('Service URL',service_url)
    add('Monitor Type',field('Monitor Type'))
    add('Went Offline',when)
    if up:
        add('Downtime Duration', field('Downtime Duration'))
    add('Time (Asia/Amman)',event_time or (dt.strftime('%Y-%m-%d %H:%M:%S') if dt else ''))
    if down:
        error = field('Error') or str(embed.get('description') or '')
        error = re.sub(r'^\s*\[[^\]]+\]\s*\[[^\]]*(?:down|up)[^\]]*\]\s*','',error,flags=re.I).strip()
        error = re.sub(r'^\s*\[[^\]]+\]\s*','',error).strip()
        add('Error', error)
    else:
        add('Ping',field('Ping'))

    embed['title'] = (f'❌ Your service {name} went down. ❌' if down else
                      f'✅ Your service {name} is up! ✅')
    embed['color'] = 0xFF0000 if down else 0x00FF00
    embed['fields'] = clean
    embed.pop('description',None)
    footer = embed.get('footer')
    if not isinstance(footer,dict): footer = {}
    if dt:
        footer['text'] = dt.strftime('%d/%m/%Y %H:%M')
    embed['footer'] = footer
    return payload
def source_allowed(host):
    try:
        ip = ipaddress.ip_address(host)
        return ip.is_loopback or any(ip in n for n in ALLOWED)
    except ValueError:
        return False

def normalise(kind, data):
    # MANAGED_WUD_EVENT_V1: structured data only, existing dedicated watcher route.
    if kind == 'watcher' and isinstance(data, dict) and 'managed_event' in data:
        event = data['managed_event']
        if not isinstance(event, dict) or event.get('type') not in {'info','progress','success','failure','recovery','rollback','rollback_failed'}:
            raise ValueError('Invalid managed WUD event')
        if not isinstance(event.get('message'), str) or not event['message'].strip():
            raise ValueError('Missing managed WUD status')
        test = event.get('test') is not False or str(event.get('container') or '').startswith('wud-fixture-')
        announce = not test and event.get('mention_everyone') is True
        event = {k: str(event.get(k) or '')[:1000] for k in ('type','message','container','old','new','event_id','image','watcher')}
        event['test'] = test
        return {'name':'WUD', 'message':event['message'], 'metadata':{'source':'WUD','managed_event':event,'mention_everyone':announce}, 'discord_payload':{'username':'Docker Updates | WUD | PC','allowed_mentions':{'parse':[]},'embeds':[{'title':'Docker Update Verification','description':event['message']}]}}, event['container'] or 'WUD'
    if kind == 'watcher':
        if not isinstance(data, dict) or not isinstance(data.get('embeds'), list):
            raise ValueError('Watcher request requires Discord embeds')
        embed = (data.get('embeds') or [{}])[0]
        title = str(embed.get('title') or 'Docker Update')
        desc = str(embed.get('description') or title)
        data = dict(data)
        data['username'] = 'Docker Updates | WUD | PC'
        # Original WUD webhook convention explicitly opts in to @everyone.
        mention = '@everyone' in str(data.get('content') or '') and 'everyone' in (data.get('allowed_mentions') or {}).get('parse', [])
        return {'name':'WUD', 'message':desc, 'discord_payload':data, 'metadata':{'mention_everyone':mention}}, title
    if kind == 'kuma':
        monitor = data.get('monitor') or {}
        heartbeat = data.get('heartbeat') or {}
        if not isinstance(monitor, dict):
            monitor = {}
        if not isinstance(heartbeat, dict):
            heartbeat = {}
        try:
            state = int(heartbeat.get('status'))
        except (ValueError, TypeError):
            state = -1
        name = str(monitor.get('name') or 'Monitor')
        msg = str(data.get('msg') or heartbeat.get('msg') or '')
        recovery, failure = state == 1, state == 0
        status_label = 'RECOVERED' if recovery else 'DOWN' if failure else 'WARNING'
        title = f'Kuma | {status_label} | {name}'
        color = 5763719 if recovery else 15548997 if failure else 16763904
        fields = [{'name': 'Service Name', 'value': name[:1024], 'inline': False}]
        monitor_type = str(monitor.get('type') or '').strip().lower()
        if monitor_type == 'push':
            fields.append({'name': 'Monitor Type', 'value': 'Push', 'inline': False})
        url = str(monitor.get('url') or '').strip()
        if monitor_type != 'push' and url:
            from urllib.parse import urlsplit
            parsed_url = urlsplit(url)
            if parsed_url.scheme.lower() in ('http', 'https') and parsed_url.hostname:
                fields.append({'name': 'Service URL', 'value': url[:1024], 'inline': False})
        offline = data.get('wentOffline') or heartbeat.get('previousTime')
        duration = data.get('duration') or data.get('downtimeDuration')
        def amman_time(value):
            from datetime import timedelta
            tz = timezone(timedelta(hours=3))
            if value is None:
                return None
            raw = str(value)
            try:
                dt = datetime.fromisoformat(raw.replace('Z', '+00:00'))
                # Kuma may supply timestamps without timezone information.
                # Preserve their displayed hour rather than guessing UTC.
                if dt.tzinfo is None:
                    return raw
                return dt.astimezone(tz).strftime('%Y-%m-%d %H:%M:%S %z')
            except ValueError:
                return raw
        if offline:
            fields.append({'name': 'Went Offline', 'value': amman_time(offline)[:1024], 'inline': False})
        if recovery and duration:
            fields.append({'name': 'Downtime Duration', 'value': str(duration)[:1024], 'inline': False})
        event_time = heartbeat.get('time') or data.get('time')
        if event_time:
            fields.append({'name': 'Time (Asia/Amman)', 'value': amman_time(event_time)[:1024], 'inline': False})
        ping = heartbeat.get('ping')
        if recovery and ping is not None:
            fields.append({'name': 'Ping', 'value': f'{ping} ms', 'inline': False})
        if failure and msg:
            fields.append({'name': 'Error', 'value': msg[:1024], 'inline': False})
        # KUMA_IMG2_OUTAGE_TRACKING_V1
        # Preserve the existing formatter and Discord routing. Populate IMG2 outage
        # fields when upstream supplies only the current Kuma event timestamp.
        try:
            import datetime as _kdt
            import json as _kjson
            import os as _kos
            from pathlib import Path as _KPath

            _kstate_path = _KPath(__file__).with_name('kuma-img2-outages.json')
            try:
                _kstate = _kjson.loads(_kstate_path.read_text(encoding='utf-8'))
                if not isinstance(_kstate, dict):
                    _kstate = {}
            except (OSError, ValueError):
                _kstate = {}

            _kfield = lambda key: next((str(f.get('value')) for f in fields if f.get('name') == key), None)
            _kzone = _kdt.timezone(_kdt.timedelta(hours=3))
            _ktime = _kfield('Time (Asia/Amman)')
            try:
                _kevent = _kdt.datetime.fromisoformat(_ktime.replace('Z', '+00:00')) if _ktime else _kdt.datetime.now(_kzone)
                _kevent = _kevent.replace(tzinfo=_kzone) if _kevent.tzinfo is None else _kevent.astimezone(_kzone)
            except ValueError:
                _kevent = _kdt.datetime.now(_kzone)
            _kkey = str(name)
            _koffline = _kfield('Went Offline')
            _kchanged = False

            if failure:
                _koffline = _koffline or _kevent.strftime('%A, %d %B %Y %H:%M')
                if not _kfield('Went Offline'):
                    fields.insert(next((i for i, f in enumerate(fields) if f.get('name') == 'Time (Asia/Amman)'), len(fields)),
                                  {'name': 'Went Offline', 'value': _koffline[:1024], 'inline': False})
                _kstate[_kkey] = {'iso': _kevent.isoformat(), 'display': _koffline}
                _kchanged = True
            elif recovery:
                _kprev = _kstate.get(_kkey)
                if isinstance(_kprev, dict):
                    if not _koffline:
                        fields.insert(next((i for i, f in enumerate(fields) if f.get('name') == 'Time (Asia/Amman)'), len(fields)),
                                      {'name': 'Went Offline', 'value': str(_kprev.get('display', ''))[:1024], 'inline': False})
                    if not _kfield('Downtime Duration'):
                        try:
                            _kstart = _kdt.datetime.fromisoformat(_kprev['iso'])
                            _kseconds = max(0, int((_kevent - _kstart).total_seconds()))
                            _kmins = (_kseconds + 30) // 60
                            _kduration = f'{_kmins}m' if _kmins < 60 else f'{_kmins // 60}h {_kmins % 60}m'
                            fields.insert(next((i for i, f in enumerate(fields) if f.get('name') == 'Time (Asia/Amman)'), len(fields)),
                                          {'name': 'Downtime Duration', 'value': _kduration, 'inline': False})
                        except (ValueError, KeyError, TypeError):
                            pass
                    _kstate.pop(_kkey, None)
                    _kchanged = True
            if _kchanged:
                _ktmp = _kstate_path.with_suffix('.tmp')
                _ktmp.write_text(_kjson.dumps(_kstate, indent=2), encoding='utf-8')
                _kos.replace(_ktmp, _kstate_path)
        except Exception as _kerr:
            # Alert delivery must never depend on state-file write permissions.
            print(f'Kuma IMG2 field enrichment skipped: {_kerr}', flush=True)
        embed = {'title': title[:256], 'color': color, 'fields': fields,
                 'timestamp': datetime.now(timezone.utc).isoformat(),
                 'footer': {'text': 'Infrastructure Notifications | PC'}}
        payload = {'username': 'Kuma Alerts',
                   'content': "@everyone [Shahm's PC Server Kuma agent here to Report!]",
                   'allowed_mentions': {'parse': ['everyone']}, 'embeds': [embed]}
        payload = _restore_legacy_kuma_embed(payload)
        return {'name': 'Kuma', 'message': msg or title,
                'discord_payload': payload,
                'metadata': {'mention_everyone': True}}, name
    container=data.get('container') if isinstance(data.get('container'),dict) else data
    if not isinstance(container,dict):raise ValueError('Invalid WUD event')
    name=str(container.get('name') or data.get('name') or 'Container')
    upd=container.get('updateKind') or {}
    if not isinstance(upd,dict):upd={}
    old=str(upd.get('localValue') or 'unknown').removeprefix('sha256:')[:35]
    new=str(upd.get('remoteValue') or 'unknown').removeprefix('sha256:')[:35]
    labels={'available':'Docker Updates Available','rollback':'Docker Update Rolled Back',
            'success':'Docker Update Successful','failure':'Docker Update Failed'}
    title=labels.get(kind,'Docker Update')
    colors={'available':5763719,'rollback':16763904,'success':5763719,'failure':15548997}
    desc=f'**{name}** · Image update\n`{old}` → `{new}`'
    if kind in ('success','failure'):
        desc+=f'\n\nStatus: {"Updated successfully" if kind=="success" else "Update failed"}'
    embed={'title':title,'description':desc,'color':colors.get(kind,3447003),
           'timestamp':datetime.now(timezone.utc).isoformat(),
           'footer':{'text':'SHAHM Server | Asia/Amman'}}
    payload={'username':'Docker Updates | WUD | PC',
             'content':"@everyone [Shahm's PC Server WUD agent here to Report!]",
             'allowed_mentions':{'parse':['everyone']},'embeds':[embed]}
    return {'name':'WUD','message':desc,'discord_payload':payload,'metadata':{'mention_everyone':True}},name


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def reply(self, status, data):
        b=json.dumps(data, ensure_ascii=False).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(b)))
        self.end_headers()
        self.wfile.write(b)
    def access_ok(self):
        return source_allowed(self.client_address[0])
    def do_GET(self):
        if not self.access_ok(): return self.reply(403,{'error':'Denied network'})
        if self.path == '/healthz':return self.reply(200,{'status':'ok'})
        return self.reply(404,{'error':'Not found'})
    def do_POST(self):
        if not self.access_ok():return self.reply(403,{'error':'Denied network'})
        route=self.path.split('?',1)[0]
        parts=route.strip('/').split('/')
        if len(parts)!=3 or parts[0]!='hook' or not hmac.compare_digest(parts[1],SECRET):
            return self.reply(404,{'error':'Not found'})
        kind=parts[2]
        if kind not in {'watcher','kuma','available','rollback','success','failure'}:
            return self.reply(404,{'error':'Not found'})
        try:
            length=int(self.headers.get('Content-Length','0'))
            if not (2 <= length <= 32768):return self.reply(413,{'error':'Invalid size'})
            body=self.rfile.read(length)
            data=json.loads(body)
            if not isinstance(data,dict):raise ValueError('Expected object')
            request,name=normalise(kind,data)
            # Content-based key with five-minute window. Watches native events for repeated deliveries.
            # Watcher has timestamps, so exact repeated event uses same key even across time buckets.
            key_data=json.dumps(data,sort_keys=True,ensure_ascii=False)
            window='' if kind=='watcher' else str(int(time.time()//300))
            request['event_id']='bridge-'+hashlib.sha256((kind+'|'+window+'|'+key_data).encode()).hexdigest()
            target=CONFIG.get('targets',{}).get(kind)
            if not target:
                raise ValueError('Missing dedicated webhook mapping for '+kind)
            request['url']=target
            encoded=json.dumps(request,ensure_ascii=False).encode('utf-8')
            req=Request('http://127.0.0.1:8718/v1/events',data=encoded,method='POST',headers={'Content-Type':'application/json','Authorization':'Bearer '+SETTINGS['TOKEN']})
            with urlopen(req, timeout=12) as resp:
                result=json.loads(resp.read())
                if resp.status!=202 or not result.get('accepted'):
                    raise RuntimeError('API event rejected')
            self.reply(200,{'id':result['event_id'],'accepted':True,'duplicate':result.get('duplicate',False)})
        except (ValueError,KeyError,TypeError) as exc:
            self.reply(400,{'error':type(exc).__name__})
        except (HTTPError,URLError,RuntimeError,OSError) as exc:
            self.reply(503,{'error':type(exc).__name__})

if __name__ == '__main__':
    if not SECRET or len(SECRET)<40: raise SystemExit('Missing relay secret')
    if SETTINGS.get('HOST') not in ('127.0.0.1','::1'):raise SystemExit('Invalid backend settings')
    ThreadingHTTPServer(('0.0.0.0',PORT),Handler).serve_forever()
