-- Migration: Fix staff_get_student_activity (loyalty_ledger),
--            shared Admin/Supervisor approval audit log with actor name & date,
--            and hide student audit_events from supervisor activity modal.

-- 1. Fix staff_get_student_activity: loyalty_points -> loyalty_ledger, hide audit_events from supervisor
create or replace function public.staff_get_student_activity(p_student_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  actor uuid := auth.uid();
  actor_r text;
  v_student jsonb;
  v_bookings jsonb;
  v_support jsonb;
  v_audits jsonb := '[]'::jsonb;
begin
  select ra.role into actor_r
  from public.role_assignments ra
  where ra.user_id = actor and ra.active
  order by case ra.role when 'admin' then 1 when 'supervisor' then 2 else 3 end
  limit 1;

  if actor_r is null or actor_r not in ('admin', 'supervisor') then
    raise exception 'Staff permissions required';
  end if;

  -- 1. Student profile (using loyalty_ledger)
  select to_jsonb(sub) into v_student
  from (
    select 
      p.user_id,
      p.full_name,
      p.university_email,
      p.university_id,
      p.dorm_class,
      p.major,
      p.phone_number,
      p.whatsapp_number,
      p.age,
      p.approval_status,
      p.approval_note,
      p.approved_at,
      p.penalty_status,
      p.penalty_reason,
      p.suspended_until,
      p.penalty_updated_at,
      p.created_at,
      coalesce((select sum(w.amount_cents)::integer from public.wallet_ledger w where w.user_id = p.user_id), 0) as wallet_balance_cents,
      coalesce((select sum(lp.points)::integer from public.loyalty_ledger lp where lp.user_id = p.user_id), 0) as loyalty_points
    from public.student_profiles p
    where p.user_id = p_student_id
  ) sub;

  if v_student is null then
    raise exception 'Student profile not found';
  end if;

  -- 2. Laundry tickets / bookings
  select coalesce(jsonb_agg(to_jsonb(b) order by b.starts_at desc), '[]'::jsonb) into v_bookings
  from (
    select 
      t.id as ticket_id,
      t.status as ticket_status,
      t.created_at,
      t.used_at,
      t.access_granted_at,
      s.starts_at,
      s.duration_minutes,
      s.machine_key,
      coalesce(m.display_name, s.machine_key) as machine_name,
      m.dorm_class as machine_dorm
    from public.laundry_tickets t
    join public.laundry_slots s on s.id = t.slot_id
    left join public.laundry_machines m on m.machine_key = s.machine_key
    where t.user_id = p_student_id
    order by s.starts_at desc
    limit 50
  ) b;

  -- 3. Support tickets
  select coalesce(jsonb_agg(to_jsonb(st) order by st.created_at desc), '[]'::jsonb) into v_support
  from (
    select 
      stk.id,
      stk.ticket_number,
      stk.category,
      stk.subject,
      stk.description,
      stk.status,
      stk.urgency,
      stk.resolution,
      stk.created_at,
      stk.updated_at
    from public.support_tickets stk
    where stk.user_id = p_student_id
    order by stk.created_at desc
    limit 50
  ) st;

  -- 4. Audit history: only returned to admin (supervisors do not view student audit logs)
  if actor_r = 'admin' then
    select coalesce(jsonb_agg(to_jsonb(ae) order by ae.created_at desc), '[]'::jsonb) into v_audits
    from (
      select 
        a.id,
        a.action,
        a.actor_role,
        a.reason,
        a.details,
        a.created_at
      from public.audit_events a
      where a.entity_id = p_student_id::text
        and a.action in ('student_penalty_updated', 'student_approved', 'student_rejected', 'student_suspended', 'student_application_approved', 'student_application_declined')
      order by a.created_at desc
      limit 20
    ) ae;
  end if;

  return jsonb_build_object(
    'student', v_student,
    'bookings', v_bookings,
    'support_tickets', v_support,
    'audit_events', v_audits
  );
end $$;

grant execute on function public.staff_get_student_activity(uuid) to authenticated, service_role;

-- 2. Enhance review_student_application to record actor_name & actor_email in audit_events
create or replace function public.review_student_application(
  p_user_id uuid,
  p_decision text,
  p_note text default null
)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  actor uuid := auth.uid();
  actor_r text;
  actor_name text;
  actor_email text;
  p public.student_profiles%rowtype;
begin
  select * into p from public.student_profiles where user_id = p_user_id for update;
  if not found then
    raise exception 'Student application not found';
  end if;
  if p_decision not in ('approved', 'declined') then
    raise exception 'Invalid decision';
  end if;

  if exists(select 1 from public.role_assignments where user_id = actor and role = 'admin' and active) then
    actor_r := 'admin';
  elsif exists(select 1 from public.role_assignments where user_id = actor and role = 'supervisor' and active and dorm_class = p.dorm_class) then
    actor_r := 'supervisor';
  else
    raise exception 'Not authorized for this dorm';
  end if;

  if p.approval_status <> 'pending' then
    raise exception 'Application is no longer pending';
  end if;

  select u.email, coalesce(u.raw_user_meta_data->>'full_name', split_part(u.email, '@', 1))
  into actor_email, actor_name
  from auth.users u
  where u.id = actor;

  update public.student_profiles
  set
    approval_status = p_decision,
    approved_at = case when p_decision = 'approved' then now() else null end,
    approved_by = actor,
    approval_note = left(coalesce(p_note, ''), 1000)
  where user_id = p_user_id;

  insert into public.notifications(user_id, title, body, category)
  values (
    p_user_id,
    case when p_decision = 'approved' then 'Account approved' else 'Account application update' end,
    case when p_decision = 'approved'
      then 'Your student account is approved. You can now sign in and book laundry.'
      else 'Your student account was not approved. Contact support for details.'
    end,
    'service'
  );

  insert into public.audit_events(actor_user_id, actor_role, action, entity_type, entity_id, reason, details)
  values (
    actor,
    actor_r,
    'student_application_' || p_decision,
    'student',
    p_user_id::text,
    left(coalesce(p_note, ''), 1000),
    jsonb_build_object(
      'dorm_class', p.dorm_class,
      'student_name', p.full_name,
      'student_email', p.university_email,
      'university_id', p.university_id,
      'actor_name', coalesce(actor_name, actor_email, 'Staff'),
      'actor_email', coalesce(actor_email, '')
    )
  );
end $$;

grant execute on function public.review_student_application(uuid, text, text) to authenticated, service_role;

-- 3. Shared Approval Audit History RPC (visible to both Admin and Dorm Supervisor)
create or replace function public.staff_approval_history(p_limit integer default 40)
returns table (
  audit_id uuid,
  action text,
  actor_role text,
  actor_name text,
  actor_email text,
  student_name text,
  student_email text,
  university_id text,
  dorm_class text,
  reason text,
  created_at timestamptz
)
language plpgsql stable security definer set search_path = public
as $$
declare
  actor uuid := auth.uid();
  is_admin boolean := false;
  sup_dorm text := null;
begin
  select exists(
    select 1 from public.role_assignments where user_id = actor and role = 'admin' and active
  ) into is_admin;

  if not is_admin then
    select ra.dorm_class into sup_dorm
    from public.role_assignments ra
    where ra.user_id = actor and ra.role = 'supervisor' and ra.active
    limit 1;

    if sup_dorm is null then
      raise exception 'Staff permissions required';
    end if;
  end if;

  return query
  select
    a.id as audit_id,
    a.action,
    a.actor_role,
    coalesce(a.details->>'actor_name', u.raw_user_meta_data->>'full_name', split_part(coalesce(u.email, ''), '@', 1), 'Staff') as actor_name,
    coalesce(a.details->>'actor_email', u.email, '') as actor_email,
    coalesce(a.details->>'student_name', p.full_name, 'Student') as student_name,
    coalesce(a.details->>'student_email', p.university_email, '') as student_email,
    coalesce(a.details->>'university_id', p.university_id, '') as university_id,
    coalesce(a.details->>'dorm_class', p.dorm_class, '') as dorm_class,
    coalesce(a.reason, '') as reason,
    a.created_at
  from public.audit_events a
  left join auth.users u on u.id = a.actor_user_id
  left join public.student_profiles p on p.user_id::text = a.entity_id
  where a.action in ('student_application_approved', 'student_application_declined', 'student_approved', 'student_rejected')
    and (
      is_admin
      or coalesce(a.details->>'dorm_class', p.dorm_class) = sup_dorm
    )
  order by a.created_at desc
  limit least(greatest(coalesce(p_limit, 40), 1), 100);
end $$;

grant execute on function public.staff_approval_history(integer) to authenticated, service_role;

-- 4. Allow supervisors to also see admin-made approval audit_events for their dorm in audit_events RLS
drop policy if exists audit_supervisor_dorm on public.audit_events;
create policy audit_supervisor_dorm on public.audit_events
for select to authenticated
using (
  exists(
    select 1 from public.role_assignments r
    where r.user_id = auth.uid() and r.role = 'supervisor' and r.active
      and (
        actor_user_id = auth.uid()
        or (
          action in ('student_application_approved', 'student_application_declined', 'student_approved', 'student_rejected')
          and (
            details->>'dorm_class' = r.dorm_class
            or exists(select 1 from public.student_profiles p where p.user_id::text = audit_events.entity_id and p.dorm_class = r.dorm_class)
          )
        )
      )
  )
);
