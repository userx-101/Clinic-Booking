-- 00_reset.sql  (OPTIONAL - DESTRUCTIVE)
-- Deletes ALL tables, data, functions and the n8n roles. Use only to rebuild a project that holds
-- the OLD schema. SAFETY LOCK: it does nothing unless you change v_confirm to the exact phrase below.
do $$
declare
  v_confirm text := 'NO';   -- <== to proceed, change to: YES DELETE EVERYTHING
begin
  if v_confirm <> 'YES DELETE EVERYTHING' then
    raise exception 'Reset blocked. Edit v_confirm to run this destructive script.';
  end if;
  drop view if exists v_notification_outbox cascade;
  drop table if exists error_log, notifications, appointment_events, appointments,
    doctor_time_off, doctor_schedules, doctors, patients cascade;
  drop function if exists book_appointment(text, text, text, integer, timestamptz, uuid, text) cascade;
  drop function if exists book_appointment(text, text, text, bigint, timestamptz, text, text) cascade;
  drop function if exists reschedule_appointment(text, timestamptz) cascade;
  drop function if exists cancel_appointment(text, text) cascade;
  drop function if exists queue_due_reminders() cascade;
  drop function if exists queue_doctor_agendas(date) cascade;
  drop function if exists queue_doctor_agendas() cascade;
  drop function if exists claim_notifications(integer) cascade;
  drop function if exists check_slot_rules(integer, timestamptz) cascade;
  drop function if exists app_result(appointments, boolean) cascade;
  drop function if exists app_error(text, text, jsonb) cascade;
  drop function if exists fmt_utc(timestamptz) cascade;
  drop function if exists block_event_changes() cascade;
  -- Old roles. Re-create n8n_user in 03_security.sql.
    if exists (select 1 from pg_roles where rolname = 'n8n_app') then
      drop owned by n8n_app; drop role n8n_app;
    end if;
    if exists (select 1 from pg_roles where rolname = 'n8n_user') then
      drop owned by n8n_user; drop role n8n_user;
    end if;
end $$;
