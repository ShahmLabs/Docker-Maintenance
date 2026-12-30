r"""Local authenticated Discord notification gateway. Python 3.10+, no dependencies.
Summary: Local authenticated Discord notification gateway. Python 3.10+, no dependencies.
Description: Uses Authenticated events and destination settings to produce HTTP responses and event database.
Name: service_api.py
Component: Notification-ServiceAPI
Maintainer: HomeLab
Execution: Python 3.13
Trigger: Start-ServiceAPI.ps1
Parameters: Environment supplied by the launcher
Dependencies: Python standard library and SQLite
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Authenticated events and destination settings
Outputs: HTTP responses and event database
Logging: Event database and process output
ExitCodes: See worker output and scheduler result
SideEffects: Forwards events to configured Discord destinations
Recovery: Check the gateway health and delivery record before retrying to avoid duplicate alerts
Example: .\Start-ServiceAPI.ps1
"""
import hashlib
import hmac
import http.client
import json
import os
import re
import socket
import sqlite3
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from contextlib import closing
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from wud_serviceapi_embed import style_wud_payload

BASE = Path(__file__).resolve().parent
DB_PATH = Path(os.environ.get('SERVICEAPI_DB', str(BASE / 'events.sqlite3')))
HOST = os.environ.get('SERVICEAPI_HOST', '127.0.0.1')
PORT = int(os.environ.get('SERVICEAPI_PORT', '8718'))
TOKEN = os.environ.get('SERVICEAPI_TOKEN', '')
CONFIG = Path(os.environ.get('SERVICEAPI_CONFIG', str(BASE / 'destinations.json')))
MAX_BODY = 32768
STOP = threading.Event()
LOCK = threading.Lock()


def validate_webhook(value):
    url = urllib.parse.urlsplit(value)
    if url.scheme != 'https' or url.hostname not in {'discord.com', 'discordapp.com', 'canary.discord.com', 'ptb.discord.com'}:
        raise ValueError('Only official Discord HTTPS webhook destinations are allowed')
    if not re.fullmatch(r'/api(?:/v\d+)?/webhooks/\d+/[A-Za-z0-9_-]+/?', url.path):
        raise ValueError('Invalid Discord webhook URL path')
    if url.username or url.password or url.port not in (None, 443) or url.query or url.fragment:
        raise ValueError('Invalid Discord webhook URL components')
    return value


def destination(request):
    # Clients can supply their own webhook URL, or a configured destination name.
    # Both require the same API token. In production prefer aliases to avoid spreading URLs.
    provided = request.get('url') or request.get('destination') or 'default'
    if not isinstance(provided, str):
        raise ValueError('Destination must be a string')
    if provided.startswith('https://'):
        return validate_webhook(provided)
    mapping = json.loads(CONFIG.read_text(encoding='utf-8')) if CONFIG.is_file() else {}
    target = mapping.get(provided)
    if not isinstance(target, str):
        raise ValueError('Unknown destination alias')
    return validate_webhook(os.path.expandvars(target))


def db():
    conn = sqlite3.connect(DB_PATH, timeout=10)
    conn.execute('PRAGMA journal_mode=WAL')
    conn.execute('CREATE TABLE IF NOT EXISTS events (id TEXT PRIMARY KEY, payload TEXT NOT NULL, target TEXT NOT NULL, status TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, created_at REAL NOT NULL, last_error TEXT)')
    conn.commit()
    return conn


def clean(value, limit=1000):
    return str(value or '').replace('@everyone', '@ everyone').replace('@here', '@ here')[:limit]


