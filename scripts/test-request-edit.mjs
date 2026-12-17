// 0023: the person who submitted a request edits it until it is approved; then it is locked. Also the plain overspend
// wording. Runs on its own: node scripts/test-request-edit.mjs   (exits 1 when a check fails). Sample people and amounts only.
import { openDb } from './pg-stub.mjs';

const db = await openDb();

const TREAS = '00000000-0000-0000-0000-0000000000b1';
const BOARD = '00000000-0000-0000-0000-0000000000b2';
const BOOKS = '00000000-0000-0000-0000-0000000000b3';
const COACH = '00000000-0000-0000-0000-0000000000c1';
const MATE = '00000000-0000-0000-0000-0000000000c3';
const OTHER = '00000000-0000-0000-0000-0000000000c2';

let failed = 0;
let passed = 0;
const ok = (cond, label) => { console.log((cond ? 'PASS ' : 'FAIL ') + label); if (cond) passed++; else failed++; };
async function as(claims, sql, params = []) {
  return db.transaction(async (tx) => {
    await tx.query(`select set_config('request.jwt.claims', $1, true)`, [JSON.stringify(claims)]);
    await tx.exec(`set local role ${claims.role ?? 'authenticated'}`);
    return tx.query(sql, params);
  });
}
async function fails(claims, sql, params, match, label) {
  try { await as(claims, sql, params); ok(false, label + ' (no error)'); }
  catch (e) { ok(match.test(e.message), label + ' -> ' + e.message); }
}
const signed = (sub, email) => ({ sub, email, aal: 'aal2', role: 'authenticated' });
const one = async (claims, sql, params = []) => Object.values((await as(claims, sql, params)).rows[0])[0];
const q = async (sql, params = []) => (await db.query(sql, params)).rows;
const req = async (rid) => (await q(`select * from public.team_requests where id = $1`, [rid]))[0];

await db.exec(`
  insert into public.team_invites (team_id, email, name, role) values ('T-9255', 'coach@example.org', 'Sample Coach', 'Coach');
  insert into public.team_invites (team_id, email, name, role) values ('T-9255', 'mate@example.org', 'Sample Mate', 'Treasurer');
  insert into public.team_invites (team_id, email, name, role) select id, 'other@example.org', 'Sample Other', 'Coach' from public.teams where id <> 'T-9255' order by id limit 1;
  insert into auth.users (id, email, invited_at) values
    ('${TREAS}', 'treasurer@example.org', now()), ('${BOARD}', 'board@example.org', now()), ('${BOOKS}', 'books@example.org', now()),
    ('${COACH}', 'coach@example.org', now()), ('${MATE}', 'mate@example.org', now()), ('${OTHER}', 'other@example.org', now());
  update public.portal_access set role = 'treasurer', name = 'Sample Treasurer' where user_id = '${TREAS}';
  update public.portal_access set role = 'board', name = 'Sample Director' where user_id = '${BOARD}';
  update public.portal_access set role = 'bookkeeper', name = 'Sample Bookkeeper' where user_id = '${BOOKS}';
  update public.settings set general_fund_id = 'F-GEN', receipt_days = 100000, approval_threshold = 500, approvals_under = 1, approvals_over = 2;
  select set_config('gpric.via', 'admin', false);
  update public.team_requests set status = 'Closed' where status = 'Receipts Due';
  select set_config('gpric.via', '', false);
`);
const T = signed(TREAS, 'treasurer@example.org');
const B = signed(BOARD, 'board@example.org');
const K = signed(BOOKS, 'books@example.org');
const C = signed(COACH, 'coach@example.org');
const M = signed(MATE, 'mate@example.org');
const X = signed(OTHER, 'other@example.org');

const pre = (amount, purpose = 'Field tiles') => JSON.stringify({ type: 'Pre-Approval', purpose, category: 'Parts', amount, pay_to: 'Vendor', certified: true });
const edit = (id, x) => JSON.stringify({ id, purpose: 'Field tiles', category: 'Parts', pay_to: 'Vendor', ...x });
const extra = async (claims, rid) => (await one(claims, `select public.team_portal()`)).requests.find((r) => r.id === rid);

// ---------------------------------------------------------------- who may edit, before approval
const r1 = await one(C, `select public.submit_team_request($1)`, [pre(100)]);
ok((await one(C, `select public.request_can_edit($1)`, [r1])) === true, 'the coach who submitted it may edit');
ok((await extra(C, r1)).can_edit === true, 'the Team Portal shows Edit to the submitter');
ok((await extra(M, r1)).can_edit === false && (await extra(M, r1)).zelle_contact == null, 'a teammate does not see Edit or the Zelle');
ok((await one(M, `select public.request_can_edit($1)`, [r1])) === false, 'a teammate may not edit');
ok((await one(T, `select public.request_can_edit($1)`, [r1])) === false, 'the Treasurer may not edit a team’s request');
await as(C, `select public.team_request_edit($1)`, [edit(r1, { amount: 120, purpose: 'Field tiles and mats', needed_by: '2026-12-31' })]);
const e1 = await req(r1);
ok(Number(e1.amount) === 120 && e1.purpose === 'Field tiles and mats' && e1.needed_by != null, 'the submitter changes the amount, purpose and date');
ok((await q(`select 1 from public.change_log where tbl = 'team_requests' and record_id = $1 and action = 'Changed'`, [r1])).length > 0, 'the edit is in History');
await fails(M, `select public.team_request_edit($1)`, [edit(r1, { amount: 130 })], /Only the person who submitted/, 'a teammate is refused');
await fails(X, `select public.team_request_edit($1)`, [edit(r1, { amount: 130 })], /Request not found/, 'another team is refused');
await fails(T, `select public.request_save($1)`, [JSON.stringify({ id: r1, team_id: 'T-9255', type: 'Pre-Approval', purpose: 'x', amount: 130 })], /Only the person who submitted/, 'the Treasurer cannot edit it from the board side');
await fails({ role: 'postgres' }, `update public.team_requests set amount = 1 where id = '${r1}'`, [], /Only the person who submitted/, 'a raw write with no login is refused too');
await fails(C, `select public.team_request_edit($1)`, [edit(r1, { amount: 0 })], /more than zero/, 'an edit still needs an amount');

