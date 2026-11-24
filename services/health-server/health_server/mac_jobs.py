"""Durable local worker tasks. Only the owner reads facts and writes SQLCipher."""
import hashlib
import json
import uuid

from .database import utc_now_iso
from .mac_store import MacConflict,audit
from .relay_crypto import canonical,valid_uuid
from .summary import SummaryRepository,SUMMARY_VERSION


def deterministic_result(context,*,personal=False):
    return {'protocol':'oha-local-analysis-v1','context_sha256':hashlib.sha256(canonical(context)).hexdigest(),
            'processed_days':len(context['daily_metrics']),'message':('个人' if personal else '合成')+'聚合数据处理完成；不提供诊断或治疗建议。'}


class MacJobs:
    def __init__(self,warehouse):self.warehouse=warehouse

    def claim(self,token):
        w=self.warehouse
        with w.transaction() as db:
            w.authorize_worker(db,token)
            now=int(w.clock())
            db.execute("UPDATE rm3_jobs SET state='queued',lease_id=NULL,lease_until=NULL WHERE state='leased' AND lease_until<=?",(now,))
            if db.execute("SELECT 1 FROM rm3_jobs WHERE state='leased'").fetchone():return None
            row=db.execute("SELECT id,dates FROM rm3_jobs WHERE state='queued' AND available_at<=? ORDER BY available_at,id LIMIT 1",(now,)).fetchone()
            if not row:return None
            if w.config.results_enabled:
                w.require_result_source(db,w.config.pairings[0].device_id)
            dates=json.loads(row[1]);daily=[]
            summaries=SummaryRepository(w.db_path,w.config.root/'unused-inbox')
            generated=utc_now_iso()
            for date in dates:
                metrics=summaries._daily_metrics(db,date)
                summary={'date':date,'metrics':metrics,'recent_workouts':summaries._daily_workouts(db,date)}
                quality=summaries._data_quality(metrics)
                db.execute('INSERT INTO health_daily_summary(local_date,summary_json,source_window_json,data_quality_json,generated_at,version) VALUES (?,?,?,?,?,?) '
                    'ON CONFLICT(local_date) DO UPDATE SET summary_json=excluded.summary_json,source_window_json=excluded.source_window_json,data_quality_json=excluded.data_quality_json,generated_at=excluded.generated_at,version=excluded.version',
                    (date,json.dumps(summary),json.dumps({'local_date':date}),json.dumps(quality),generated,SUMMARY_VERSION))
                daily.append({'date':date,'metrics':metrics})
            context={'protocol':'oha-local-context-v1','allowed_scope':'summary','daily_metrics':daily[-7:]}
            lease=str(uuid.uuid4())
            db.execute("UPDATE rm3_jobs SET state='leased',attempts=attempts+1,lease_id=?,lease_until=?,context=? WHERE id=?",(lease,now+120,canonical(context),row[0]))
            audit(db,'worker.task.claim',now,personal=not w.config.synthetic_only)
            return {'job_id':row[0],'lease_id':lease,'lease_until':now+120,'context':context}

    def complete(self,job_id,lease_id,result,token):
        valid_uuid(job_id);valid_uuid(lease_id)
        w=self.warehouse
        with w.transaction() as db:
            w.authorize_worker(db,token)
            row=db.execute('SELECT state,lease_id,lease_until,context,result FROM rm3_jobs WHERE id=?',(job_id,)).fetchone()
            if not row or row[1]!=lease_id:raise MacConflict()
            expected=deterministic_result(json.loads(row[3]),personal=not w.config.synthetic_only)
            if canonical(result)!=canonical(expected):raise MacConflict()
            if row[0]=='done':return
            now = int(w.clock())
            if row[0]!='leased' or row[2]<=now:raise MacConflict()
            db.execute("UPDATE rm3_jobs SET state='done',result=? WHERE id=?",(canonical(result),job_id))
            if w.config.results_enabled:
                db.execute('INSERT INTO rm3_result_completions VALUES (?,?)',(job_id,now))
            audit(db,'worker.task.complete',now,personal=not w.config.synthetic_only)

    def release(self,job_id,lease_id,token):
        valid_uuid(job_id);valid_uuid(lease_id)
        w=self.warehouse
        with w.transaction() as db:
            w.authorize_worker(db,token)
            row=db.execute('SELECT state,lease_id,lease_until,attempts FROM rm3_jobs WHERE id=?',(job_id,)).fetchone()
            now=int(w.clock())
            if not row or row[0]!='leased' or row[1]!=lease_id or row[2]<=now:raise MacConflict()
            db.execute("UPDATE rm3_jobs SET state='queued',lease_id=NULL,lease_until=NULL,available_at=? WHERE id=?",(now+min(300,2**min(row[3],9)),job_id))
            audit(db,'worker.task.release',now,personal=not w.config.synthetic_only)
