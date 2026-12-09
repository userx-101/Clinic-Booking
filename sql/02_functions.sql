-- 02_functions.sql  (Member 2) - run after 01_tables.sql
-- All functions return jsonb with "ok". Business-rule failures are returned, never raised.

create or replace function fmt_utc(t timestamptz) returns text
language sql immutable as $$
  select to_char(t at time zone 'UTC', 'YYYY-MM-DD') || 'T' || to_char(t at time zone 'UTC', 'HH24:MI:SS') || 'Z'
$$;

create or replace function app_error(p_code text, p_message text, p_extra jsonb default '{}'::jsonb)
returns jsonb language sql immutable as $$
  select jsonb_build_object('ok', false, 'error_code', p_code, 'message', p_message) || coalesce(p_extra, '{}'::jsonb)
$$;

create or replace function app_result(p_appt appointments, p_is_duplicate boolean)
returns jsonb language sql stable as $$
  select jsonb_build_object(
    'ok', true, 'appointment_id', p_appt.appointment_id, 'doctor_id', p_appt.doctor_id,
    'manage_token', p_appt.manage_token, 'status', p_appt.status,
    'start_at', p_appt.start_at, 'end_at', p_appt.end_at, 'is_duplicate', p_is_duplicate)
$$;

-- Slot rules shared by book and reschedule: returns {ok:true,end_at} or an error
create or replace function check_slot_rules(p_doctor_id integer, p_start_at timestamptz)
returns jsonb language plpgsql stable set search_path = public as $$
declare
  v_doc doctors%rowtype; v_end timestamptz; v_local timestamp; v_end_local timestamp;
begin
  select * into v_doc from doctors where doctor_id = p_doctor_id;
  if not found then return app_error('NOT_FOUND', 'Doctor not found.'); end if;
  if not v_doc.is_active then return app_error('DOCTOR_INACTIVE', 'Doctor is not active.'); end if;
  if p_start_at <= now() then return app_error('PAST_TIME', 'Appointment time is in the past.'); end if;

  v_end := p_start_at + make_interval(mins => v_doc.consultation_duration_minutes);
  v_local := p_start_at at time zone 'Africa/Cairo';
  v_end_local := v_end at time zone 'Africa/Cairo';

  if not exists (
    select 1 from doctor_schedules s
    where s.doctor_id = p_doctor_id and s.is_available
      and s.day_of_week = extract(dow from v_local)::int
      and v_local::time >= s.start_time and v_end_local::time <= s.end_time
      and v_end_local::date = v_local::date
      -- slot must sit on the doctor's grid (e.g. every 30 min from start of shift)
      and mod((extract(epoch from (v_local::time - s.start_time)) / 60)::int,
              v_doc.consultation_duration_minutes) = 0
  ) or exists (
    select 1 from doctor_time_off t
    where t.doctor_id = p_doctor_id
      and tstzrange(t.start_at, t.end_at, '[)') && tstzrange(p_start_at, v_end, '[)')
  ) then
    return app_error('OUTSIDE_WORKING_HOURS', 'Time is outside working hours or during time off.');
  end if;

  return jsonb_build_object('ok', true, 'end_at', v_end);
end $$;

create or replace function book_appointment(
  p_full_name text, p_phone text, p_email text, p_doctor_id integer,
  p_start_at timestamptz, p_idempotency_key uuid, p_source text default 'api')
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_appt appointments%rowtype; v_rules jsonb; v_patient_id integer;
begin
  -- 1) same request sent before? return the same booking
  select * into v_appt from appointments where idempotency_key = p_idempotency_key;
  if found then return app_result(v_appt, true); end if;

  -- 2) business rules
  v_rules := check_slot_rules(p_doctor_id, p_start_at);
  if not (v_rules->>'ok')::boolean then return v_rules; end if;

  -- 2b) anti-abuse limits per phone number (a no-login API can otherwise be flooded)
  if (select count(*) from appointments a join patients px on px.patient_id = a.patient_id
      where px.phone = p_phone and a.status = 'confirmed' and a.start_at > now()) >= 3 then
    return app_error('RATE_LIMITED', 'Too many upcoming appointments for this phone number.');
  end if;
  if (select count(*) from appointments a join patients px on px.patient_id = a.patient_id
      where px.phone = p_phone and a.created_at > now() - interval '1 hour') >= 5 then
    return app_error('RATE_LIMITED', 'Too many booking attempts. Please try again later.');
  end if;

  -- 3) patient is identified by phone
  -- SECURITY: an existing patient record is never overwritten by a new booking
  -- (otherwise anyone could change a patient's name/email just by knowing the phone number)
  insert into patients (full_name, phone, email)
  values (p_full_name, p_phone, lower(p_email))
  on conflict (phone) do update set updated_at = now()
  returning patient_id into v_patient_id;

  -- 4) the booking (the exclusion constraint is the real guard)
  begin
    insert into appointments (patient_id, doctor_id, start_at, end_at, idempotency_key, source)
    values (v_patient_id, p_doctor_id, p_start_at, (v_rules->>'end_at')::timestamptz,
            p_idempotency_key, coalesce(p_source, 'api'))
    returning * into v_appt;
  exception
    when exclusion_violation then
      return app_error('SLOT_UNAVAILABLE', 'This slot is no longer available.',
                       jsonb_build_object('doctor_id', p_doctor_id));
    when unique_violation then -- two requests with the same key at the same instant
      select * into v_appt from appointments where idempotency_key = p_idempotency_key;
      if found then return app_result(v_appt, true); end if;
      raise;
  end;

  -- 5) event log + notification in the same transaction
  insert into appointment_events (appointment_id, event_type, new_values, actor)
  values (v_appt.appointment_id, 'booked', to_jsonb(v_appt) - 'manage_token', coalesce(p_source, 'api'));

  insert into notifications (appointment_id, notification_type, channel, recipient, dedup_key)
  values (v_appt.appointment_id, 'confirmation', 'email', lower(p_email),
          'confirmation:' || v_appt.appointment_id || ':email')
  on conflict (dedup_key) do nothing;

  return app_result(v_appt, false);
