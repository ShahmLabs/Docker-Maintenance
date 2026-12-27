"""WUD-only Discord embed styling for the existing ServiceAPI ingress.
Never contacts Discord, mutates request metadata, or modifies another source.
Bounded local immutable image inspection is permitted for terminal WUD events.
"""
import json
import re
import os
import subprocess
from pathlib import Path
from datetime import datetime, timezone

TITLE = {'available': 'Docker Updates Available', 'success': 'Docker Update Successful',
         'failure': 'Docker Update Failed', 'rollback': 'Docker Update Rollback'}
COLOR = {'available': 5763719, 'success': 5763719,
         'failure': 15548997, 'rollback': 15105570}


def _image_label_version(record, identity):
    if not isinstance(record, dict) or record.get('Id', '').lower() != identity.lower():
        return ''
    labels = (record.get('Config') or {}).get('Labels') or {}
    if not isinstance(labels, dict):
        return ''
    def valid(value):
        return isinstance(value, str) and re.fullmatch(r'[vV]?[0-9][A-Za-z0-9._+~-]{0,95}', value) is not None
    version = labels.get('org.opencontainers.image.version', '')
    build = labels.get('build_version', '')
    match = re.search(r'Linuxserver\.io version:-\s*([^\s]+)\s+Build-date:-', build) if isinstance(build, str) else None
    build_version = match.group(1) if match else ''
    if version and not valid(version):
        return ''
    if build_version and not valid(build_version):
        return ''
    if version and build_version and version != build_version:
        return ''
    return version or build_version or ''


