-- 0023, two changes Josh approved on 2026-12-17.
--
-- 1. Overspend wording. When a fund is short, the block now says so plainly and says what to do:
--      "GPRIC General has $1,327.39, which is $3,172.61 short for this request. To pay it, the Treasurer can approve it
--       anyway with a reason, or money can be added to the fund first."
--    Wording only: spend_check blocks, overrides and records exactly as before (same rules, same error codes, and the
--    rule text written to money_overrides is unchanged).
--
-- 2. Edit after submit. Josh: "whoever submitted it can edit it until the treasurer approves. Once it's approved,
--    it's locked." A request can be changed only by the person who filed it, and only while its status is Draft,
--    Submitted or Board Vote (not yet Approved). After that it is locked; any change means a new request.
--      * The filer is team_requests.submitted_by_user, or, for a request the board entered on someone else's behalf
--        (submitted_by_user empty), the login that added it according to the action log.
--      * request_edit_lock (trigger) refuses any change to what a request asks for once it is past Board Vote, and any
--        such change by someone other than the filer. Only the money machinery's own paths are exempt (receipts
--        resync, admin, roll back, clear sample), as in the other request guards.
--      * request_save (board) now edits only the filer's own request, only before approval.
--      * team_request_edit (new) lets a team user edit their own request before approval.
--      * request_can_edit (new) tells either screen whether to show Edit; team_request_extra passes it to teams.
--    An edited amount goes through the same money rules as before: approve_request warns and mark_request_paid /
--    direct_expense_review block on the request's amount at that moment. The existing rule stays: once a request has
--    any approval its amount cannot change.

-- 1 -------------------------------------------------------------------------------------------------------------
create or replace function public.spend_check(p_fund_id text, p_amount numeric, p_team_id text, p_category text,
                                              p_override text, p_action text, p_record text, p_balance_rule boolean default true)
returns void language plpgsql security definer set search_path = '' as $$
declare
  f public.funds%rowtype;
  v_bal numeric;
  v_rules text[] := '{}';   -- written to money_overrides, unchanged
  v_said text[] := '{}';    -- what the person is told
  v_short boolean := false;
  v_msg text;
  r text;
begin
  select * into f from public.funds where id = p_fund_id;
  if f.id is null then raise exception 'Fund not found'; end if;
  if f.archived_at is not null then raise exception '% is archived; it cannot be spent from', f.name; end if;
  if p_balance_rule then
    v_bal := public.fund_balance(f.id);
    if p_amount > v_bal then
      v_short := true;
      v_rules := v_rules || format('%s has $%s; this would overspend it by $%s', f.name, to_char(v_bal, 'FM999,999,990.00'), to_char(p_amount - v_bal, 'FM999,999,990.00'));
      v_said := v_said || format('%s has $%s, which is $%s short for %s', f.name, to_char(v_bal, 'FM999,999,990.00'),
                                 to_char(p_amount - v_bal, 'FM999,999,990.00'),
                                 case p_action when 'fund_transfer' then 'this transfer' when 'ledger_add' then 'this entry' else 'this request' end);
    end if;
  end if;
  if f.restricted then
    if f.team_id is not null then
      if p_team_id is distinct from f.team_id then
        v_rules := v_rules || format('%s is restricted to its own team', f.name);
        v_said := v_said || format('%s is restricted to its own team', f.name);
      end if;
    else
      v_rules := v_rules || format('%s is restricted money (%s)', f.name, coalesce(f.purpose, 'see the gift terms'));
      v_said := v_said || format('%s is restricted money (%s)', f.name, coalesce(f.purpose, 'see the gift terms'));
    end if;
  end if;
  if array_length(v_rules, 1) is null then return; end if;
  if v_short then
    v_msg := array_to_string(v_said, '; ') || '. '
             || case p_action when 'fund_transfer' then 'To make it' when 'ledger_add' then 'To record it' else 'To pay it' end
             || ', the Treasurer can approve it anyway with a reason, or money can be added to the fund first.';
  end if;
  if nullif(trim(coalesce(p_override, '')), '') is null then
    if v_short then raise exception '%', v_msg using errcode = 'P0001'; end if;
    raise exception 'Blocked: %. Only the Treasurer can override, with a reason.', array_to_string(v_rules, '; ') using errcode = 'P0001';
  end if;
  if not public.is_treasurer() then
    if v_short then raise exception '%', v_msg using errcode = '42501'; end if;
    raise exception 'Blocked: %. Only the Treasurer can override.', array_to_string(v_rules, '; ') using errcode = '42501';
  end if;
  foreach r in array v_rules loop
    insert into public.money_overrides (user_id, by_name, action, record_id, fund_id, amount, rule, reason)
    values (auth.uid(), public.my_name(), p_action, p_record, p_fund_id, p_amount, r, trim(p_override));
  end loop;
