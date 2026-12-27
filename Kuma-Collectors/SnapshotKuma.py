r"""Copy a Kuma SQLite database using the SQLite backup API.
Summary: Copy a Kuma SQLite database using the SQLite backup API.
Description: Uses Source database to produce Destination database.
Name: SnapshotKuma.py
Component: Kuma-Collectors
Maintainer: HomeLab
Execution: Python 3.13
Trigger: Operator
Parameters: Source and destination database paths
Dependencies: Python sqlite3
Permissions: Existing task or operator account with access to the listed inputs and outputs
Inputs: Source database
Outputs: Destination database
Logging: Standard error
ExitCodes: See worker output and scheduler result
SideEffects: Writes to the specified destination
Recovery: Check the destination integrity before relying on the snapshot
Example: python SnapshotKuma.py source.db new-backup.db
"""
import sqlite3,sys
with sqlite3.connect(sys.argv[1]) as src:
    with sqlite3.connect(sys.argv[2]) as dest:src.backup(dest)
with sqlite3.connect(sys.argv[2]) as db:
    assert db.execute('pragma integrity_check').fetchone()[0]=='ok'
