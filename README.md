# Clinic Booking System

An appointment-booking backend for clinics, built with **n8n** and **PostgreSQL (Supabase)**. Patients can browse doctors, see free slots, book, reschedule and cancel. The system sends bilingual (Arabic + English) email notifications, queues reminders, syncs with Google Calendar, and logs errors to Telegram.

All business rules live in the database (SQL functions plus an exclusion constraint), so double-booking is impossible even under concurrent requests. n8n orchestrates the API, emails, schedules and monitoring.

> Built as a 6-member team project. All data in this repo is fake test data.

---

## Features

- **REST API** with 5 endpoints behind an API key (`X-Clinic-Key`)
- **No double booking**: a PostgreSQL exclusion constraint guarantees one doctor cannot have two overlapping confirmed appointments
- **Idempotent booking**: re-sending the same request returns the same booking (`is_duplicate: true`)
- **Availability engine**: free slots by doctor and date, split by consultation duration, in Cairo time (DST-safe), excluding booked slots, time off and past times
- **Alternative slots** suggested automatically when a requested slot is taken (booking and rescheduling)
- **Reschedule / cancel** with a secret `manage_token` that never appears in API responses
- **Email notifications** (confirmation, reschedule, cancellation, 24h reminder, doctor daily agenda) with retry logic and no duplicate sends
- **Google Calendar sync** as a fire-and-forget sub-workflow; a calendar failure never breaks a booking
- **Central error handling**: sanitized errors go to a `error_log` table and a Telegram group
- **Browser booking form** (n8n Form, 3 pages)
- **Security hardening**: least-privilege DB role, RLS, rate limits per phone number, expiring manage links

---

## Architecture

```mermaid
flowchart LR
    C[Client / Postman / Web page] -->|X-Clinic-Key| WF01[WF01 API Entry]
    F[WF05 Booking Form] --> WF04
    WF01 --> WF02[WF02 Doctors / Token lookup]
    WF01 --> WF03[WF03 Availability]
    WF01 --> WF04[WF04 Appointment Management]
    WF04 -->|SQL functions| DB[(PostgreSQL / Supabase)]
    WF02 --> DB
    WF03 --> DB
    WF04 -.fire and forget.-> CAL[WF04 Sub Sync Calendar]
    DB --> OUT[notifications outbox]
    WF06[WF06 Reminders] --> OUT
    OUT --> WF05[WF05 Notifications] --> MAIL[SMTP]
    ERR[WF07 Error Handler] --> DB
    ERR --> TG[Telegram]
```

### Workflows

| File | Workflow | Purpose |
|------|----------|---------|
| WF01 | `WF01_API_Entry` | Single entry point: 5 webhooks, API key check, validation, routing, HTTP status mapping |
| WF02 | `WF02_Sub_Get_Doctors`, `WF02_Sub_Get_Appointment_By_Token` | Read-only lookups |
| WF03 | `WF03_Availability` | Free slots for a doctor and date |
| WF04 | `WF04_Appointment_Management` | Book / reschedule / cancel, error translation, alternative slots |
| WF04 | `WF04_Sub_Sync_Calendar` | Google Calendar create/update/delete |
| WF05 | `WF05_Notifications` | Sends emails from the outbox every minute |
| WF05 | `WF05_Booking_Form` | Public booking form |
| WF06 | `WF06_Reminders` | 24h reminders (every 15 min) and doctor agendas (07:00 Cairo) |
| WF07 | `WF07_Error_Handler` | Logs errors and alerts Telegram |

---

## Tech Stack

- **n8n** (self-hosted with Docker)
- **PostgreSQL** on **Supabase** (Session pooler connection, `btree_gist`, RLS)
- **SMTP** (Gmail App Password) for email
- **Google Calendar API** (OAuth2, optional)
- **Telegram Bot API** for alerts
- **Luxon** (inside n8n Code nodes) for timezone handling, `Africa/Cairo`

---

## API Reference

Base URL (local): `http://localhost:5678/webhook/clinic`

Every request must include the header:

```
X-Clinic-Key: <your API key>
```

Missing or wrong key returns `403` before the workflow runs.

| Method | Path | Description |
|--------|------|-------------|
| GET | `/doctors` | List active doctors |
| GET | `/availability?doctor_id=3&date=2026-12-20&limit=10` | Free slots (`limit` 1 to 50) |
| POST | `/appointments` | Book an appointment |
| POST | `/appointments/reschedule` | Reschedule with `manage_token` |
| POST | `/appointments/cancel` | Cancel with `manage_token` |

### Response envelope

```json
{ "success": true, "data": { }, "error": null }
```

