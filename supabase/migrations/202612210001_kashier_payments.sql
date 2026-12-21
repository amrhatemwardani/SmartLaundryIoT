-- Migration 202612210001: Kashier payment gateway integration
-- Adds Kashier session/transaction tracking on payment_attempts, expands wallet_ledger
-- entry types for Kashier top-ups, adds atomic Kashier RPCs, and removes direct student
-- access to the legacy Paymob sandbox bypass RPC.

-- 1. Extend payment_attempts for Kashier (preserving existing Paymob columns for history)
alter table public.payment_attempts
  add column if not exists payment_provider text not null default 'kashier',
  add column if not exists kashier_session_id text,
  add column if not exists kashier_session_url text,
  add column if not exists kashier_order_id text,
  add column if not exists kashier_transaction_id text;

alter table public.payment_attempts
  drop constraint if exists payment_attempts_provider_check;
alter table public.payment_attempts
  add constraint payment_attempts_provider_check
  check (payment_provider in ('kashier', 'paymob'));

create unique index if not exists payment_attempts_kashier_session_id_unique
  on public.payment_attempts (kashier_session_id)
  where kashier_session_id is not null;

create unique index if not exists payment_attempts_kashier_transaction_id_unique
  on public.payment_attempts (kashier_transaction_id)
  where kashier_transaction_id is not null;

-- 2. Allow 'kashier_topup' in wallet_ledger while keeping historical 'paymob_topup'
alter table public.wallet_ledger
  drop constraint if exists wallet_ledger_entry_type_check;
alter table public.wallet_ledger
  add constraint wallet_ledger_entry_type_check
  check (entry_type in ('kashier_topup', 'paymob_topup', 'ticket_payment', 'refund', 'admin_credit', 'admin_debit'));

