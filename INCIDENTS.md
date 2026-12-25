# Incidents

## Late-night leads missing from the next morning's summary

**Location:** `server/lib/digest.js` (`digestWindow`)

`digestWindow` constructs the start of yesterday's IST window without a timezone offset:

```js
const start = new Date(`${ymd}T00:00:00`);
const end = new Date(`${ymd}T23:59:59.999+05:30`);
```

Because `start` has no timezone offset, JavaScript parses it in the process's local timezone. On AWS Lambda (which defaults to `UTC` even in `ap-south-1`), `start` becomes `00:00:00 UTC` (`05:30 IST`) instead of `00:00:00+05:30` (`18:30 UTC` the previous day), excluding leads received between `00:00` and `05:29:59 IST`.

### Failing Test Case

Run with `TZ=UTC` to simulate AWS Lambda's default timezone (e.g. in PowerShell: `$env:TZ='UTC'; node --test test/leads.test.js`):

```js
test('digest includes leads received between 00:00 and 05:30 IST', async () => {
  const t = await startTestServer({
    clock: () => new Date('2026-12-26T09:00:00+05:30'),
  });

  // 2026-12-25 01:00:00 IST (2026-12-24 19:30:00 UTC)
  t.db
    .prepare('INSERT INTO leads (name, email, message, created_at) VALUES (?, ?, ?, ?)')
    .run('Late Night Lead', 'late@mail.example', 'Sent at 1 AM IST', '2026-12-24T19:30:00.000Z');

  // 2026-12-25 10:00:00 IST (2026-12-25 04:30:00 UTC)
  t.db
    .prepare('INSERT INTO leads (name, email, message, created_at) VALUES (?, ?, ?, ?)')
    .run('Daytime Lead', 'day@mail.example', 'Sent at 10 AM IST', '2026-12-25T04:30:00.000Z');

  const res = await t.request('/api/internal/digest', { method: 'POST' });
  assert.equal(res.status, 200);
  assert.equal(res.body.date, '2026-12-25');
  assert.equal(res.body.count, 2); // Fails under TZ=UTC: returns 1 (misses Late Night Lead)

  await t.close();
});
```

## "Leads today" counter drops back to zero on the live site

**Location:** `server/app.js` (`GET /api/stats`, `POST /api/leads`)

Previously, `leadsToday` was stored in process-local memory (`let leadsToday = 0`). On AWS Lambda, multiple concurrent instances run independently and cold-start or shut down over time, so requests routed to a fresh or different instance returned `0` instead of the actual count in the database.

Calculating the count directly from the `leads` table for the current IST day (`istDayWindow(clock())`) keeps `GET /api/stats` consistent across all instances.

### Failing Test Case (Before Fix) / Passing Test Case (After Fix)