```json
{ "success": false, "data": null, "error": { "code": "SLOT_UNAVAILABLE", "message": "...", "details": { } } }
```

### Book an appointment

```bash
curl -X POST http://localhost:5678/webhook/clinic/appointments \
  -H "Content-Type: application/json" \
  -H "X-Clinic-Key: $CLINIC_API_KEY" \
  -d '{
    "idempotency_key": "7f3c2a9e-1b4d-4c8e-9a21-5d6e7f8a9b01",
    "patient": {
      "full_name": "Mona Adel",
      "phone": "+201001234567",
      "email": "mona.test@example.com"
    },
    "doctor_id": 3,
    "start_at": "2026-12-20T17:00:00+02:00"
  }'
```

Success (`201`):

```json
{
  "success": true,
  "data": {
    "appointment_id": 125,
    "status": "confirmed",
    "doctor_id": 3,
    "start_at": "2026-12-20T17:00:00+02:00",
    "end_at": "2026-12-20T17:30:00+02:00",
    "is_duplicate": false
  },
  "error": null
}
```

The `manage_token` is **never** returned by the API. It is only sent to the patient inside the confirmation email.

### Reschedule / cancel

```json
POST /appointments/reschedule
{ "manage_token": "<32 chars>", "new_start_at": "2026-12-21T17:30:00+02:00" }

POST /appointments/cancel
{ "manage_token": "<32 chars>", "reason": "Travelling" }
```

### Status codes and error codes

| HTTP | `error.code` | Meaning |
|------|--------------|---------|
| 200 | none | Success (or duplicate request) |
| 201 | none | New booking created |
| 400 | `ERROR_VALIDATION` | Missing or invalid fields |
| 403 | none | Missing or wrong API key |
| 404 | `NOT_FOUND` | Doctor or appointment not found (or wrong token) |
| 409 | `SLOT_UNAVAILABLE` | Slot already booked (response includes `details.alternatives`) |
| 422 | `PAST_TIME`, `OUTSIDE_WORKING_HOURS`, `DOCTOR_INACTIVE`, `INVALID_STATUS_TRANSITION` | Business rule violated |
| 429 | `RATE_LIMITED` | Phone-number limit reached |
| 500 | `DATABASE_ERROR`, `INTERNAL_ERROR` | Server-side problem |

### Business rules

- Slots must sit on the doctor's grid (e.g. every 30 minutes from the start of the shift)
- Phone numbers must be Egyptian E.164: `+20` followed by `10`, `11`, `12` or `15` and 8 digits
- `start_at` must include a timezone offset
- Max **3 upcoming confirmed** appointments and **5 bookings per hour** per phone number
- An existing patient record is never overwritten by a new booking
- Reschedule and cancel links stop working once the appointment time has started
- Token lookup ignores appointments older than 7 days

---

## Database

8 tables, created by the SQL files in `/sql`:

| Table | Purpose |
|-------|---------|
| `patients` | Patients, identified by unique phone |
| `doctors` | Doctors, specialty, consultation duration, calendar id |
| `doctor_schedules` | Weekly working hours (0 = Sunday), clinic time |
| `doctor_time_off` | Vacations (bookings blocked) |
| `appointments` | Bookings, status, `manage_token`, calendar sync state, exclusion constraint |
| `appointment_events` | Append-only audit log (update/delete blocked by trigger) |
| `notifications` | Email outbox with `dedup_key` and `sending` claim state |
| `error_log` | Sanitized workflow errors |

SQL files (run in this order): `01_tables.sql`, `02_functions.sql`, `03_security.sql`, `04_seed.sql`, `05_tests.sql`. Optional: `00_reset.sql` (destructive, locked by a confirmation phrase).

Key functions: `book_appointment`, `reschedule_appointment`, `cancel_appointment`, `check_slot_rules`, `queue_due_reminders`, `queue_doctor_agendas`, `claim_notifications` (uses `FOR UPDATE SKIP LOCKED`), plus the `v_notification_outbox` view.

---

## Getting Started

### Prerequisites

- Docker and Docker Compose
- A Supabase project (disable **Enable Data API** when creating it)
- A Gmail account with an App Password (2-Step Verification on)
- A Telegram bot (via BotFather) and a group chat
- Optional: a Google Cloud project with the Calendar API enabled

### 1. Set up the database

1. In the Supabase SQL Editor run `01_tables.sql`, then `02_functions.sql`.
2. Open `03_security.sql` and set `v_password` to a strong password (16+ characters). The script refuses to run with the placeholder. **Do not commit the password.** Run it, then clear the SQL Editor history.
3. Run `04_seed.sql` (change the doctor emails to yours), then run `05_tests.sql` statement by statement and compare with the expected results.