end $$;

create or replace function reschedule_appointment(p_manage_token text, p_new_start_at timestamptz)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_old appointments%rowtype; v_new appointments%rowtype; v_rules jsonb; v_email text;
begin
  select * into v_old from appointments where manage_token = p_manage_token for update;
  if not found then return app_error('NOT_FOUND', 'Appointment not found.'); end if;
  if v_old.status <> 'confirmed' then
    return app_error('INVALID_STATUS_TRANSITION', 'Only confirmed appointments can be rescheduled.');
  end if;
  -- SECURITY: the link stops working once the appointment time has started
  if v_old.start_at <= now() then
    return app_error('INVALID_STATUS_TRANSITION', 'This appointment has already started and can no longer be changed.');
  end if;

  v_rules := check_slot_rules(v_old.doctor_id, p_new_start_at);
  if not (v_rules->>'ok')::boolean then
    return v_rules || jsonb_build_object('doctor_id', v_old.doctor_id);
  end if;

  begin
    update appointments
      set start_at = p_new_start_at, end_at = (v_rules->>'end_at')::timestamptz,
          calendar_sync_status = 'pending', calendar_sync_attempts = 0, updated_at = now()
      where appointment_id = v_old.appointment_id
      returning * into v_new;
  exception when exclusion_violation then
    return app_error('SLOT_UNAVAILABLE', 'This slot is no longer available.',
                     jsonb_build_object('doctor_id', v_old.doctor_id));
  end;

  -- old reminder is pointless; the new one is created by queue_due_reminders (dedup_key has start_at)
  update notifications set status = 'cancelled', updated_at = now()
  where appointment_id = v_new.appointment_id and status = 'pending'
    and notification_type in ('reminder_24h', 'reschedule');

  select coalesce(
    (select recipient from notifications
      where appointment_id = v_new.appointment_id and notification_type = 'confirmation' limit 1),
    (select email from patients where patient_id = v_new.patient_id)) into v_email;

  insert into appointment_events (appointment_id, event_type, old_values, new_values, actor)
  values (v_new.appointment_id, 'rescheduled',
          jsonb_build_object('start_at', v_old.start_at, 'end_at', v_old.end_at),
          jsonb_build_object('start_at', v_new.start_at, 'end_at', v_new.end_at), 'api');

  insert into notifications (appointment_id, notification_type, channel, recipient, dedup_key)
  values (v_new.appointment_id, 'reschedule', 'email', v_email,
          'reschedule:' || v_new.appointment_id || ':' || fmt_utc(v_new.start_at) || ':email')
  on conflict (dedup_key) do nothing;

  return app_result(v_new, false);
end $$;

