"""Mandatory native Darwin SQLCipher evidence, deliberately outside ordinary pytest."""
import hashlib
from pathlib import Path
import secrets
import sqlite3
import subprocess
import sys

import pytest
from sqlcipher3 import dbapi2 as cipher


def connect(path,key):
    assert sys.platform=='darwin','This gate must run natively on macOS'
    db=cipher.connect(path)
    db.execute('PRAGMA key = "x\''+key.hex()+'\'"')
    db.execute('PRAGMA cipher_memory_security = ON')
    db.execute('PRAGMA temp_store = MEMORY')
    try:
        db.execute('PRAGMA synchronous = FULL')
        return db
    except Exception:
        db.close()
        raise


def test_native_restart_wrong_key_and_wal_no_plaintext(tmp_path):
    key=secrets.token_bytes(32)
    sentinel=b'SYNTHETIC_RM1_HEALTH_SENTINEL_'+secrets.token_hex(20).encode()
    path=tmp_path/'synthetic.db'
    db=connect(path,key)
    try:
        assert db.execute('PRAGMA cipher_version').fetchone()[0]
        assert db.execute('PRAGMA synchronous').fetchone()[0]==2
        assert db.execute('PRAGMA journal_mode=WAL').fetchone()[0]=='wal'
        db.execute('PRAGMA wal_autocheckpoint=0')
        db.execute('CREATE TABLE sample(value BLOB)')
        db.execute('INSERT INTO sample VALUES (?)',(sentinel,));db.commit()
        assert (tmp_path/'synthetic.db-wal').stat().st_size>0
        wal=(tmp_path/'synthetic.db-wal').read_bytes()
        assert sentinel not in wal
        before=path.stat().st_size
        assert db.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()==(0,0,0)
        assert (tmp_path/'synthetic.db-wal').stat().st_size==0
        assert path.stat().st_size>before  # sample page has moved from WAL to the main DB
        assert db.execute('SELECT value FROM sample').fetchone()[0]==sentinel
        raw=path.read_bytes()
        assert sentinel not in raw
        assert not raw.startswith(b'SQLite format 3')
        with pytest.raises(sqlite3.DatabaseError):
            with sqlite3.connect(path) as plain:plain.execute('SELECT * FROM sample').fetchall()
        # Concurrent new driver connection, followed by a fresh Python process after close.
        second=connect(path,key)
        try:assert second.execute('SELECT value FROM sample').fetchone()[0]==sentinel
        finally:second.close()
    finally:db.close()
    code = "\n".join([
        "import sys,hashlib",
        "from sqlcipher3 import dbapi2 as s",
        "p,key=sys.argv[1],sys.stdin.buffer.read()",
        "c=s.connect(p)",
        "c.execute('PRAGMA key = '+chr(34)+'x'+chr(39)+key.hex()+chr(39)+chr(34))",
        "value=c.execute('SELECT value FROM sample').fetchone()[0]",
        "print(hashlib.sha256(value).hexdigest())",
        "c.close()",
    ])
    result=subprocess.run([sys.executable,'-c',code,str(path)],input=key,capture_output=True,timeout=15)
    assert result.returncode==0,'subprocess reopen failed (diagnostics withheld)'
    assert result.stdout.strip().decode()==hashlib.sha256(sentinel).hexdigest()
    with pytest.raises(cipher.DatabaseError):
        wrong=connect(path,secrets.token_bytes(32))
        try:wrong.execute('SELECT * FROM sample').fetchall()
        finally:wrong.close()
