-- Attachment allowance per account (spec/attachments.md, "Quota").
-- NULL = the server's max_account_file_bytes.
ALTER TABLE accounts ADD COLUMN max_file_bytes INTEGER;

-- Covers the quota's sum, which is taken fresh on every check, over
-- every row: tombstoned ones count too, being stored until purged.
CREATE INDEX doc_files_bytes_idx ON doc_files (doc_id, bytes);