// ---------------------------------------------------------------- partial approval (two needed over $500)
const r2 = await one(C, `select public.submit_team_request($1)`, [pre(600, 'Robot kit')]);
await as(T, `select public.approve_request($1)`, [r2]);
ok((await req(r2)).status === 'Submitted', 'one of two approvals: still Submitted');
await fails(C, `select public.team_request_edit($1)`, [edit(r2, { amount: 650, purpose: 'Robot kit' })], /already has a board approval, so its amount cannot change/, 'after a first approval the amount is fixed');
await as(C, `select public.team_request_edit($1)`, [edit(r2, { amount: 600, purpose: 'Robot kit, field set' })]);
ok((await req(r2)).purpose === 'Robot kit, field set', 'after a first approval the wording can still change (open question)');
await as(B, `select public.approve_request($1)`, [r2]);
ok((await req(r2)).status === 'Approved', 'second approval: Approved');

// ---------------------------------------------------------------- locked once approved
ok((await one(C, `select public.request_can_edit($1)`, [r2])) === false && (await extra(C, r2)).can_edit === false, 'approved: no Edit');
await fails(C, `select public.team_request_edit($1)`, [edit(r2, { amount: 600, purpose: 'x' })], /locked once approved/, 'approved: the submitter is refused');
await fails({ role: 'postgres' }, `update public.team_requests set purpose = 'x' where id = '${r2}'`, [], /locked once approved/, 'approved: a raw write is refused');
await db.exec(`select set_config('gpric.via', 'admin', false); update public.team_requests set notes = 'admin fix' where id = '${r2}'; select set_config('gpric.via', '', false);`);
ok((await req(r2)).notes === 'admin fix', 'an admin fix (via admin) still goes through');

// ---------------------------------------------------------------- a board entry on someone else's behalf
const rb = await one(B, `select public.request_save($1)`, [JSON.stringify({ team_id: 'T-9255', type: 'Pre-Approval', purpose: 'Entered by the board', amount: 40, requestor_name: 'Sample Coach', requestor_email: 'coach@example.org' })]);
ok((await req(rb)).submitted_by_user == null, 'entered for the coach: no submitting login on the row');
ok((await one(B, `select public.request_can_edit($1)`, [rb])) === true, 'the board member who entered it may edit it');
ok((await one(T, `select public.request_can_edit($1)`, [rb])) === false, 'another board member may not');
await as(B, `select public.request_save($1)`, [JSON.stringify({ id: rb, team_id: 'T-9255', type: 'Pre-Approval', purpose: 'Entered by the board, fixed', amount: 45, requestor_name: 'Sample Coach', requestor_email: 'coach@example.org' })]);
ok(Number((await req(rb)).amount) === 45, 'the board filer edits it');
await fails(T, `select public.request_save($1)`, [JSON.stringify({ id: rb, team_id: 'T-9255', type: 'Pre-Approval', purpose: 'x', amount: 45 })], /Only the person who submitted/, 'the Treasurer cannot');

// ---------------------------------------------------------------- an edited amount meets the same money rules
const fund = (await q(`select fund_id from public.teams where id = 'T-9255'`))[0].fund_id;
const bal = Number(await one(T, `select public.fund_balance($1)`, [fund]));
const r3 = await one(C, `select public.submit_team_request($1)`, [pre(10, 'Small')]);
await as(C, `select public.team_request_edit($1)`, [edit(r3, { amount: Math.round(bal + 100), purpose: 'Small, now big' })]);
await db.exec(`update public.settings set approvals_over = 1`);
const ap = await one(T, `select public.approve_request($1)`, [r3]);
ok((ap.warnings || []).some((w) => /overspend/.test(w)), 'approval warns on the edited amount');
await fails(K, `select public.mark_request_paid($1, '2026-10-16', 'Check', '1')`, [r3],
  /has \$[\d,.]+, which is \$[\d,.]+ short for this request\. To pay it, the Treasurer can approve it anyway with a reason, or money can be added to the fund first\.$/,
  'payment of the edited amount is blocked, in the plain wording');
await fails(K, `select public.mark_request_paid($1, '2026-10-16', 'Check', '1', 'ok')`, [r3], /short for this request/, 'the bookkeeper still cannot override');
await as(T, `select public.mark_request_paid($1, '2026-10-16', 'Check', '1', 'Board said yes')`, [r3]);
const ov = (await q(`select rule from public.money_overrides where record_id = $1`, [r3]))[0];
ok(!!ov && /would overspend it by/.test(ov.rule), 'the override record keeps its old rule text');

console.log(failed ? `${failed} check(s) failed, ${passed} passed` : `All ${passed} checks passed`);
process.exit(failed ? 1 : 0);
