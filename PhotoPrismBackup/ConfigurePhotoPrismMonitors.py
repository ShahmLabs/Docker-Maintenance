"""Configure the local and proxy HTTP monitors for PhotoPrism.

Name: ConfigurePhotoPrismMonitors.py
Component: PhotoPrism
Maintainer: HomeLab
Execution: Manual
Trigger: Monitoring operator
Parameters: No command-line arguments
Dependencies: Python, uptime_kuma_api and the configured Kuma server
Permissions: Kuma monitoring operator
Inputs: Kuma connection environment and existing notification names
Outputs: Updated PhotoPrism monitor definitions
Logging: Operator console
ExitCodes: Zero on success. Errors produce a nonzero exit status.
SideEffects: Adds or updates HTTP monitors in Kuma.
Recovery: Restore the previous definitions from the monitoring backup if verification fails.
"""
import os
from uptime_kuma_api import UptimeKumaApi, MonitorType
api=UptimeKumaApi(os.environ['KUMA_URL'],timeout=20,ssl_verify=os.environ.get('KUMA_VERIFY_SSL')=='true')
try:
 api.login(os.environ['KUMA_USER'],os.environ['KUMA_PASS'])
 notifications=api.get_notifications()
 selected=next((n for n in notifications if n.get('name')=='Kuma Alerts' and n.get('active')),None)
 if not selected: raise RuntimeError('No active notification named Kuma Alerts. No monitors modified.')
 targets=[('PhotoPrism | Photo Management | PC','http://local-photoprism:2342/'),('PhotoPrism | HTTPS & TLS | PC','https://photoprism.lab.home.arpa/')]
 for name,url in targets:
  current=next((m for m in api.get_monitors() if m.get('url')==url and str(m.get('type')) in ('http','MonitorType.HTTP')),None)
  options=dict(type=MonitorType.HTTP,name=name,url=url,interval=120,retryInterval=60,maxretries=2,accepted_statuscodes=['200-299','300-399'],maxredirects=0,ignoreTls=False,notificationIDList=[selected['id']])
  if current:
   api.edit_monitor(current['id'],**options)
   print('UPDATED',current['id'],url)
  else:
   api.add_monitor(**options)
   print('CREATED',url)
 for name,url in targets:
  m=next((m for m in api.get_monitors() if m.get('url')==url),None)
  if not m: raise RuntimeError('Monitor missing after save: '+url)
  print('VERIFIED',m['id'],m.get('name'),m.get('interval'),m.get('notificationIDList'))
finally: api.disconnect()