```js
test('stats count persists across separate app instances sharing a database', async () => {
  const clock = () => new Date();
  const db = openDb(':memory:');
  migrate(db);

  // Instance 1 receives a lead
  const app1 = createApp({ db, mailer: createMailer(db, { delayMs: 5 }), clock });
  const server1 = await new Promise((resolve) => {
    const s = app1.listen(0, () => resolve(s));
  });
  await fetch(`http://127.0.0.1:${server1.address().port}/api/leads`, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ name: 'Asha', email: 'asha@mail.example', message: 'Hello' }),
  });

  // Instance 2 (simulating a different/cold-started Lambda instance) serves /api/stats
  const app2 = createApp({ db, mailer: createMailer(db, { delayMs: 5 }), clock });
  const server2 = await new Promise((resolve) => {
    const s = app2.listen(0, () => resolve(s));
  });
  const res = await fetch(`http://127.0.0.1:${server2.address().port}/api/stats`);
  const body = await res.json();

  // Fails before fix (app2's in-memory leadsToday is 0); passes after fix (returns 1 from DB)
  assert.equal(res.status, 200);
  assert.equal(body.leadsToday, 1);

  await new Promise((r) => server1.close(r));
  await new Promise((r) => server2.close(r));
});
```

## Leads list takes several seconds to load with a few hundred leads

**Location:** `server/app.js` (`GET /api/leads`)

**Problem:** `GET /api/leads` had an N+1 query pattern: it fetched all matching `leads` in one query, then looped over every lead in JavaScript to run separate `SELECT name FROM users WHERE id = ?` and `SELECT COUNT(*) AS count FROM notes WHERE lead_id = ?` queries. With a few hundred leads and ~10 ms per query round trip in production, this issued hundreds of sequential queries per request.

### Before (Slow N+1 Query)

```js
app.get('/api/leads', requireUser, (req, res) => {
  const scope = leadScope(req.user);
  const leads = db
    .prepare(`SELECT * FROM leads WHERE ${scope.where} ORDER BY created_at DESC`)
    .all(...scope.params);

  const rows = leads.map((lead) => {
    const owner = lead.owner_id ? db.prepare('SELECT name FROM users WHERE id = ?').get(lead.owner_id) : null;
    const { count } = db.prepare('SELECT COUNT(*) AS count FROM notes WHERE lead_id = ?').get(lead.id);
    return { ...lead, owner_name: owner?.name ?? null, notes_count: count };
  });

  res.json(rows);
});
```

### After (Single `JOIN` Query)

```js
app.get('/api/leads', requireUser, (req, res) => {
  const scope = leadScope(req.user);
  const rows = db
    .prepare(
      `SELECT leads.*,
              users.name AS owner_name,
              COUNT(notes.id) AS notes_count
       FROM leads
       LEFT JOIN users ON users.id = leads.owner_id
       LEFT JOIN notes ON notes.lead_id = leads.id
       WHERE ${scope.where}
       GROUP BY leads.id
       ORDER BY leads.created_at DESC`,
    )
    .all(...scope.params);

  res.json(rows);
});
```

## Sales manager can see and access Accounts team leads

**Location:** `server/lib/access.js` (`leadScope`), `server/app.js` (`GET /api/leads/:id`, `POST /api/leads/:id/notes`)

**Problem:** `leadScope` grouped `manager` with `admin` and returned `1 = 1`, giving managers unrestricted access to leads across all teams. In addition, `GET /api/leads/:id` and `POST /api/leads/:id/notes` looked up leads by `id` without applying `leadScope(req.user)`, allowing direct access to out-of-scope leads by ID.

### Before

```js
// server/lib/access.js
export function leadScope(user) {
  if (user.role === 'admin' || user.role === 'manager') return { where: '1 = 1', params: [] };
  return {
    where: 'leads.team = ? AND (leads.owner_id = ? OR leads.owner_id IS NULL)',
    params: [user.team, user.id],
  };
}

// server/app.js
app.get('/api/leads/:id', requireUser, (req, res) => {
  const lead = db.prepare('SELECT * FROM leads WHERE id = ?').get(Number(req.params.id));
  ...
});

app.post('/api/leads/:id/notes', requireUser, (req, res) => {
  ...
  const lead = db.prepare('SELECT id FROM leads WHERE id = ?').get(Number(req.params.id));
  ...
});
```

### After

```js
// server/lib/access.js
export function leadScope(user) {
  if (user.role === 'admin') return { where: '1 = 1', params: [] };
  if (user.role === 'manager') return { where: 'leads.team = ?', params: [user.team] };
  return {
    where: 'leads.team = ? AND (leads.owner_id = ? OR leads.owner_id IS NULL)',
    params: [user.team, user.id],
  };
}

// server/app.js
function findScopedLead(user, id, columns = '*') {
  const scope = leadScope(user);
  return db
    .prepare(`SELECT ${columns} FROM leads WHERE leads.id = ? AND (${scope.where})`)
    .get(Number(id), ...scope.params);
}

app.get('/api/leads/:id', requireUser, (req, res) => {
  const lead = findScopedLead(req.user, req.params.id);
  ...
});