-- 3. Update begin_payment_attempt to default to Kashier and return reusable session URL
create or replace function public.begin_payment_attempt(
  p_user_id uuid,
  p_idempotency_key uuid,
  p_kind text,
  p_payment_method text,
  p_amount_cents integer default null,
  p_machine_key text default null,
  p_slot_start timestamptz default null
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_attempt public.payment_attempts%rowtype;
  v_slot public.laundry_slots%rowtype;
  v_amount integer;
  v_ticket_id uuid;
  v_reference text;
begin
  select * into v_attempt
    from public.payment_attempts
    where idempotency_key = p_idempotency_key;

  if found then
    if v_attempt.user_id <> p_user_id then
      raise exception 'idempotency key belongs to another account';
    end if;
    return jsonb_build_object(
      'attempt_id', v_attempt.id,
      'reference', v_attempt.special_reference,
      'amount_cents', v_attempt.amount_cents,
      'status', v_attempt.status,
      'provider', v_attempt.payment_provider,
      'client_secret', v_attempt.paymob_client_secret,
      'kashier_session_url', v_attempt.kashier_session_url,
      'kind', v_attempt.kind,
      'reused', true
    );
  end if;

  if p_payment_method not in ('card', 'wallet') then
    raise exception 'unsupported payment method';
  end if;

  if p_kind = 'wallet_topup' then
    if p_amount_cents is null or p_amount_cents < 1000 or p_amount_cents > 500000 then
      raise exception 'top-up must be between EGP 10 and EGP 5000';
    end if;
    v_amount := p_amount_cents;
  elsif p_kind = 'ticket' then
    if p_machine_key is null or p_slot_start is null then
      raise exception 'machine and slot are required';
    end if;

    update public.laundry_tickets t
      set status = 'expired'
      from public.payment_attempts a
      where t.payment_attempt_id = a.id
        and t.status = 'pending_payment'
        and a.status = 'pending'
        and a.created_at < now() - interval '15 minutes';

    update public.payment_attempts
      set status = 'expired', updated_at = now()
      where status = 'pending'
        and created_at < now() - interval '15 minutes';

    select s.* into v_slot
      from public.laundry_slots s
      join public.laundry_machines m using (machine_key)
      where s.machine_key = p_machine_key
        and s.starts_at = p_slot_start
        and s.status = 'open'
        and m.status = 'available'
      for update of s;

    if not found then
      raise exception 'selected slot is not available';
    end if;

    if exists (
      select 1 from public.laundry_tickets
      where slot_id = v_slot.id
        and status in ('pending_payment', 'confirmed')
    ) then
      raise exception 'selected slot has already been reserved';
    end if;

    select ticket_price_cents into v_amount
      from public.laundry_settings
      where id = 1;

    if v_amount is null or v_amount < 1 then
      raise exception 'ticket price is not configured';
    end if;
  else
    raise exception 'unsupported payment type';
  end if;

  v_reference := 'ZC-' || replace(gen_random_uuid()::text, '-', '');

  insert into public.payment_attempts(
    user_id, idempotency_key, special_reference, kind,
    amount_cents, payment_method, payment_provider
  ) values (
    p_user_id, p_idempotency_key, v_reference, p_kind,
    v_amount, p_payment_method, 'kashier'
  ) returning * into v_attempt;

  if p_kind = 'ticket' then
    insert into public.laundry_tickets(user_id, slot_id, payment_attempt_id)
      values (p_user_id, v_slot.id, v_attempt.id)
      returning id into v_ticket_id;
  end if;

  return jsonb_build_object(
    'attempt_id', v_attempt.id,
    'reference', v_reference,
    'amount_cents', v_amount,
    'status', 'pending',
    'provider', 'kashier',
    'kind', p_kind,
    'ticket_id', v_ticket_id,
    'reused', false
  );
end $$;

-- 4. Store Kashier session details on a pending attempt
create or replace function public.attach_kashier_session(
  p_reference text,
  p_session_id text,
  p_session_url text
) returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.payment_attempts
    set payment_provider = 'kashier',
        kashier_session_id = nullif(trim(p_session_id), ''),
        kashier_session_url = nullif(trim(p_session_url), ''),
        updated_at = now()
    where special_reference = p_reference
      and status = 'pending';

  if not found then
    raise exception 'payment attempt is no longer pending';
  end if;
end $$;

-- 5. Atomic, idempotent Kashier webhook callback handler
create or replace function public.apply_kashier_callback(
  p_reference text,
  p_order_id text,
  p_transaction_id text,
  p_amount_cents integer,
  p_currency text,
  p_success boolean
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.payment_attempts%rowtype;
  ticket uuid;
begin
  select * into a
    from public.payment_attempts
    where (special_reference = p_reference and p_reference is not null)
       or (kashier_order_id = p_order_id and p_order_id is not null)
    order by created_at desc
    limit 1
    for update;

  if not found then
    raise exception 'payment attempt was not found';
  end if;

  if a.amount_cents <> p_amount_cents or upper(a.currency) <> upper(p_currency) then
    raise exception 'amount or currency mismatch';
  end if;

  if a.status = 'paid' then
    if a.kashier_transaction_id is not distinct from nullif(p_transaction_id, '') then
      return jsonb_build_object('status', 'already_processed', 'reference', a.special_reference);
    end if;
    raise exception 'attempt was already paid by another transaction';
  end if;

  if a.status <> 'pending' then
    return jsonb_build_object('status', a.status, 'reference', a.special_reference);
  end if;

  if p_success then
    update public.payment_attempts
      set status = 'paid',
          payment_provider = 'kashier',
          kashier_order_id = coalesce(nullif(p_order_id, ''), kashier_order_id),
          kashier_transaction_id = nullif(p_transaction_id, ''),
          updated_at = now()
      where id = a.id;

    if a.kind = 'wallet_topup' then
      insert into public.wallet_ledger(
        user_id, payment_attempt_id, amount_cents, entry_type, reference, note
      ) values (
        a.user_id,
        a.id,
        a.amount_cents,
        'kashier_topup',
        'kashier-' || coalesce(nullif(p_transaction_id, ''), a.special_reference),
        'Kashier wallet top-up'
      ) on conflict do nothing;

      insert into public.notifications(user_id, title, body, category)
      values (
        a.user_id,
        'Wallet top-up complete / تم شحن المحفظة',
        'EGP ' || to_char(a.amount_cents / 100.0, 'FM999999990.00') || ' was added to your wallet via Kashier.',
        'payment'
      );
    else
      update public.laundry_tickets
        set status = 'confirmed'
        where payment_attempt_id = a.id
          and status = 'pending_payment'
        returning id into ticket;

      if ticket is null then
        raise exception 'ticket reservation is missing';
      end if;

      insert into public.notifications(user_id, title, body, category)
      values (
        a.user_id,
        'Laundry ticket confirmed / تم تأكيد تذكرة الغسيل',
        'Your Kashier payment is confirmed and your laundry ticket QR code is ready.',
        'booking'
      );
    end if;

    insert into public.audit_events(actor_user_id, actor_role, action, entity_type, entity_id, details)
    values (
      null,
      'system',
      'kashier_payment_confirmed',
      'payment',
      a.special_reference,
      jsonb_build_object(
        'provider', 'kashier',
        'user_id', a.user_id,
        'kind', a.kind,
        'amount_cents', a.amount_cents,
        'order_id', p_order_id,
        'transaction_id', p_transaction_id
      )
    );

    return jsonb_build_object('status', 'paid', 'reference', a.special_reference);
  end if;

  update public.payment_attempts
    set status = 'failed',
        payment_provider = 'kashier',
        kashier_order_id = coalesce(nullif(p_order_id, ''), kashier_order_id),
        kashier_transaction_id = nullif(p_transaction_id, ''),
        updated_at = now()
    where id = a.id;

  update public.laundry_tickets
    set status = 'failed'
    where payment_attempt_id = a.id
      and status = 'pending_payment';

  insert into public.notifications(user_id, title, body, category)
  values (
    a.user_id,
    'Payment not completed / لم تكتمل عملية الدفع',
    'No ticket or wallet credit was created. You can try again or contact support.',
    'payment'
  );

  insert into public.audit_events(actor_user_id, actor_role, action, entity_type, entity_id, details)
  values (
    null,
    'system',
    'kashier_payment_failed',
    'payment',
    a.special_reference,
    jsonb_build_object(
      'provider', 'kashier',
      'user_id', a.user_id,
      'kind', a.kind,
      'amount_cents', a.amount_cents,
      'order_id', p_order_id,
      'transaction_id', p_transaction_id
    )
  );

  return jsonb_build_object('status', 'failed', 'reference', a.special_reference);
end $$;

-- 6. Strict privileges: payment RPCs are service_role only
revoke all on function public.begin_payment_attempt(uuid, uuid, text, text, integer, text, timestamptz) from public, anon, authenticated;
revoke all on function public.attach_kashier_session(text, text, text) from public, anon, authenticated;
revoke all on function public.apply_kashier_callback(text, text, text, integer, text, boolean) from public, anon, authenticated;

grant execute on function public.begin_payment_attempt(uuid, uuid, text, text, integer, text, timestamptz) to service_role;
grant execute on function public.attach_kashier_session(text, text, text) to service_role;
grant execute on function public.apply_kashier_callback(text, text, text, integer, text, boolean) to service_role;

-- 7. Close the legacy client-callable sandbox bypass so real Kashier verification cannot be skipped
do $$
begin
  if to_regprocedure('public.student_simulate_paymob_sandbox(text,boolean)') is not null then
    revoke all on function public.student_simulate_paymob_sandbox(text, boolean) from public, anon, authenticated;
    grant execute on function public.student_simulate_paymob_sandbox(text, boolean) to service_role;
  end if;
end $$;