### 2. Run n8n

```yaml
services:
  n8n:
    image: docker.n8n.io/n8nio/n8n:<VERSION>   # pin a version, do not use latest
    restart: unless-stopped
    ports:
      - 5678:5678
    environment:
      - GENERIC_TIMEZONE=Africa/Cairo
      - TZ=Africa/Cairo
      - WEBHOOK_URL=http://localhost:5678/
      - N8N_SECURE_COOKIE=false   # local development only
    volumes:
      - n8n_data:/home/node/.n8n
volumes:
  n8n_data:
```

```bash
docker compose up -d
```

Open `http://localhost:5678` and create the owner account.

### 3. Create credentials (exact names)

| Name | Type | Notes |
|------|------|-------|
| `Clinic Postgres` | Postgres | Supabase **Session pooler**, user `n8n_user.<PROJECT_REF>`, SSL required |
| `Clinic SMTP` | SMTP | `smtp.gmail.com`, port 465, SSL on, Gmail App Password |
| `Clinic Telegram` | Telegram API | Bot token |
| `Clinic API Key` | Header Auth | Name `X-Clinic-Key`, value: long random string (32+ chars) |
| `Clinic Google Calendar` | Google Calendar OAuth2 | Optional |

### 4. Import the workflows

1. Import every JSON from `/workflows`.
2. In each node that uses a credential, select the credential with the matching name (including the 5 webhooks in WF01).
3. In every **Execute Workflow** node, re-select the target workflow from the list (IDs change on import).
4. In each workflow's Settings: Timezone = `Africa/Cairo`, Error Workflow = `WF07_Error_Handler` (except WF07 itself).
5. Activate the workflows.

### 5. Smoke test

```bash
curl -H "X-Clinic-Key: $CLINIC_API_KEY" http://localhost:5678/webhook/clinic/doctors
```

You should get the list of seeded doctors. Without the header you should get `403`.

---

## Testing

- **SQL**: `05_tests.sql` covers booking, duplicates, slot conflicts, working hours, past time, unknown doctor, reschedule, cancel, invalid transitions, patient-record protection, rate limits and expired links.
- **API**: Postman collection with 14 requests (variables `base`, `idem`, `api_key`), each with tests for status, envelope shape and "no `manage_token` leaked".
- **Race condition**: fire two simultaneous bookings for the same slot with different keys. Exactly one `201` and one `409`.
- **End to end**: a 26-case plan covering booking, emails, retries, reminders, error alerts, DST dates, calendar failure and the booking form.

---

## Security

- Every webhook requires the `X-Clinic-Key` header
- `n8n_user` has minimal grants, max 20 connections, 10s statement timeout, no `CREATE` on schema
- Row Level Security enabled on all tables, public Supabase roles revoked
- `manage_token` is removed from API responses and sanitized out of logs and Telegram alerts
- Errors are scrubbed of emails, phones, UUIDs and tokens before storage
- Never commit passwords, tokens or API keys. Use n8n credentials only

**Before real production use:**

- Serve n8n over **HTTPS** and remove `N8N_SECURE_COOKIE=false`
- Set `allowedOrigins` on the webhooks to your real site
- Limit request size (`N8N_PAYLOAD_SIZE_MAX`)
- Never expose the API key in a public web page: call the API from a backend/proxy
- Put the public booking form behind a CAPTCHA or a rate-limiting proxy (it has no login and emails are not verified)
- Delete any temporary test workflows

---

## Repository Structure

```
.
├── README.md
├── sql/
│   ├── 00_reset.sql        (optional, destructive)
│   ├── 01_tables.sql
│   ├── 02_functions.sql
│   ├── 03_security.sql     (set your own password locally, never commit it)
│   ├── 04_seed.sql
│   └── 05_tests.sql
├── workflows/              (n8n JSON exports)
├── postman/                (collection)
└── docs/                   (implementation guide, diagrams)
```

---

## Demo

- Video: _link coming soon_
- Web page: _link coming soon_

---

## Team

| Member | Responsibility |
|--------|----------------|
| Member 1 | `WF01_API_Entry`, integration |
| Member 2 | Database, `WF02` |
| Member 3 | `WF03_Availability` |
| Member 4 | `WF04_Appointment_Management`, calendar sync |
| Member 5 | `WF05_Notifications`, booking form |
| Member 6 | `WF06_Reminders`, `WF07_Error_Handler`, test plan |

_Replace with real names and links._

---

## License

Add a license (for example MIT) or state that the project is for educational use.
