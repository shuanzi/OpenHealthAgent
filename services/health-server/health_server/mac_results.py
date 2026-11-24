"""Publish a completed job's fixed snapshot from the local encrypted warehouse."""
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation
import json

from .mac_config import MacConfigError
from .mac_jobs import deterministic_result
from .mac_keys import KeyUnavailable
from .mac_relay import RelayClient, RelayUnavailable
from .mac_store import MacConflict, audit, driver
from .relay_crypto import RESULT_TTL, ProtocolError, canonical, seal_result


def _hundredths(metrics, name):
    if name not in metrics:
        return None
    value = metrics[name]
    if type(value) not in (int, float):
        raise MacConflict()
    try:
        scaled = Decimal(str(value)) * 100
        if not scaled.is_finite() or not 0 <= scaled <= 9_007_199_254_740_991 or scaled != scaled.to_integral_value():
            raise MacConflict()
        return int(scaled)
    except InvalidOperation:
        raise MacConflict() from None


@dataclass(frozen=True)
class _Delivery:
    commit_id: str
    envelope_id: str
    expires_at: int
    ciphertext: bytes


class MacResultPublisher:
    def __init__(self, warehouse, client=None):
        self.warehouse = warehouse
        cfg = warehouse.config
        if not cfg.results_enabled:
            raise MacConfigError('result publisher requires its explicit profile')
        self.client = client or RelayClient(
            cfg.relay_origin, cfg.consumer_principal_id, cfg.key_ids['consumer'],
            lambda: warehouse.credential('consumer'),
        )
        self.failures = 0

    def _prepare(self):
        w = self.warehouse
        with w.transaction() as db:
            now = int(w.clock())
            db.execute('UPDATE rm3_result_deliveries SET ciphertext=NULL '
                       'WHERE ciphertext IS NOT NULL AND expires_at<=?', (now,))
            row = db.execute("""
                SELECT d.commit_id,d.envelope_id,d.receipt_expires_at,d.expires_at,d.ciphertext,
                       r.device_id,r.epoch,r.receipt,r.envelope_hash,b.batch_id,
                       j.context,j.result,c.completed_at
                FROM rm3_result_deliveries d
                JOIN rm3_receipts r ON r.envelope_id=d.envelope_id AND r.commit_id=d.commit_id
                JOIN rm3_batches b ON b.commit_id=d.commit_id AND b.device_id=r.device_id
                JOIN rm3_pairings p ON p.device_id=r.device_id AND p.epoch=r.epoch
                JOIN rm3_jobs j ON j.commit_id=d.commit_id
                JOIN rm3_result_completions c ON c.job_id=j.id
                WHERE d.published=0 AND d.receipt_expires_at>? AND p.revoked=0
                    AND r.posted=1 AND r.receipt IS NOT NULL AND j.state='done'
                    AND (d.expires_at IS NULL OR (d.expires_at>? AND d.ciphertext IS NOT NULL))
                ORDER BY c.completed_at,d.commit_id LIMIT 1
            """, (now, now)).fetchone()
            if row is None:
                return None
            (commit_id, eid, receipt_expires, expires, ciphertext, device, epoch,
             raw_receipt, envelope_hash, batch_id, context, result, completed_at) = row
            pairing = w.pairing(db, device, epoch)

            w.require_result_source(db,device)
            if ciphertext is not None:
                return _Delivery(commit_id, eid, expires, ciphertext)
            if db.execute('SELECT count(*) FROM rm3_result_deliveries WHERE ciphertext IS NOT NULL').fetchone()[0] >= 256:
                return None

            context = json.loads(context)
            receipt = json.loads(raw_receipt)
            if (result != canonical(deterministic_result(context,personal=not w.config.synthetic_only))
                    or receipt.get('commit_id') != commit_id or receipt.get('envelope_id') != eid
                    or receipt.get('batch_id') != batch_id or receipt.get('envelope_sha256') != envelope_hash):
                raise MacConflict()
            daily = [
                {'date': day['date'], 'steps_x100': _hundredths(day['metrics'], 'steps'),
                 'sleep_centi_hours': _hundredths(day['metrics'], 'sleep_duration_h')}
                for day in context['daily_metrics']
            ]
            # The relay's HMAC window permits up to five minutes of clock skew.
            # Leave that margin so an otherwise valid publish fits its TTL ceiling.
            expires = min(now + RESULT_TTL - 300, receipt_expires)
            ciphertext = seal_result(
                receipt, completed_at, daily, pairing,
                lambda payload: w.keys.sign_result(pairing.result_signing_key_id, payload),
                expires_at=expires,
            )
            db.execute('UPDATE rm3_result_deliveries SET expires_at=?,ciphertext=? WHERE commit_id=?',
                       (expires, ciphertext, commit_id))
            return _Delivery(commit_id, eid, expires, ciphertext)

    def cycle(self):
        w = self.warehouse
        try:
            delivery = self._prepare()
            if delivery is None or delivery.expires_at <= int(w.clock()):
                self.failures = 0
                return 5
            reply = self.client.request('POST', '/relay/v1/envelopes/' + delivery.envelope_id + '/result',
                                        delivery.ciphertext)
            if reply is not None:
                raise RelayUnavailable()
            with w.transaction() as db:
                db.execute('UPDATE rm3_result_deliveries SET published=1 WHERE commit_id=?',
                           (delivery.commit_id,))
                audit(db, 'relay.result.publish', int(w.clock()), commit_id=delivery.commit_id,personal=not w.config.synthetic_only)
            self.failures = 0
            return 0
        except (KeyUnavailable, MacConflict, MacConfigError, RelayUnavailable, ProtocolError,
                OSError, driver().Error, ValueError, TypeError, KeyError):
            self.failures = min(self.failures + 1, 8)
            return min(300, 2 ** self.failures)
