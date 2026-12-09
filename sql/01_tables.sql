-- 01_tables.sql  (Member 2) - run first
create extension if not exists btree_gist; -- required for the exclusion constraint

create table if not exists patients (
  patient_id  integer generated always as identity primary key,
  full_name   text not null check (char_length(full_name) between 3 and 100),
  phone       text not null unique check (phone ~ '^\+20(10|11|12|15)\d{8}$'),
  email       text not null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table if not exists doctors (
  doctor_id                     integer generated always as identity primary key,
  doctor_name                   text not null,
  specialty                     text not null,
  consultation_duration_minutes integer not null check (consultation_duration_minutes > 0),
  is_active                     boolean not null default true,
  google_calendar_id            text,
  email                         text
);

create table if not exists doctor_schedules (
  schedule_id  integer generated always as identity primary key,
  doctor_id    integer not null references doctors(doctor_id) on delete cascade,
  day_of_week  smallint not null check (day_of_week between 0 and 6), -- 0 = Sunday
  start_time   time not null, -- clinic time (Cairo)
  end_time     time not null,
  is_available boolean not null default true,
  check (end_time > start_time)
);

create table if not exists doctor_time_off (
  time_off_id integer generated always as identity primary key,
  doctor_id   integer not null references doctors(doctor_id) on delete cascade,
  start_at    timestamptz not null,
  end_at      timestamptz not null,
  reason      text,
  check (end_at > start_at)
);

create table if not exists appointments (
  appointment_id         integer generated always as identity primary key,
  patient_id             integer not null references patients(patient_id),
  doctor_id              integer not null references doctors(doctor_id),
  start_at               timestamptz not null,
  end_at                 timestamptz not null,
  status                 text not null default 'confirmed'
                         check (status in ('confirmed','cancelled','completed','no_show')),
  idempotency_key        uuid not null unique,
  manage_token           text not null unique
                         default left(replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), 32),
  source                 text not null default 'api' check (source in ('api','form')),
  google_event_id        text,
  calendar_sync_status   text not null default 'pending'
                         check (calendar_sync_status in ('pending','synced','failed','skipped')),
  calendar_sync_attempts integer not null default 0,
  cancelled_at           timestamptz,
  cancel_reason          text,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),
  check (end_at > start_at),
  -- The guard: one doctor cannot have two overlapping CONFIRMED appointments
  constraint no_double_booking exclude using gist (
    doctor_id with =,
    tstzrange(start_at, end_at, '[)') with &&
  ) where (status = 'confirmed')
);
create index if not exists idx_appt_doctor_start on appointments (doctor_id, start_at);
create index if not exists idx_appt_status_start on appointments (status, start_at);
create index if not exists idx_appt_calendar on appointments (calendar_sync_status);

create table if not exists appointment_events (
  event_id       integer generated always as identity primary key,
  appointment_id integer not null references appointments(appointment_id),
  event_type     text not null, -- booked | rescheduled | cancelled
  old_values     jsonb,
  new_values     jsonb,
  actor          text,
  created_at     timestamptz not null default now()
);

-- Append-only log: nobody can update or delete rows
create or replace function block_event_changes() returns trigger language plpgsql as $$
begin raise exception 'appointment_events is append-only'; end $$;
drop trigger if exists trg_events_append_only on appointment_events;
create trigger trg_events_append_only before update or delete on appointment_events
  for each row execute function block_event_changes();

create table if not exists notifications (
  notification_id   integer generated always as identity primary key,
  appointment_id    integer references appointments(appointment_id), -- null for doctor agenda
  doctor_id         integer references doctors(doctor_id),           -- only for doctor_daily_agenda
  notification_type text not null check (notification_type in
                    ('confirmation','reschedule','cancellation','reminder_24h','doctor_daily_agenda')),
  channel           text not null default 'email' check (channel in ('email')),
  recipient         text not null,
  status            text not null default 'pending'
                    check (status in ('pending','sending','sent','failed','cancelled')),
  scheduled_for     timestamptz not null default now(),
  attempts          integer not null default 0,
  last_error        text,
  sent_at           timestamptz,
  dedup_key         text not null unique,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  check (appointment_id is not null or doctor_id is not null)
);
create index if not exists idx_notif_queue on notifications (status, scheduled_for);

create table if not exists error_log (
  error_id      integer generated always as identity primary key,
  workflow_name text,
  node_name     text,
  error_message text,
  execution_id  text,
  context       jsonb,
  created_at    timestamptz not null default now()
);
