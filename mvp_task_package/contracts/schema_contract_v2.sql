-- P4 migration contract from schema_contract_v1.
-- Apply each statement only when the target column is absent.
ALTER TABLE insights ADD COLUMN model_profile TEXT NOT NULL DEFAULT 'unknown';
ALTER TABLE insights ADD COLUMN query_scope_json TEXT NOT NULL DEFAULT '{}';
ALTER TABLE insights ADD COLUMN used_summary_version TEXT NOT NULL DEFAULT 'unknown';
ALTER TABLE insights ADD COLUMN data_quality_json TEXT NOT NULL DEFAULT '{}';
