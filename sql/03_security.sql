-- 03_security.sql  (Member 2)
-- STEP 1: put a strong password (16+ characters) on the v_password line below, then run.
-- The script REFUSES to run with the placeholder, so a known password can never reach the database.
-- Never commit the password or paste it in the team chat. After running, clear the SQL Editor
-- history/snippet that contains it.
do $$
declare
  v_password text := 'CHANGE_ME_STRONG_PASSWORD';   -- <== EDIT THIS LINE
begin
  if v_password like 'CHANGE_ME%' or length(v_password) < 16 then
    raise exception 'Edit 03_security.sql first: set v_password to a strong password (16+ characters).';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'n8n_user') then
    execute format('create role n8n_user login password %L connection limit 20', v_password);
  else
    execute format('alter role n8n_user login password %L connection limit 20', v_password);
  end if;
  alter role n8n_user set statement_timeout = '10s';
  alter role n8n_user set idle_in_transaction_session_timeout = '30s';
end $$;

-- 1) Nobody from the public Supabase API can reach anything
revoke all on all tables in schema public from anon, authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['patients','doctors','doctor_schedules','doctor_time_off',
                           'appointments','appointment_events','notifications','error_log'] loop
    execute format('alter table %I enable row level security', t);
    execute format('drop policy if exists n8n_all on %I', t);
    execute format('create policy n8n_all on %I for all to n8n_user using (true) with check (true)', t);
  end loop;
end $$;

-- 2) Least privilege for n8n_user
revoke create on schema public from n8n_user;
grant usage on schema public to n8n_user;
grant select on doctors, doctor_schedules, doctor_time_off, patients, appointments, notifications to n8n_user;
grant select on v_notification_outbox to n8n_user;
grant update (status, attempts, last_error, sent_at, scheduled_for, updated_at) on notifications to n8n_user;
-- needed by WF04_Sub_Sync_Calendar (Google Calendar sync status)
grant update (google_event_id, calendar_sync_status, calendar_sync_attempts, updated_at) on appointments to n8n_user;
grant insert on error_log to n8n_user;
grant usage on all sequences in schema public to n8n_user;

grant execute on function
  book_appointment(text, text, text, integer, timestamptz, uuid, text),
  reschedule_appointment(text, timestamptz),
  cancel_appointment(text, text),
  queue_due_reminders(),
  queue_doctor_agendas(date),
  claim_notifications(integer)
to n8n_user;
