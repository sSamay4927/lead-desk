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