app.post('/api/leads/:id/notes', requireUser, (req, res) => {
  ...
  const lead = findScopedLead(req.user, req.params.id, 'id');
  ...
});
```

### Failing Test Case (Before Fix) / Passing Test Case (After Fix)

```js
test('sales manager cannot list, view, or add notes to accounts leads', async () => {
  const t = await startTestServer();
  addUser(t.db, { id: 2, role: 'manager', team: 'sales' });

  const salesLead = await t.request('/api/leads', {
    method: 'POST',
    body: { name: 'Sales Lead', email: 'sales@mail.example', message: 'Quote', team: 'sales' },
  });
  const accountsLead = await t.request('/api/leads', {
    method: 'POST',
    body: { name: 'Accounts Lead', email: 'acct@mail.example', message: 'Invoice', team: 'accounts' },
  });

  // List only includes sales leads (fails before fix: returns 2 leads)
  const listRes = await t.request('/api/leads', { userId: 2 });
  assert.equal(listRes.status, 200);
  assert.equal(listRes.body.length, 1);
  assert.equal(listRes.body[0].id, salesLead.body.id);

  // Direct detail lookup for accounts lead is denied (fails before fix: returns 200)
  const detailRes = await t.request(`/api/leads/${accountsLead.body.id}`, { userId: 2 });
  assert.equal(detailRes.status, 404);

  // Adding a note to accounts lead is denied (fails before fix: returns 201)
  const noteRes = await t.request(`/api/leads/${accountsLead.body.id}/notes`, {
    method: 'POST',
    userId: 2,
    body: { text: 'Should not be allowed' },
  });
  assert.equal(noteRes.status, 404);

  await t.close();
});
```

## Notes on every lead show up empty after migration 003

**Location:** `server/migrations/003_notes_content.sql`, `server/migrations/004_backfill_notes_content.sql`

**Problem:** `003_notes_content.sql` added a `content` column to `notes` and ran `UPDATE notes SET content = body WHERE content IS NOT NULL;`. Because a newly added column is `NULL` for all existing rows, `WHERE content IS NOT NULL` matched zero rows and left `content` as `NULL`. Since `GET /api/leads/:id` reads `notes.content AS text`, all existing notes appeared empty. Because `003_notes_content.sql` has already been applied in production and recorded in `schema_migrations`, it must not be edited; a new migration (`004_backfill_notes_content.sql`) is required.

### Before

```sql
-- server/migrations/003_notes_content.sql (already applied in production)
ALTER TABLE notes ADD COLUMN content TEXT;
UPDATE notes SET content = body WHERE content IS NOT NULL;
```

### After

```sql
-- server/migrations/004_backfill_notes_content.sql (new migration)
UPDATE notes SET content = body WHERE content IS NULL;
```

### Failing Test Case (Before Fix) / Passing Test Case (After Fix)

```js
test('existing notes retain their text after migrations run', async () => {
  const db = openDb(':memory:');
  // Simulate a database at migration 002 with an existing note
  db.exec('CREATE TABLE schema_migrations (name TEXT PRIMARY KEY, applied_at TEXT NOT NULL)');
  db.exec(readFileSync('server/migrations/001_init.sql', 'utf8'));
  db.exec(readFileSync('server/migrations/002_notes.sql', 'utf8'));
  db.prepare('INSERT INTO schema_migrations (name, applied_at) VALUES (?, ?)').run('001_init.sql', new Date().toISOString());
  db.prepare('INSERT INTO schema_migrations (name, applied_at) VALUES (?, ?)').run('002_notes.sql', new Date().toISOString());

  addUser(db, { id: 1, role: 'admin', team: 'sales' });
  const leadId = Number(
    db.prepare('INSERT INTO leads (name, email, message) VALUES (?, ?, ?)').run('Asha', 'a@mail.example', 'Hi').lastInsertRowid,
  );
  db.prepare('INSERT INTO notes (lead_id, author_id, body) VALUES (?, ?, ?)').run(leadId, 1, 'Called customer');

  // Apply remaining migrations (003, and 004 after the fix)
  migrate(db);

  const app = createApp({ db, mailer: createMailer(db, { delayMs: 5 }) });
  const server = await new Promise((resolve) => {
    const s = app.listen(0, () => resolve(s));
  });
  const res = await fetch(`http://127.0.0.1:${server.address().port}/api/leads/${leadId}`, {
    headers: { 'x-user-id': '1' },
  });
  const body = await res.json();

  // Fails before 004 (body.notes[0].text is null); passes after 004
  assert.equal(res.status, 200);
  assert.equal(body.notes[0].text, 'Called customer');

  await new Promise((r) => server.close(r));
});
```

## Duplicate leads and thank-you emails on retried form submissions

**Location:** `server/migrations/005_unique_submission_id.sql`, `server/app.js` (`POST /api/leads`), `web/src/EnquiryForm.jsx`

**Problem:** `leads.submission_id` had no `UNIQUE` constraint, and `POST /api/leads` called `await mailer.send(...)` before inserting into `leads` without checking for duplicate `submission_id` values. In addition, `EnquiryForm` did not disable the `Send` button while a submission was in flight. On slow connections, tapping `Send` twice sent two concurrent requests with the same `submission_id`, creating two leads and sending two thank-you emails.

### Before

```js
// server/app.js
await mailer.send({
  to: email,
  subject: 'Thanks for your enquiry',
  body: `Hi ${name.trim()}, thanks for getting in touch. Our ${leadTeam} team will reply shortly.`,
});