def discord_payload(data):
    kind = str(data.get('type') or data.get('metadata', {}).get('type') or 'info').lower()
    colors = {'success': 0x2ECC71, 'recovery': 0x2ECC71, 'up': 0x2ECC71,
              'failure': 0xE74C3C, 'error': 0xE74C3C, 'down': 0xE74C3C,
              'warning': 0xF1C40F, 'update': 0x3498DB, 'info': 0x5865F2}
    if kind not in colors:
        kind = 'info'
    name = clean(data.get('name'), 120)
    message = clean(data.get('message'), 4000)
    metadata = data.get('metadata') or {}
    if not isinstance(metadata, dict):
        raise ValueError('metadata must be an object')
    fields = []
    for key, value in metadata.items():
        if key in {'type', 'mention_everyone'} or value is None:
            continue
        if len(fields) >= 20:
            break
        if isinstance(value, (dict, list)):
            value = json.dumps(value, ensure_ascii=False)
        fields.append({'name': clean(key, 200), 'value': f'`{clean(value, 950).replace("`", "ˈ")}`', 'inline': True})
    embed = {'title': f'{name} | {kind.upper()}', 'description': message, 'color': colors[kind],
             'timestamp': datetime.now(timezone.utc).isoformat(), 'fields': fields,
             'footer': {'text': 'Infrastructure Notifications | PC'}}
    # @everyone only when the explicitly authenticated sender opts in.
    mention_everyone = metadata.get('mention_everyone') is True
    return {'username': 'Infrastructure Alerts | PC', 'content': '@everyone' if mention_everyone else '',
            'allowed_mentions': {'parse': ['everyone'] if mention_everyone else []}, 'embeds': [embed]}


# ServiceAPICompatPayloadV2
# Authenticated clients can submit a preserved Discord embed.
def preserved_discord_payload(request):
    value = request.get('discord_payload')
    if not isinstance(value, dict):
        raise ValueError('discord_payload must be an object')
    if set(value) - {'username', 'content', 'embeds', 'allowed_mentions'}:
        raise ValueError('Unsupported Discord payload keys')
    username = value.get('username', 'Infrastructure Alerts | PC')
    content = value.get('content', '')
    embeds = value.get('embeds', [])
    mentions = value.get('allowed_mentions', {'parse': []})
    metadata = request.get('metadata') or {}
    if not isinstance(metadata, dict):
        raise ValueError('metadata must be an object')
    if not isinstance(username, str) or not 1 <= len(username) <= 80:
        raise ValueError('Invalid Discord username')
    if not isinstance(content, str) or len(content) > 2000:
        raise ValueError('Invalid Discord content')
    if not isinstance(embeds, list) or not 1 <= len(embeds) <= 10:
        raise ValueError('Expected 1-10 Discord embeds')
    if not isinstance(mentions, dict) or set(mentions) != {'parse'}:
        raise ValueError('Invalid allowed_mentions')
    parsed = mentions['parse']
    if not isinstance(parsed, list) or any(item not in ('everyone', 'users', 'roles') for item in parsed):
        raise ValueError('Invalid mention settings')
    if len(set(parsed)) != len(parsed):
        raise ValueError('Duplicated mention setting')
    if 'everyone' in parsed and metadata.get('mention_everyone') is not True:
        raise ValueError('Explicit mention_everyone required')
    for embed in embeds:
        if not isinstance(embed, dict) or set(embed) - {'title', 'description', 'color', 'timestamp', 'footer', 'fields', 'url', 'author', 'thumbnail', 'image'}:
            raise ValueError('Invalid Discord embed')
        if not isinstance(embed.get('title', ''), str) or len(embed.get('title', '')) > 256:
            raise ValueError('Invalid embed title')
        if not isinstance(embed.get('description', ''), str) or len(embed.get('description', '')) > 4096:
            raise ValueError('Invalid embed description')
        if 'color' in embed and (type(embed['color']) is not int or not 0 <= embed['color'] <= 16777215):
            raise ValueError('Invalid embed color')
        if 'footer' in embed and (not isinstance(embed['footer'], dict) or not isinstance(embed['footer'].get('text'), str)):
            raise ValueError('Invalid footer')
        if 'fields' in embed and (not isinstance(embed['fields'], list) or len(embed['fields']) > 25):
            raise ValueError('Invalid fields')
    return {'username': username, 'content': content, 'allowed_mentions': {'parse': parsed}, 'embeds': embeds}


