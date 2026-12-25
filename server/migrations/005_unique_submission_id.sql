-- Prevent duplicate leads when the same enquiry submission is retried.
CREATE UNIQUE INDEX idx_leads_submission_id ON leads(submission_id);
