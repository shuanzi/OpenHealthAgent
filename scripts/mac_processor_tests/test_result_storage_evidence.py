"""A result cache file must be included in the native runner's sentinel scan."""
from pathlib import Path
import plistlib
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from phone_results_native_check import check_result_storage


def test_scan_rejects_plaintext_in_the_phone_result_cache(tmp_path):
    phone = tmp_path/'phone'
    phone.mkdir()
    sibling = tmp_path/'phone.results'
    sibling.mkdir()
    receipt = dict(warehouse_id='warehouse', device_id='phone', pairing_epoch='epoch',
                   commit_id='commit', envelope_id='envelope', envelope_sha256='hash')
    anchor = {'binding': dict(commitID='commit', envelopeID='envelope', envelopeSHA256='hash')}
    ciphertext = b'opaque-envelope'
    state = {'anchors':[anchor], 'cache':{'anchor':anchor, 'bytes':ciphertext}}
    cache_file = sibling/'warehouse.phone.epoch.plist'
    cache_file.write_bytes(plistlib.dumps(state, fmt=plistlib.FMT_BINARY))
    markers = (b'sleep_centi_hours',)
    check_result_storage(tmp_path, phone, receipt, ciphertext, markers)

    state['cache']['plaintext'] = {'sleep_centi_hours':100}
    cache_file.write_bytes(plistlib.dumps(state, fmt=plistlib.FMT_BINARY))
    with pytest.raises(RuntimeError, match='plaintext or credential sentinel'):
        check_result_storage(tmp_path, phone, receipt, ciphertext, markers)