def kuma_problem(database):
    try:
        with closing(http.client.HTTPConnection('127.0.0.1', 4301, timeout=3)) as client:
            client.request('GET', '/dashboard')
            response = client.getresponse()
            if response.status != 200 or b'Uptime Kuma' not in response.read(4096):
                return f'Unexpected dashboard response on port 4301 (HTTP {response.status}).'
    except (OSError, http.client.HTTPException) as exc:
        return f'Dashboard unreachable on port 4301 ({type(exc).__name__}). Check local-uptime-kuma.'
    # Push traffic and group rollups can continue while scheduled probes are stuck.
    try:
        with closing(sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=2)) as conn:
            if not conn.execute("""
                SELECT 1 FROM monitor m JOIN heartbeat h ON h.monitor_id=m.id
                WHERE m.active=1 AND m.type IN ('http','port','dns')
                  AND h.time BETWEEN datetime('now','-3 minutes') AND datetime('now','+1 minute')
                LIMIT 1
            """).fetchone():
                return 'Dashboard reachable, but no active HTTP, port or DNS check ran in the last three minutes.'
    except sqlite3.Error as exc:
        return f'Dashboard reachable, but Alerts.API cannot verify the Kuma heartbeat database ({type(exc).__name__}).'
    return None


def record_kuma_change(problem):
    with LOCK, closing(db()) as conn, conn:
        conn.execute('CREATE TABLE IF NOT EXISTS kuma_watch (id INTEGER PRIMARY KEY, down INTEGER, event_id TEXT)')
        last = conn.execute('SELECT down,event_id FROM kuma_watch WHERE id=1').fetchone()
        if bool(problem) == bool(last and last[0]):
            return
        # Wait for the previous event to leave the queue so a retry cannot reverse the alert order.
        if last and conn.execute("SELECT 1 FROM events WHERE id=? AND status='pending'", (last[1],)).fetchone():
            return
        config = json.loads((BASE / 'bridge-settings.json').read_text(encoding='utf-8-sig'))
        target = validate_webhook(config['targets']['kuma'])
        event = {'name': 'Uptime Kuma monitoring', 'type': 'down' if problem else 'up',
                 'message': problem or 'Dashboard reachable and scheduled checks are recording heartbeats again.'}
        payload = json.dumps(unified_notification_layout(event, discord_payload(event)))
        now = time.time()
        identifier = hashlib.sha256(f'kuma-watch-{time.time_ns()}'.encode()).hexdigest()
        conn.execute("INSERT INTO events(id,payload,target,status,next_at,created_at) VALUES(?,?,?,'pending',?,?)",
                     (identifier, payload, target, now, now))
        conn.execute('INSERT OR REPLACE INTO kuma_watch VALUES(1,?,?)', (int(bool(problem)), identifier))


def watch_kuma(server, database):
    failures = successes = 0
    while not STOP.wait(60):
        try:
            problem = kuma_problem(database)
            failures = failures + 1 if problem else 0
            successes = 0 if problem else successes + 1
            if failures >= 3 or successes >= 2:
                record_kuma_change(problem)
            server.last_watch = time.monotonic()
        except Exception as exc:
            print('Kuma watch error:', type(exc).__name__, flush=True)


