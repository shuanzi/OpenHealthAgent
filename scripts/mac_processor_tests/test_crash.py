from contextlib import contextmanager
import json
import multiprocessing
import os

import pytest

from health_server.mac_store import MacWarehouse
from health_server.relay_crypto import seal_batch,verify_receipt
from test_store import store,MemoryKeys


def crash_accept(config,values,raw,after_commit):
    warehouse=MacWarehouse(config,MemoryKeys(values))
    original=warehouse.transaction
    @contextmanager
    def crashing(**kwargs):
        with original(**kwargs) as db:
            yield db
            if not after_commit:os._exit(31)
        os._exit(32)
    warehouse.transaction=crashing
    warehouse.accept(raw)
    os._exit(99)


@pytest.mark.parametrize('after_commit',[False,True])
def test_process_exit_keeps_facts_tasks_and_receipt_atomic(store,after_commit):
    cfg,w,keys,_,device,p,batch=store
    raw=seal_batch(batch,p,device)
    process=multiprocessing.get_context('spawn').Process(target=crash_accept,args=(cfg,keys.values,raw,after_commit))
    process.start();process.join(20)
    if process.is_alive():process.kill();process.join();pytest.fail('synthetic crash deadline exceeded')
    assert process.exitcode==(32 if after_commit else 31)
    restarted=MacWarehouse(cfg,keys)
    with restarted.transaction() as db:
        for table in ('health_samples','rm3_batches','rm3_jobs','rm3_receipts'):
            assert db.execute('SELECT count(*) FROM '+table).fetchone()[0]==int(after_commit)
    restarted.accept(raw)
    verify_receipt(restarted.receipt_for(json.loads(raw)['header']['envelope_id']),raw,p)
    with restarted.transaction() as db:assert db.execute('SELECT count(*) FROM health_samples').fetchone()[0]==1