end;
$$;

-- 2 -------------------------------------------------------------------------------------------------------------
-- Who filed a request: its submitting login, or for a board entry made on someone else's behalf, the login that added it.
create or replace function public.request_filed_by(p_request_id text, p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((
    select p_user is not null and (
             r.submitted_by_user = p_user
             or (r.submitted_by_user is null and exists (
                   select 1 from public.change_log c
                    where c.tbl = 'team_requests' and c.record_id = r.id and c.action = 'Added' and c.user_id = p_user)))
      from public.team_requests r where r.id = p_request_id), false);
$$;
revoke all on function public.request_filed_by(text, uuid) from public, anon, authenticated;

-- Whether the caller may edit this request now: they filed it, it is a team request (not a direct expense), not archived,
-- and not yet approved (Draft, Submitted or Board Vote). A team user also has to be signed in to that request's team.
create or replace function public.request_can_edit(p_request_id text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce((
    select r.archived_at is null and r.type <> 'Direct Expense' and r.status in ('Draft','Submitted','Board Vote')
           and public.request_filed_by(r.id, auth.uid())
           and (public.my_role() in ('treasurer','board','bookkeeper') or public.my_team() = r.team_id)
      from public.team_requests r where r.id = p_request_id), false);
$$;
revoke all on function public.request_can_edit(text) from public, anon;
grant execute on function public.request_can_edit(text) to authenticated;

-- The lock itself, under every write path: what a request asks for is fixed once it is approved, and before that only
-- its filer changes it.
create or replace function public.request_edit_lock()
returns trigger language plpgsql set search_path = '' as $$
begin
  if coalesce(current_setting('gpric.via', true), '') in ('receipts','admin','rollback','clear_sample') then return new; end if;
  if (new.team_id, new.type, new.purpose, new.category, new.amount, new.pay_to, new.needed_by, new.vendor, new.purchase_date,
      new.zelle_contact, new.team_ledger_ref, new.notes, new.interested_member_id, new.requestor_name, new.requestor_email,
      new.requestor_member_id, new.submitted_by_user, new.submitted, new.charge_fund_id)
     is not distinct from
     (old.team_id, old.type, old.purpose, old.category, old.amount, old.pay_to, old.needed_by, old.vendor, old.purchase_date,
      old.zelle_contact, old.team_ledger_ref, old.notes, old.interested_member_id, old.requestor_name, old.requestor_email,
      old.requestor_member_id, old.submitted_by_user, old.submitted, old.charge_fund_id) then
    return new;
  end if;
  if old.archived_at is not null or old.status not in ('Draft','Submitted','Board Vote') then
    raise exception 'Request % is locked once approved. Any change needs a new request.', old.id using errcode = '42501';
  end if;
  if not public.request_filed_by(old.id, auth.uid()) then
    raise exception 'Only the person who submitted request % can edit it', old.id using errcode = '42501';
  end if;
  return new;
end;
$$;
revoke all on function public.request_edit_lock() from public, anon, authenticated;
create trigger team_requests_edit_lock before update on public.team_requests
  for each row execute function public.request_edit_lock();

-- Board edit: the filer's own request, before approval. (The insert path is unchanged.)
create or replace function public.request_save(p jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  r public.team_requests%rowtype;
  v_id text := nullif(p ->> 'id', '');
  v_amount numeric := round(nullif(p ->> 'amount', '')::numeric, 2);
  v_email text := lower(nullif(trim(p ->> 'requestor_email'), ''));
  v_mine boolean := v_email is null or v_email = lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  perform public.require_role(array['treasurer','board','bookkeeper'], 'Saving a request');
  perform public.via('request');
  if v_amount is null or v_amount <= 0 then raise exception 'Amount must be more than zero'; end if;
  if nullif(p ->> 'team_id', '') is null then raise exception 'Pick a team'; end if;
  if nullif(trim(p ->> 'purpose'), '') is null then raise exception 'Say what it is for'; end if;
  if v_id is null then
    insert into public.team_requests (team_id, type, purpose, category, amount, pay_to, needed_by, vendor, purchase_date, notes,
                                      interested_member_id, submitted, status, submitted_by_user, requestor_name, requestor_email,
                                      requestor_member_id, created_by, zelle_contact, receipt_path, receipt_name)
    values (p ->> 'team_id', coalesce(nullif(p ->> 'type', ''), 'Pre-Approval'), trim(p ->> 'purpose'), nullif(p ->> 'category', ''),
            v_amount, nullif(p ->> 'pay_to', ''), nullif(p ->> 'needed_by', '')::date, nullif(trim(p ->> 'vendor'), ''),
            nullif(p ->> 'purchase_date', '')::date, nullif(trim(p ->> 'notes'), ''), nullif(p ->> 'interested_member_id', ''),
            coalesce(nullif(p ->> 'submitted', '')::date, current_date), 'Submitted',
            case when v_mine then auth.uid() end,
            case when v_mine then coalesce(nullif(trim(p ->> 'requestor_name'), ''), public.my_name()) else nullif(trim(p ->> 'requestor_name'), '') end,
            coalesce(v_email, auth.jwt() ->> 'email'),
            case when v_mine then public.my_member_id() end, public.my_name(),
            nullif(trim(p ->> 'zelle_contact'), ''), nullif(p ->> 'receipt_path', ''), nullif(p ->> 'receipt_name', ''))
    returning id into v_id;
    return v_id;
  end if;
  select * into r from public.team_requests where id = v_id for update;
  if r.id is null or r.archived_at is not null then raise exception 'Request not found'; end if;
  if r.status not in ('Draft','Submitted','Board Vote') then
    raise exception 'Request % is locked once approved. Any change needs a new request.', r.id using errcode = '42501';
  end if;
  if not public.request_filed_by(r.id, auth.uid()) then
    raise exception 'Only the person who submitted request % can edit it', r.id using errcode = '42501';
  end if;
  if v_amount <> r.amount and exists (select 1 from public.request_approvals a where a.request_id = r.id) then
    raise exception 'This request already has approvals; its amount cannot change. Decline it and enter a new one';
  end if;
  update public.team_requests set team_id = p ->> 'team_id', type = coalesce(nullif(p ->> 'type', ''), type), purpose = trim(p ->> 'purpose'),
         category = nullif(p ->> 'category', ''), amount = v_amount, pay_to = nullif(p ->> 'pay_to', ''),
         needed_by = nullif(p ->> 'needed_by', '')::date, vendor = nullif(trim(p ->> 'vendor'), ''),
         purchase_date = nullif(p ->> 'purchase_date', '')::date, notes = nullif(trim(p ->> 'notes'), ''),
         interested_member_id = case when p ? 'interested_member_id' then nullif(p ->> 'interested_member_id', '') else interested_member_id end,
         zelle_contact = case when p ? 'zelle_contact' then nullif(trim(p ->> 'zelle_contact'), '') else zelle_contact end,
         receipt_path = coalesce(nullif(p ->> 'receipt_path', ''), receipt_path),
         receipt_name = case when nullif(p ->> 'receipt_path', '') is not null then nullif(p ->> 'receipt_name', '') else receipt_name end,
         requestor_name = case when p ? 'requestor_name' then nullif(trim(p ->> 'requestor_name'), '') else requestor_name end,
         requestor_email = case when p ? 'requestor_email' then v_email else requestor_email end,
         submitted = coalesce(nullif(p ->> 'submitted', '')::date, submitted)
   where id = v_id;
  return v_id;
end;
$$;

-- Team edit: a team user changes their own request before approval. A reimbursement's total stays the sum of its
-- receipts (added or removed on the request); a saved profile Zelle still wins over a typed one, as on submit.
create or replace function public.team_request_edit(p jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_team text := public.my_team();
  r public.team_requests%rowtype;
  u public.team_users%rowtype;
  v_amount numeric := round(nullif(p ->> 'amount', '')::numeric, 2);
  v_pay_to text := nullif(trim(p ->> 'pay_to'), '');
  v_zelle text := nullif(trim(p ->> 'zelle_contact'), '');
begin
  if v_team is null then raise exception 'Team sign-in with two-step is required' using errcode = '42501'; end if;
  select * into r from public.team_requests where id = nullif(p ->> 'id', '') for update;
  if r.id is null or r.team_id is distinct from v_team or r.archived_at is not null or r.type = 'Direct Expense' then
    raise exception 'Request not found';
  end if;
  if r.status not in ('Draft','Submitted','Board Vote') then
    raise exception 'Request % is locked once approved. Any change needs a new request.', r.id using errcode = '42501';
  end if;
  if not public.request_filed_by(r.id, auth.uid()) then
    raise exception 'Only the person who submitted request % can edit it', r.id using errcode = '42501';
  end if;
  select * into u from public.team_users where user_id = auth.uid();
  perform public.via('request');
  if r.type = 'Pre-Approval' then
    if v_amount is null or v_amount <= 0 then raise exception 'Amount must be more than zero'; end if;
    if nullif(trim(p ->> 'purpose'), '') is null then raise exception 'Say what the money is for'; end if;
    if v_amount <> r.amount and exists (select 1 from public.request_approvals a where a.request_id = r.id) then
      raise exception 'This request already has a board approval, so its amount cannot change. Ask the board to cancel it and send a new one';
    end if;
    update public.team_requests
       set purpose = trim(p ->> 'purpose'), category = nullif(trim(p ->> 'category'), ''), amount = v_amount,
           needed_by = nullif(p ->> 'needed_by', '')::date, pay_to = v_pay_to,
           zelle_contact = case when v_pay_to = 'Me by Zelle' then coalesce(u.zelle_contact, v_zelle) end
     where id = r.id;
  else
    if coalesce(u.zelle_contact, v_zelle) is null then raise exception 'Add the Zelle contact to pay you'; end if;
    update public.team_requests
       set purpose = coalesce(nullif(trim(p ->> 'purpose'), ''), purpose), category = nullif(trim(p ->> 'category'), ''),
           zelle_contact = coalesce(u.zelle_contact, v_zelle), team_ledger_ref = nullif(trim(p ->> 'team_ledger_ref'), '')
     where id = r.id;
  end if;
  return r.id;
end;
$$;
revoke all on function public.team_request_edit(jsonb) from public, anon;
grant execute on function public.team_request_edit(jsonb) to authenticated;

-- The Team Portal learns whether Edit shows, and (only on the caller's own editable request) its Zelle and ledger line.
create or replace function public.team_request_extra(p_request_id text)
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'receipt_list', public.team_receipt_json(r.id),
    'receipt_path', r.receipt_path,
    'cancel_reason', r.cancel_reason, 'cancelled_at', r.cancelled_at, 'replaced_by_id', r.replaced_by_id, 'replaces_id', r.replaces_id,
    'refund', (select jsonb_build_object('amount', f.amount, 'date', f.date, 'reason', f.reason)
                 from public.request_refunds f where f.request_id = r.id and f.archived_at is null order by f.created_at desc limit 1),
    'reminder', (select jsonb_build_object('at', m.created_at, 'by', m.by_name, 'note', m.note)
                   from public.receipt_reminders m where m.request_id = r.id and m.archived_at is null order by m.created_at desc, m.id desc limit 1),
    'missing', public.receipt_missing(r.id),
    'can_edit', e.ok,
    'zelle_contact', case when e.ok then r.zelle_contact end,
    'team_ledger_ref', case when e.ok then r.team_ledger_ref end)
  from public.team_requests r cross join lateral (select public.request_can_edit(r.id) ok) e
  where r.id = p_request_id;
$$;