def process(server):
    while not STOP.wait(1):
        try:
            with LOCK:
                conn = db()
                try:
                    rows = conn.execute("SELECT id,payload,target,attempts FROM events WHERE status='pending' AND next_at <= ? ORDER BY created_at LIMIT 3", (time.time(),)).fetchall()
                finally:
                    conn.close()
            for identifier, payload, target, attempts in rows:
                retry = min(3600, 2 ** min(attempts + 1, 10))
                state = 'pending'
                err = None
                try:
                    request = urllib.request.Request(target, data=json.dumps(normalize(json.loads(payload)), ensure_ascii=False).encode('utf-8'), headers={'Content-Type': 'application/json', 'User-Agent': 'LocalServiceAPI/1.0'}, method='POST')
                    with urllib.request.urlopen(request, timeout=15) as resp:
                        if resp.status not in (200, 204):
                            raise RuntimeError(f'Unexpected webhook response: {resp.status}')
                    state = 'sent'
                except urllib.error.HTTPError as e:
                    err = f'HTTP {e.code}'
                    if e.code == 429:
                        try:
                            retry = min(3600, max(1, float(e.headers.get('Retry-After', '5'))))
                        except (TypeError, ValueError):
                            retry = 5
                    if 400 <= e.code < 500 and e.code != 429:
                        state = 'failed'
                except Exception as e:
                    err = type(e).__name__  # Never log URLs or message payloads.
                if attempts >= 10 and state == 'pending':
                    state = 'failed'
                with LOCK:
                    conn = db()
                    try:
                        conn.execute('UPDATE events SET status=?, attempts=?, next_at=?, last_error=? WHERE id=?', (state, attempts + 1, time.time() + retry, err, identifier))
                        conn.commit()
                    finally:
                        conn.close()
            server.last_poll = time.monotonic()
        except Exception as e:
            print('Worker error:', type(e).__name__, flush=True)



# UnifiedNotificationLayoutV1
# This layout is shared by all authenticated notification sources.
# PerServiceNotificationLayoutV2
# Keep the sender identity, original announcement, embed title, footer and version details.
def unified_notification_layout(request, payload):
    if not isinstance(payload, dict):
        raise ValueError('Invalid notification payload')
    metadata = request.get('metadata') or {}
    if not isinstance(metadata, dict):
        raise ValueError('Invalid metadata')
    name = str(request.get('name') or '').lower()
    username = str(payload.get('username') or '').strip()
    if username in ('WUD | PC', 'WUD | Docker | PC'):
        username = 'Docker Updates | WUD | PC'
    if username == 'GPG | PC':
        username = 'GPG Agent | PC'
    if not username or username == 'Infrastructure Alerts | PC':
        if 'kuma' in name: username = 'Kuma Alerts'
        elif 'wud' in name: username = 'Docker Updates | WUD | PC'
        elif 'winget' in name or 'windows update' in name: username = 'WinGet | PC'
        elif 'gpg' in name: username = 'GPG Agent | PC'
        elif 'nextcloud' in name: username = 'Nextcloud | Lifecycle & Maintenance | PC'
        elif 'photoprism' in name: username = 'PhotoPrism | PC'
        else: username = 'Infrastructure | PC'
    payload['username'] = username[:80]
    embeds = payload.get('embeds') or []
    if not isinstance(embeds, list) or not embeds:
        raise ValueError('Missing Discord embeds')
    # Preserve original title, full description, original colors, fields and footers.
    # Only supply a footer for generated messages that lack one.
    for embed in embeds:
        if not isinstance(embed, dict):raise ValueError('Invalid Discord embed')
        embed.setdefault('timestamp', datetime.now(timezone.utc).isoformat())
        if not embed.get('footer'):
            embed['footer'] = {'text':'Infrastructure Notifications | PC'}
    return normalize(payload)

# Central outbound presentation policy, no network or persistent state.
import re
from datetime import datetime, timezone

GREEN=0x57F287
BLUE=0x3498DB
YELLOW=0xFEE75C
ORANGE=0xE67E22
RED=0xED4245
GREY=0x95A5A6
COLORS={**dict.fromkeys((0x2ECC71,0x00FF00,0x28A745,0x22C55E,0x4CAF50),GREEN),**dict.fromkeys((0xE74C3C,0xFF0000,0xDC3545,0xE53935,0xF44336,15158332),RED),**dict.fromkeys((0xF1C40F,16753920,16763904),YELLOW),0x5865F2:BLUE,15105570:ORANGE}

def unmention(s):
    return re.sub(r'@(?:everyone|here)\b|<@(?:[!&])?\d+>', '', s, flags=re.I)

def field_value(value):
    if not isinstance(value,str): return value
    value=unmention(value).strip()
    # Keep rich text, links, existing code and multiline diagnostic details readable.
    if value and len(value)<=1022 and not re.search(r'[`\n\r]|https?://|\*\*|\[[^]]+\]\(',value):
        return '`'+value+'`'
    return value or 'Not available'