def _immutable_image_version(identity):
    # This resolver uses the exact local image identity, never a container label,
    # mutable tag, registry request, shell expression, or remote Docker context.
    if not isinstance(identity, str) or not re.fullmatch(r'sha256:[0-9a-fA-F]{64}', identity):
        return ''
    docker = Path(os.environ.get('ProgramFiles', r'C:\Program Files')) / 'Docker' / 'Docker' / 'resources' / 'bin' / 'docker.exe'
    if os.name != 'nt' or not docker.is_file():
        return ''
    try:
        completed = subprocess.run([str(docker), '--context', 'desktop-linux', 'image', 'inspect', identity.lower()],
                                   capture_output=True, text=True, encoding='utf-8', errors='replace',
                                   timeout=3, check=True, creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
        rows = json.loads(completed.stdout)
        if not isinstance(rows, list) or len(rows) != 1:
            return ''
        return _image_label_version(rows[0], identity)
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        # Digest is the reliable fallback. Do not make notification delivery
        # depend on Docker access from the ServiceAPI runtime account.
        return ''


def _string(obj):
    return str(obj) if obj is not None else ''


def _flatten(obj, depth=0):
    if depth > 5:
        return []
    if isinstance(obj, dict):
        output = [obj]
        for value in obj.values():
            if isinstance(value, (dict, list)):
                output.extend(_flatten(value, depth + 1))
            elif isinstance(value, str) and value.lstrip().startswith(('{', '[')):
                try:
                    output.extend(_flatten(json.loads(value), depth + 1))
                except (ValueError, TypeError):
                    pass
        return output
    if isinstance(obj, list):
        result = []
        for item in obj[:30]:
            result.extend(_flatten(item, depth + 1))
        return result
    return []


def _first(dicts, *keys):
    for obj in dicts:
        for key in keys:
            value = obj.get(key)
            if value is not None and value != '' and not isinstance(value, (dict, list)):
                return _string(value)
    return ''


def _identify(request, payload):
    metadata = request.get('metadata') or {}
    if not isinstance(metadata, dict):
        return False
    evidence = [_string(request.get('name')), _string(request.get('destination')),
                _string(payload.get('username')), _string(metadata.get('source')),
                _string(metadata.get('service'))]
    for embed in payload.get('embeds') or []:
        if isinstance(embed, dict):
            evidence.append(_string(embed.get('title')))
    # Explicit WUD identity or original WUD event titles, never generic image updates.
    return any(re.search(r'(?i)(?<![a-z])wud(?![a-z])|docker updates? (?:available|successful|failed|rollback)', v)
               for v in evidence)


def _event(request, payload):
    text = ' '.join([_string(request.get('name')),
                     _string(request.get('type')),
                     _string((request.get('metadata') or {}).get('type'))] +
                    [_string(e.get('title')) for e in payload.get('embeds') or [] if isinstance(e, dict)]).lower()
    if 'rollback' in text:
        return 'rollback'
    if 'fail' in text or 'error' in text:
        return 'failure'
    if 'success' in text or 'updated successfully' in text:
        return 'success'
    if 'available' in text:
        return 'available'
    # Only fall back to description when no explicit event type was supplied.
    descriptions = ' '.join(_string(e.get('description')) for e in payload.get('embeds') or [] if isinstance(e, dict)).lower()
    for token, event in [('rollback', 'rollback'), ('failed', 'failure'), ('successful', 'success'), ('available', 'available')]:
        if token in descriptions:
            return event
    return None


def _detail(request, embed):
    metadata = request.get('metadata') or {}
    desc = _string(embed.get('description'))
    texts = '\n'.join([desc, _string(request.get('message'))])
    data = _flatten(request) + _flatten(metadata)
    name = _first(data, 'containerName', 'container_name')
    # Prefer explicit container objects, then bold Discord names.
    for obj in data:
        container = obj.get('container')
        if isinstance(container, dict) and container.get('name'):
            name = name or _string(container['name'])
            break
    match = re.search(r'\*\*([^*\n]{2,120})\*\*\s*[·-]\s*Image (?:update|test)', texts)
    if match:
        name = name or match.group(1)
    if not name:
        match = re.search(r'\b(local-[A-Za-z0-9_.-]+)\b', texts)
        if match:
            name = match.group(1)
    update = next((obj.get('updateKind') for obj in data if isinstance(obj.get('updateKind'), dict)), {})
    old = _string(update.get('localValue')) or _first(data, 'localValue', 'oldVersion', 'old', 'previous')
    new = _string(update.get('remoteValue')) or _first(data, 'remoteValue', 'newVersion', 'new', 'current')
    match = re.search(r'`([^`\n]{1,140})`\s*(?:→|->)\s*`([^`\n]{1,140})`', texts)
    if match:
        old, new = old or match.group(1), new or match.group(2)
    fields = embed.get('fields') or []
    values = {str(f.get('name', '')).strip().lower(): _string(f.get('value')) for f in fields if isinstance(f, dict)}
    image = values.get('image') or _first(data, 'imageName', 'image_name')
    if not image:
        match = re.search(r'(?m)^Image:\s*`?([^`\r\n]+)', texts)
        if match:
            image = match.group(1).strip()
    if not image:
        image_data = next((obj.get('image') for obj in data if isinstance(obj.get('image'), dict)), None)
        if image_data:
            image = _string(image_data.get('name') or image_data.get('image'))
            tag = image_data.get('tag')
            if isinstance(tag, dict):
                tag = tag.get('value') or tag.get('name')
            if tag and image and not image.endswith(':' + str(tag)):
                image += ':' + str(tag)
    watcher = values.get('watcher') or _first(data, 'watcherName')
    if not watcher:
        match = re.search(r'(?m)^Watcher:\s*`?([^`\r\n]+)', texts)
        if match:
            watcher = match.group(1).strip()
    if not watcher:
        for obj in data:
            val = obj.get('watcher')
            if isinstance(val, str) and val:
                watcher = val
                break
    status = values.get('status')
    if not status:
        match = re.search(r'(?m)^Status:\s*([^\r\n]+)', texts)
        if match:
            status = match.group(1).strip()
    return name, old, new, image, watcher, status


def style_wud_payload(request, payload):
    if not isinstance(request, dict) or not isinstance(payload, dict) or not _identify(request, payload):
        return payload
    # Enforce embed-only WUD notifications even for unknown/test events.
    payload = dict(payload)
    payload.pop('content', None)
    payload['allowed_mentions'] = {'parse': []}
    # MANAGED_WUD_EVENT_V1 / V2: select event metadata, then share the original layout.
    metadata = request.get('metadata') or {}
    managed = metadata.get('managed_event') if isinstance(metadata, dict) else None
    if not isinstance(managed, dict):
        # Native trigger results are not authenticated deployment receipts.
        # Preserve test and availability layouts and their original colors.
        embeds = payload.get('embeds') or []
        if not isinstance(embeds, list):
            return payload
        clean = []
        for item in embeds:
            if not isinstance(item, dict):
                continue
            item = dict(item)
            title = str(item.get('title') or '')
            if re.search(r'(?i)docker update (?:successful|failed|rolled back|rollback)', title):
                reported_success = 'successful' in title.lower()
                item['title'] = 'Docker Trigger Completed' if reported_success else 'Docker Trigger Error Reported'
                observed_name = _detail(request, item)[0]
                observed_name = re.sub(r'[\r\n`*<>]', '', observed_name)[:120]
                prefix = ('**' + observed_name + '** · WUD trigger report\n\n') if observed_name else ''
                item['description'] = prefix + ('WUD reported trigger completion. Deployment outcome not independently verified.' if reported_success
                                       else 'WUD reported a trigger error. Deployment outcome not independently verified.')
                # Do not carry forward fields asserting an unverified image or outcome.
                item.pop('fields', None)
            clean.append(item)
        payload['embeds'] = clean
        if (metadata.get('wud_trigger_report') is True or any(str(e.get('title','')).startswith(('Docker Test ', 'Docker Trigger ')) for e in clean)):
            return payload
    if isinstance(managed, dict):
        event = managed.get('type')
        styles = {
            'info': ('Docker Update Verification', 5763719, 'Verification passed'),
            'progress': ('Docker Update In Progress', 3447003, 'Update in progress'),
            'success': (TITLE['success'], COLOR['success'], 'Updated successfully. Kuma UP.'),
            'failure': (TITLE['failure'], COLOR['failure'], 'Update failed'),
            'recovery': ('Docker Update Rolled Back', COLOR['success'], 'Original image and data restored. Kuma UP.'),
            'rollback': (TITLE['rollback'], COLOR['rollback'], 'Rollback in progress'),
            'rollback_failed': ('Docker Update Rollback Failed', COLOR['failure'], 'Rollback failed. Further deployments blocked.'),
        }
        if event not in styles:
            raise ValueError('Unknown managed WUD event')
        title, color, status = styles[event]
    else:
        managed = None
        event = _event(request, payload)
        if event is None:
            return payload
        title, color = TITLE[event], COLOR[event]
    embeds = payload.get('embeds') or []
    if not isinstance(embeds, list) or not embeds or not isinstance(embeds[0], dict):
        return payload
    payload = dict(payload)
    embed = dict(embeds[0])
    name, old, new, image, watcher, status = _detail(request, embed)
    resolved_version = ''
    if managed is not None:
        def safe(value, limit):
            return re.sub(r'[\r\n`*<>]', '', str(value or ''))[:limit]
        name = safe(managed.get('container'), 120) or 'WUD Managed Updates'
        old = safe(managed.get('old'), 140)
        new = safe(managed.get('new'), 140)
        # The existing dispatcher supplies local immutable image IDs in old/new.
        # Its image field describes the PRE-deployment container, not the new image.
        image = ''
        identity = new if event == 'success' else old if event == 'recovery' else ''
        if re.fullmatch(r'sha256:[0-9a-fA-F]{64}', identity):
            image = identity.lower()
            resolved_version = _immutable_image_version(image)
        watcher = safe(managed.get('watcher'), 80) or 'local'
        status = styles[event][2]
        if event in ('failure', 'rollback_failed', 'progress', 'rollback'):
            # Preserve the actual dispatcher explanation, including uncertain recovery.
            status = safe(managed.get('message'), 300) or status
        if event in ('success', 'recovery') and not image and managed.get('test') is False:
            title = 'Docker Update Outcome Unverified'
            color = COLOR['rollback']
            status = 'Terminal event received without a valid immutable image identity. Inspect the local receipt.'
        if managed.get('test') is not False:
            title = 'Test | ' + title
            status = 'Test only. ' + status.replace('Kuma UP.', 'Kuma simulated.')
            if event == 'info':
                status = 'Test only. Notification verification.'
        # Match the rich watcher's original footer and announcement convention.
        embed['footer'] = {'text': 'PC Server | Asia/Amman'}
        payload.pop('content', None)
        payload['allowed_mentions'] = {'parse': []}
    original_desc = _string(embed.get('description'))
    # Rich watcher already supplies the exact old layout. Keep it intact.
    if name:
        description = '**' + name[:120] + '** · Image update'
        if old and new:
            if managed is not None and event != 'success':
                description += '\n\nOriginal: `' + old[:140].replace('`', '') + '`\nCandidate: `' + new[:140].replace('`', '') + '`'
            else:
                description += '\n\n`' + old[:140].replace('`', '') + '` → `' + new[:140].replace('`', '') + '`'
        if image:
            label = ('Deployed image ID' if event == 'success' else 'Restored image ID') if managed is not None else 'Image'
            if resolved_version:
                version_label = 'Deployed build' if event == 'success' else 'Restored build'
                description += '\n\n' + version_label + ': `' + resolved_version + '`'
            description += '\n\n' + label + ': `' + image[:200].strip('`') + '`'
        if watcher:
            description += '\nWatcher: `' + watcher[:80].strip('`') + '`'
        if not status:
            status = {'success': 'Updated successfully', 'failure': 'Update failed',
                      'rollback': 'Rollback performed', 'available': 'Update available'}[event]
        description += '\nStatus: ' + status[:300]
        embed['description'] = description[:4096]
    elif original_desc:
        embed['description'] = original_desc
    embed['title'] = title
    embed['color'] = color
    original_footer = embed.get('footer') or {}
    if not original_footer or original_footer.get('text') == 'Infrastructure Notifications | PC':
        embed['footer'] = {'text': 'PC Server | Asia/Amman'}
    embed.setdefault('timestamp', datetime.now(timezone.utc).isoformat())
    payload['embeds'] = [embed] + embeds[1:]
    payload['username'] = 'Docker Updates | WUD | PC'
    # WUD payloads never request mentions.
    return payload