const result = db
  .prepare('INSERT INTO leads (name, email, phone, message, team, submission_id) VALUES (?, ?, ?, ?, ?, ?)')
  .run(name.trim(), email.trim(), phone ?? null, message.trim(), leadTeam, submission_id ?? null);

res.status(201).json({ id: Number(result.lastInsertRowid) });
```

### After

```sql
-- server/migrations/005_unique_submission_id.sql
CREATE UNIQUE INDEX idx_leads_submission_id ON leads(submission_id);
```

```js
// server/app.js
const result = db
  .prepare(
    `INSERT INTO leads (name, email, phone, message, team, submission_id)
     VALUES (?, ?, ?, ?, ?, ?)
     ON CONFLICT(submission_id) DO NOTHING`,
  )
  .run(name.trim(), email.trim(), phone ?? null, message.trim(), leadTeam, submission_id ?? null);

if (result.changes === 0) {
  const existing = db.prepare('SELECT id FROM leads WHERE submission_id = ?').get(submission_id);
  return res.status(200).json({ id: existing.id });
}

await mailer.send({
  to: email,
  subject: 'Thanks for your enquiry',
  body: `Hi ${name.trim()}, thanks for getting in touch. Our ${leadTeam} team will reply shortly.`,
});

res.status(201).json({ id: Number(result.lastInsertRowid) });
```

### Failing Test Case (Before Fix) / Passing Test Case (After Fix)

```js
test('concurrent enquiries with the same submission_id create one lead and one email', async () => {
  const t = await startTestServer();
  const payload = {
    name: 'Test Person',
    email: 'test@mail.example',
    message: 'Hello',
    submission_id: '11111111-1111-4111-8111-111111111111',
  };

  const [first, second] = await Promise.all([
    t.request('/api/leads', { method: 'POST', body: payload }),
    t.request('/api/leads', { method: 'POST', body: payload }),
  ]);

  // Fails before fix: 2 rows in leads, 2 rows in outbox, and different IDs
  assert.equal(first.body.id, second.body.id);
  assert.equal(t.db.prepare('SELECT COUNT(*) AS n FROM leads').get().n, 1);
  assert.equal(t.db.prepare('SELECT COUNT(*) AS n FROM outbox').get().n, 1);

  await t.close();
});
```