create or replace function cancel_appointment(p_manage_token text, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_old appointments%rowtype; v_new appointments%rowtype; v_email text;
begin
  select * into v_old from appointments where manage_token = p_manage_token for update;
  if not found then return app_error('NOT_FOUND', 'Appointment not found.'); end if;
  if v_old.status <> 'confirmed' then
    return app_error('INVALID_STATUS_TRANSITION', 'Only confirmed appointments can be cancelled.');
  end if;
  -- SECURITY: the link stops working once the appointment time has started
  if v_old.start_at <= now() then
    return app_error('INVALID_STATUS_TRANSITION', 'This appointment has already started and can no longer be changed.');
  end if;

  update appointments
    set status = 'cancelled', cancelled_at = now(), cancel_reason = left(p_reason, 200),
        calendar_sync_status = 'pending', calendar_sync_attempts = 0, updated_at = now()
    where appointment_id = v_old.appointment_id
    returning * into v_new;

  -- cancelling cancels any pending notification for this appointment
  update notifications set status = 'cancelled', updated_at = now()
  where appointment_id = v_new.appointment_id and status = 'pending';

  select coalesce(
    (select recipient from notifications
      where appointment_id = v_new.appointment_id and notification_type = 'confirmation' limit 1),
    (select email from patients where patient_id = v_new.patient_id)) into v_email;

  insert into appointment_events (appointment_id, event_type, old_values, new_values, actor)
  values (v_new.appointment_id, 'cancelled',
          jsonb_build_object('status', v_old.status),
          jsonb_build_object('status', v_new.status, 'reason', v_new.cancel_reason), 'api');

  insert into notifications (appointment_id, notification_type, channel, recipient, dedup_key)
  values (v_new.appointment_id, 'cancellation', 'email', v_email,
          'cancellation:' || v_new.appointment_id || ':email')
  on conflict (dedup_key) do nothing;

  return app_result(v_new, false);
end $$;

-- WF06: 24h reminders (returns number of rows added)
create or replace function queue_due_reminders() returns integer
language plpgsql security definer set search_path = public as $$
declare v_count integer;
begin
  insert into notifications (appointment_id, notification_type, channel, recipient, scheduled_for, dedup_key)
  select a.appointment_id, 'reminder_24h', 'email',
         coalesce((select n.recipient from notifications n
                   where n.appointment_id = a.appointment_id and n.notification_type = 'confirmation' limit 1), p.email),
         now(),
         'reminder_24h:' || a.appointment_id || ':' || fmt_utc(a.start_at) || ':email'
  from appointments a join patients p on p.patient_id = a.patient_id
  where a.status = 'confirmed'
    and a.start_at > now() + interval '1 hour'  -- no reminder for appointments less than an hour away
    and a.start_at <= now() + interval '24 hours'
  on conflict (dedup_key) do nothing;
  get diagnostics v_count = row_count;
  return v_count;
end $$;

-- WF06: daily agenda for doctors (one row per doctor that has appointments)
create or replace function queue_doctor_agendas(p_date date) returns integer
language plpgsql security definer set search_path = public as $$
declare v_count integer;
begin
  insert into notifications (doctor_id, notification_type, channel, recipient, dedup_key)
  select d.doctor_id, 'doctor_daily_agenda', 'email', d.email,
         'doctor_daily_agenda:' || d.doctor_id || ':' || p_date::text
  from doctors d
  where d.is_active and d.email is not null
    and exists (
      select 1 from appointments a
      where a.doctor_id = d.doctor_id and a.status = 'confirmed'
        and a.start_at >= (p_date::timestamp at time zone 'Africa/Cairo')
        and a.start_at <  ((p_date + 1)::timestamp at time zone 'Africa/Cairo'))
  on conflict (dedup_key) do nothing;
  get diagnostics v_count = row_count;
  return v_count;
end $$;

-- WF05: claim rows to send (nothing is sent twice even if WF05 runs twice)
create or replace function claim_notifications(p_limit integer default 20)
returns setof integer language sql security definer set search_path = public as $$
  with picked as (
    select n.notification_id from notifications n
    where ((n.status = 'pending' and n.scheduled_for <= now() and n.attempts < 3)
        or (n.status = 'sending' and n.updated_at < now() - interval '5 minutes'))
      and not (n.notification_type = 'reminder_24h' and exists (
            select 1 from appointments a
            where a.appointment_id = n.appointment_id and a.status <> 'confirmed'))
    order by n.scheduled_for
    limit p_limit
    for update skip locked)
  update notifications n set status = 'sending', updated_at = now()
  from picked where n.notification_id = picked.notification_id
  returning n.notification_id
$$;

-- WF05 reads from this view (everything the email templates need)
create or replace view v_notification_outbox as
select
  n.notification_id, n.notification_type, n.channel, n.recipient, n.attempts, n.status, n.scheduled_for,
  n.appointment_id,
  p.full_name as patient_name,
  dd.doctor_name, dd.specialty,
  to_char(a.start_at at time zone 'Africa/Cairo', 'YYYY-MM-DD HH24:MI') as start_at_local,
  a.manage_token,
  case when n.notification_type = 'doctor_daily_agenda' then split_part(n.dedup_key, ':', 3) end as agenda_date,
  case when n.notification_type = 'doctor_daily_agenda' then (
    select coalesce(jsonb_agg(jsonb_build_object(
             'time_local', to_char(x.start_at at time zone 'Africa/Cairo', 'HH24:MI'),
             'patient_name', px.full_name, 'phone', px.phone) order by x.start_at), '[]'::jsonb)
    from appointments x join patients px on px.patient_id = x.patient_id
    where x.doctor_id = n.doctor_id and x.status = 'confirmed'
      and x.start_at >= (split_part(n.dedup_key, ':', 3)::date)::timestamp at time zone 'Africa/Cairo'
      and x.start_at <  (split_part(n.dedup_key, ':', 3)::date + 1)::timestamp at time zone 'Africa/Cairo')
  end as appointments
from notifications n
left join appointments a on a.appointment_id = n.appointment_id
left join patients p on p.patient_id = a.patient_id
left join doctors dd on dd.doctor_id = coalesce(a.doctor_id, n.doctor_id);
