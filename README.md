# Clinic Booking System

A clinic appointment system built with **n8n** and **PostgreSQL (Supabase)**, with a bilingual (Arabic / English) website on GitHub Pages. Patients pick a doctor, see the **real free time slots**, book, and later reschedule or cancel from a private link. The system sends confirmation emails and reminders, syncs with Google Calendar, and reports errors to Telegram.

The booking rules (no double booking, working hours, limits per phone number) live in the **database**, so they hold even under concurrent requests. n8n orchestrates the API, emails, schedules and monitoring.

> Capstone project. All data in this repository and in the demo is fake test data.

**Live site:** https://userx-101.github.io/Clinic-Booking/
The booking backend runs on the author's machine (n8n, exposed through ngrok). When it is offline, the site switches to **sample mode** and says so.

---

## Features

- **Secured REST API**: 5 endpoints protected by an API key (`X-Clinic-Key`). The browser never sees the key, because the website talks to a **Cloudflare Worker proxy** that holds it as an encrypted secret and adds it server-side (see [Security](#security)).
- **No double booking**: a PostgreSQL exclusion constraint guarantees a doctor cannot have two overlapping confirmed appointments
- **Idempotent booking**: re-sending the same request returns the same booking (`is_duplicate: true`)
- **Live availability**: free slots by doctor and date, split by consultation length, in Cairo time (DST-safe)
- **Alternative slots** offered automatically when a requested time was just taken
- **Reschedule and cancel** through a private `manage_token` link that is only sent by email and never appears in API responses
- **Bilingual emails** (confirmation, reschedule, cancellation, 24h reminder, doctor daily agenda) with retries and no duplicate sends
- **Google Calendar sync** as a fire-and-forget sub-workflow: a calendar failure never breaks a booking
- **Central error handling**: sanitized errors go to a database table and a Telegram group
- **Two front ends**: the GitHub Pages website (live booking panel and manage page) and an n8n-served booking page styled to match

---

## Architecture

```mermaid
flowchart LR
    U[Visitor] --> GP[GitHub Pages site]
    GP -->|HTTPS, no key| CW[Cloudflare Worker proxy]
    CW -->|adds X-Clinic-Key| NG[ngrok tunnel + traffic policy]
    NG --> WF01[WF01 API Entry]
    WF01 --> WF02[WF02 Lookups]
    WF01 --> WF03[WF03 Availability]
    WF01 --> WF04[WF04 Appointment Management]
    WF05P[WF05 Booking Page] --> WF04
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

### Workflows (`workflows/`)

| Workflow | Purpose |
|----------|---------|
| `WF01_API_Entry` | Single entry point: 5 webhooks, API key check, validation, routing, HTTP status mapping |
| `WF02_Sub_Get_Doctors`, `WF02_Sub_Get_Appointment_By_Token` | Read-only lookups |
| `WF03_Availability` | Free slots for a doctor and date |
| `WF04_Appointment_Management` | Book / reschedule / cancel, error translation, alternative slots |
| `WF04_Sub_Sync_Calendar` | Google Calendar create / update / delete |
| `WF05_Notifications` | Sends emails from the outbox every minute |
| `WF05_Booking_Page` | n8n-served booking pages (doctor, time, confirmation) |
| `WF06_Reminders` | 24h reminders (every 15 min) and doctor agendas (07:00 Cairo) |
| `WF07_Error_Handler` | Logs errors and alerts Telegram |

### Tech stack

n8n (Docker) · PostgreSQL on Supabase · Cloudflare Workers · GitHub Pages · ngrok · SMTP (Gmail) · Google Calendar API · Telegram Bot API · Luxon for timezone handling (`Africa/Cairo`)

---

## Security

The site is public, so the API key can never be placed in it. Protection is layered:

| Layer | What it does |
|-------|--------------|
| **Cloudflare Worker** (`cloudflare/worker.js`) | Holds the API key as an encrypted secret. Allows only the site's origin, only the 5 known routes and methods, rejects bodies over 4 KB and non-JSON bodies. Everything else gets 403 / 404. |
| **ngrok traffic policy** | Only `/webhook/clinic*` paths are reachable through the public tunnel, so the n8n editor and other endpoints are not exposed. |
| **n8n webhooks** | All 5 API webhooks require Header Auth (`X-Clinic-Key`) and return 403 without it. Input is validated in WF01 and again in the database. |
| **Database** | Row Level Security on every table, a least-privilege `n8n_user` (no `CREATE`, 20 connections, 10 s query timeout), Supabase Data API disabled, append-only audit log. |
| **Abuse limits** | Max 3 upcoming confirmed appointments and 5 bookings per hour per phone number (`RATE_LIMITED`, HTTP 429). |
| **Data protection** | An existing patient record is never overwritten by a new booking. `manage_token` is never returned by the API or written to logs. Reschedule and cancel links stop working once the appointment starts. Error logs are scrubbed of emails, phones and tokens. |
| **Repository** | No passwords, tokens or keys are committed. Credentials are referenced by name only. `03_security.sql` ships with a placeholder password. |

**Known limits (demo scope):** the Origin check only stops other websites in browsers, it is not authentication. Abuse from many different phone numbers is limited only by the per-phone rules. For real use, add a CAPTCHA (for example Cloudflare Turnstile) and email verification, host n8n on a server with a stable HTTPS domain instead of a laptop tunnel, and add rate limiting at the proxy.

---

## API reference

The website calls the Worker URL. Developers can call n8n directly with the key (Postman, curl).

Base path: `<n8n or ngrok domain>/webhook/clinic` · Required header: `X-Clinic-Key: <key>`

| Method | Path | Description |
|--------|------|-------------|
| GET | `/doctors` | List active doctors |
| GET | `/availability?doctor_id=3&date=2026-12-20&limit=10` | Free slots (`limit` 1 to 50) |
| POST | `/appointments` | Book an appointment |
| POST | `/appointments/reschedule` | Reschedule with `manage_token` |
| POST | `/appointments/cancel` | Cancel with `manage_token` |

```bash
curl -X POST "$BASE/appointments" \
  -H "Content-Type: application/json" -H "X-Clinic-Key: $CLINIC_API_KEY" \
  -d '{"idempotency_key":"7f3c2a9e-1b4d-4c8e-9a21-5d6e7f8a9b01",
       "patient":{"full_name":"Mona Adel","phone":"+201001234567","email":"mona.test@example.com"},
       "doctor_id":3,"start_at":"2026-12-20T17:00:00+02:00"}'
```

All responses use one envelope: `{ "success": true|false, "data": ..., "error": null | { "code", "message", "details" } }`

| HTTP | `error.code` | Meaning |
|------|--------------|---------|
| 200 / 201 | none | Success / new booking created |
| 400 | `ERROR_VALIDATION` | Missing or invalid fields |
| 403 | none | Missing or wrong API key |
| 404 | `NOT_FOUND` | Doctor or booking not found |
| 409 | `SLOT_UNAVAILABLE` | Slot taken (response includes `details.alternatives`) |
| 422 | `PAST_TIME`, `OUTSIDE_WORKING_HOURS`, `DOCTOR_INACTIVE`, `INVALID_STATUS_TRANSITION` | Business rule violated |
| 429 | `RATE_LIMITED` | Phone-number limit reached |
| 500 | `DATABASE_ERROR`, `INTERNAL_ERROR` | Server-side problem |

---

## Repository structure

```
.
├── README.md
├── docs/          website served by GitHub Pages (index.html, manage.html)
├── workflows/     n8n workflow exports (secrets removed)
├── sql/           database: tables, functions, security, seed, tests
└── cloudflare/    worker.js: the API-key proxy
```

---

## Getting started

### 1. Database
In the Supabase SQL Editor run, in order: `sql/01_tables.sql`, `02_functions.sql`, `03_security.sql`, `04_seed.sql`, then `05_tests.sql` statement by statement. In `03_security.sql` set `v_password` to your own strong password (16+ characters) first, and never commit it.

### 2. n8n
Run n8n in Docker with `GENERIC_TIMEZONE=Africa/Cairo`, create the credentials below, import every file in `workflows/`, then re-select the target workflow in each Execute Workflow node (IDs change on import). Set each workflow's Timezone to `Africa/Cairo` and Error Workflow to `WF07_Error_Handler`, then publish.

| Credential | Type |
|------------|------|
| Postgres (`n8n_user`) | Postgres, Supabase Session pooler |
| SMTP | Gmail App Password |
| Telegram | Bot token |
| API key | Header Auth, header name `X-Clinic-Key` |
| Google Calendar | OAuth2 (optional) |

### 3. Cloudflare Worker
Create a Worker from `cloudflare/worker.js`, set `ORIGIN` and `UP`, add the secret `CLINIC_API_KEY` (same value as the n8n API key), and deploy.

### 4. Website
Open `docs/index.html` and `docs/manage.html` and set `API` in the `CFG` block to your Worker URL. Keep `KEY` empty. Enable **Settings → Pages → `main` / `/docs`**. In `WF05_Notifications`, set `MANAGE_BASE_URL` to your `manage.html` address.

---

## Testing

- **Database:** `sql/05_tests.sql` covers booking, duplicates, slot conflicts, working hours, past times, unknown doctor, reschedule, cancel, invalid transitions, patient-record protection, rate limits and expired links.
- **Concurrency:** send two bookings for the same slot at the same moment with different keys. Exactly one succeeds (201) and the other gets 409.
- **End to end:** book from the website, check the email arrives within a minute, open the link, reschedule, cancel, and confirm the reminder and error alerts.

---

## Demo

- Video: _add link_
- Website: https://userx-101.github.io/Clinic-Booking/

## Team

| Member | Responsibility |
|--------|----------------|
| _Name_ | _Role_ |

_Add the real names, roles and the course name._

## License

_Add a license (for example MIT) or state that the project is for educational use._