def normalize(payload):
    payload['allowed_mentions']={'parse':[]}
    content=unmention(str(payload.pop('content','') or '')).strip()
    if re.fullmatch(r'\[.*?agent here to Report!\]',content,re.I): content=''
    embeds=payload.get('embeds') or []
    for e in embeds:
        title=unmention(str(e.get('title',''))).strip()
        m=re.fullmatch(r'(?:[✅❌]\s*)?Your service (.+?) (is up|is back up|went down)[.!]?\s*(?:[✅❌])?',title,re.I)
        if m:
            status='Down' if m[2].lower()=='went down' else 'Up'
            title='Kuma | '+status+' | '+m[1]
            e['color']=RED if status=='Down' else GREEN
        if title: e['title']=title[:256]
        low=title.lower()
        color=e.get('color')
        if color is not None: e['color']=COLORS.get(color,color)
        if re.search(r'\bdocker updates? available\b',low): e['color']=BLUE
        elif re.search(r'\bdocker update rollback\b',low): e['color']=ORANGE
        elif re.search(r'\bwindows updates? \| detected\b',low): e['color']=BLUE
        elif re.search(r'\btorrent status \| daily report\b',low) and e.get('color') in (GREEN, BLUE): e['color']=GREEN
        for key in ('description',):
            if isinstance(e.get(key),str): e[key]=unmention(e[key])
        for f in e.get('fields',[]):
            if isinstance(f,dict):
                f['name']=unmention(str(f.get('name',''))).strip() or 'Details'
                f['value']=field_value(f.get('value'))
        for key in ('footer','author'):
            obj=e.get(key)
            if isinstance(obj,dict):
                k='text' if key=='footer' else 'name'
                if isinstance(obj.get(k),str): obj[k]=unmention(obj[k]) or 'Infrastructure | PC'
    # Retain substantive content inside an embed, not as a separate message.
    if content and embeds:
        e=embeds[0]; desc=e.get('description','') or ''
        if content not in desc and len(desc)+len(content)+2<=4096:
            e['description']=(desc+'\n\n'+content).strip()
        elif content not in desc and len(embeds)<10:
            embeds.append({'description':content[:4096],'color':BLUE})
        elif content not in desc:
            raise ValueError('Cannot safely preserve notification content inside embeds')
    # Discord aggregate text budget: avoid rejecting a previously valid large embed solely due to code delimiters.
    def size():
        return sum(len(str(e.get('title','')))+len(str(e.get('description','')))+len(str(e.get('footer',{}).get('text','')))+len(str(e.get('author',{}).get('name','')))+sum(len(str(f.get('name','')))+len(str(f.get('value',''))) for f in e.get('fields',[])) for e in embeds)
    if size()>6000:
        for e in embeds:
            for f in e.get('fields',[]):
                v=f.get('value','')
                if isinstance(v,str) and v.startswith('`') and v.endswith('`') and v.count('`')==2: f['value']=v[1:-1]
                if size()<=6000: return payload
    return payload



