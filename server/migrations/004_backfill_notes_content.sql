-- Backfill `content` from `body` for notes created before or during 003_notes_content.sql.
UPDATE notes SET content = body WHERE content IS NULL;