class NotificationServer(ThreadingHTTPServer):
    if os.name == 'nt':
        allow_reuse_address = False

        def server_bind(self):
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            super().server_bind()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        # Deliberately avoid logging request paths and request bodies.
        pass

    def reply(self, status, data):
        body = json.dumps(data).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == '/healthz':
            if not self.server.worker.is_alive():
                return self.reply(503, {'status': 'worker stopped'})
            # A batch can wait on three 15-second deliveries and SQLite contention.
            if time.monotonic() - self.server.last_poll > 90:
                return self.reply(503, {'status': 'queue stalled'})
            if hasattr(self.server, 'last_watch') and time.monotonic() - self.server.last_watch > 150:
                return self.reply(503, {'status': 'Kuma watch stalled'})
            return self.reply(200, {'status': 'ok'})
        parsed = urllib.parse.urlsplit(self.path)
        if parsed.path == '/v1/events/status':
            if not hmac.compare_digest(self.headers.get('Authorization', ''), 'Bearer ' + TOKEN):
                return self.reply(401, {'error': 'Unauthorized'})
            identifiers = urllib.parse.parse_qs(parsed.query).get('id', [])
            if len(identifiers) != 1 or not re.fullmatch('[0-9a-f]{64}', identifiers[0]):
                return self.reply(400, {'error': 'Invalid event identifier'})
            with LOCK:
                conn = db()
                try:
                    row = conn.execute('SELECT status,attempts,last_error FROM events WHERE id=?', (identifiers[0],)).fetchone()
                finally:
                    conn.close()
            if row is None:
                return self.reply(404, {'error': 'Event not found'})
            return self.reply(200, {'status': row[0], 'attempts': row[1], 'last_error': row[2]})
        return self.reply(404, {'error': 'Not found'})

    def do_POST(self):
        if self.path != '/v1/events':
            return self.reply(404, {'error': 'Not found'})
        bearer = self.headers.get('Authorization', '')
        if not hmac.compare_digest(bearer, 'Bearer ' + TOKEN):
            return self.reply(401, {'error': 'Unauthorized'})
        try:
            length = int(self.headers.get('Content-Length', '0'))
            if length < 2 or length > MAX_BODY:
                return self.reply(413, {'error': 'Invalid payload size'})
            request = json.loads(self.rfile.read(length))
            if not isinstance(request, dict):
                raise ValueError('Expected JSON object')
            if not isinstance(request.get('name'), str) or not request['name'].strip():
                raise ValueError('name is required')
            if not isinstance(request.get('message'), str) or not request['message'].strip():
                raise ValueError('message is required')
            target = destination(request)
            outgoing = preserved_discord_payload(request) if 'discord_payload' in request else discord_payload(request)
            outgoing = style_wud_payload(request, outgoing)
            outgoing = unified_notification_layout(request, outgoing)
            payload = json.dumps(outgoing, ensure_ascii=False)
            if len(payload.encode('utf-8')) > 16000:
                raise ValueError('Discord payload too large')
            dedup = request.get('event_id')
            if dedup is not None and (not isinstance(dedup, str) or not 1 <= len(dedup) <= 128):
                raise ValueError('event_id must be a string with 1-128 characters')
            identifier = hashlib.sha256((dedup if dedup else str(time.time_ns())).encode('utf-8')).hexdigest()
            with LOCK:
                conn = db()
                try:
                    cursor = conn.execute('INSERT OR IGNORE INTO events(id,payload,target,status,next_at,created_at) VALUES(?,?,?,\'pending\',?,?)', (identifier, payload, target, time.time(), time.time()))
                    conn.commit()
                    inserted = cursor.rowcount > 0
                finally:
                    conn.close()
            return self.reply(202, {'accepted': True, 'event_id': identifier, 'duplicate': not inserted})
        except (ValueError, json.JSONDecodeError, UnicodeDecodeError) as e:
            return self.reply(400, {'error': str(e)[:250]})
        except Exception as e:
            return self.reply(500, {'error': type(e).__name__})


def main():
    if len(TOKEN) < 32:
        raise SystemExit('SERVICEAPI_TOKEN must be set to a random secret of at least 32 characters')
    if HOST not in ('127.0.0.1', '::1'):
        raise SystemExit('For safety, bind to loopback only and connect other services through a restricted proxy')
    # Claim the listener before touching the outbox or starting a second sender.
    with NotificationServer((HOST, PORT), Handler) as server:
        DB_PATH.parent.mkdir(parents=True, exist_ok=True)
        with LOCK:
            db().close()
        server.last_poll = time.monotonic()
        server.worker = threading.Thread(target=process, args=(server,), daemon=True)
        server.worker.start()
        if database := os.environ.get('SERVICEAPI_KUMA_DB'):
            server.last_watch = time.monotonic()
            threading.Thread(target=watch_kuma, args=(server, Path(database)), daemon=True).start()
        print(f'ServiceAPI running on {HOST}:{PORT}', flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
        finally:
            STOP.set()


if __name__ == '__main__':
    main()

