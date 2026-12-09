# Clinic Booking Management System

A clinic appointment system built with **n8n** and **PostgreSQL (Supabase)**, with a bilingual (Arabic / English) website on GitHub Pages. Patients pick a doctor, see the **real free time slots**, book, and later reschedule or cancel with the booking code from their email. The system sends confirmation emails and reminders, syncs with Google Calendar, and reports errors to Telegram.

The booking rules (no double booking, working hours, limits per phone number) live in the **database**, so they hold even under concurrent requests. n8n orchestrates the API, emails, schedules and monitoring.

> Capstone project. All data in this repository and in the demo is fake test data.

**Live site:** https://userx-101.github.io/Clinic-Booking/
When the API is offline, the site switches to **sample mode** and says so.

---

## Problem and solution

| Problem | Solution |
|---------|----------|
| Patients call or message to book, and staff answer the same questions all day. | Live free slots by doctor and date, in Cairo time, with 24/7 self-service booking. |
| Two people can end up with the same slot when requests arrive together. | A PostgreSQL exclusion constraint makes double booking impossible, even under concurrent requests. |
| Patients forget appointments, so slots are wasted. | Bilingual confirmation and 24-hour reminder emails, sent once with retries. |
| Changing or cancelling needs another phone call. | A booking code in the email lets patients check their booking, pick a new time or cancel by themselves. |
| A public website with an API key inside it can be abused by anyone. | A Cloudflare Worker holds the key, only known routes are allowed, and per-phone limits stop abuse. |
| A failing service (calendar, email, database) can break a booking or go unnoticed. | Calendar sync is fire-and-forget, emails retry, and sanitized errors go to a database table and Telegram. |

---

## Features

- **Secured REST API**: 6 endpoints protected by an API key (`X-Clinic-Key`). The browser never sees the key, because the website talks to a **Cloudflare Worker proxy** that holds it as an encrypted secret and adds it server-side (see [Security](#security)).
- **No double booking**: a PostgreSQL exclusion constraint guarantees a doctor cannot have two overlapping confirmed appointments
- **Idempotent booking**: re-sending the same request returns the same booking (`is_duplicate: true`)
- **Duplicate-booking message**: if the same phone number already holds the same slot with the same doctor, the API answers `409 ALREADY_BOOKED` ("You already have a booking at this time") instead of the generic "slot taken" message
- **Live availability**: free slots by doctor and date, split by consultation length, in Cairo time (DST-safe)
- **Alternative slots** offered automatically when a requested time was just taken
- **Manage with a booking code**: the code (`manage_token`) is returned **once**, in the response of a new booking (so the page can show it right away), and it is also sent in the confirmation, reschedule and reminder emails. It is never returned by lookup, reschedule, cancel or a repeated (duplicate) booking request. The patient enters it, the system checks it and shows the doctor and current time, then the patient picks a new date and one of the real free slots, or cancels with an optional reason.
- **Manage from the page**: the "Try it here" panel on the home page has **Book** and **Manage booking** tabs, so a patient can book and cancel without leaving the site. Rescheduling opens the full manage page.
- **Bilingual emails** (confirmation, reschedule, cancellation, 24h reminder, doctor daily agenda) with retries and no duplicate sends. Dates are written in full (for example `Sunday, 20 December 2026 - 04:30 PM`), Latin text inside Arabic is isolated so punctuation stays in place, and the booking code box appears in the confirmation, reschedule and reminder emails (not in the cancellation or doctor agenda).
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
    OUT --> WF05[WF05 Notifications] --> MAIL[Gmail API]
    ERR[WF07 Error Handler] --> DB
    ERR --> TG[Telegram]
```

### Workflows (`workflows/`)

| Workflow | Purpose |
|----------|---------|
| `WF01_API_Entry` | Single entry point: 6 webhooks, API key check, validation, routing, HTTP status mapping |
| `WF02_Sub_Get_Doctors`, `WF02_Sub_Get_Appointment_By_Token` | Read-only lookups (the second one powers `POST /appointments/lookup`) |
| `WF03_Availability` | Free slots for a doctor and date |
| `WF04_Appointment_Management` | Book / reschedule / cancel, error translation, alternative slots |
| `WF04_Sub_Sync_Calendar` | Google Calendar create / update / delete |
| `WF05_Notifications` | Sends emails from the outbox every minute |
| `WF05_Booking_Page` | n8n-served booking pages (doctor, time, confirmation) |
| `WF06_Reminders` | 24h reminders (every 15 min) and doctor agendas (07:00 Cairo) |
| `WF07_Error_Handler` | Logs errors and alerts Telegram |

### Tech stack

n8n (Docker) · PostgreSQL on Supabase · Cloudflare Workers · GitHub Pages · ngrok · Gmail API (OAuth2) · Google Calendar API · Telegram Bot API · Luxon for timezone handling (`Africa/Cairo`)

---

## Security

The site is public, so the API key can never be placed in it. Protection is layered:

| Layer | What it does |
|-------|--------------|
| **Cloudflare Worker** (`cloudflare/worker.js`) | Holds the API key as an encrypted secret. Allows only the site's origin, only the 6 known routes and methods, rejects bodies over 4 KB and non-JSON bodies. Everything else gets 403 / 404. The Worker does not log request bodies. |
| **ngrok traffic policy** | Only `/webhook/clinic*` paths are reachable through the public tunnel, so the n8n editor and other endpoints are not exposed. |
| **n8n webhooks** | All 6 API webhooks require Header Auth (`X-Clinic-Key`) and return 403 without it. Input is validated in WF01 and again in the database. |
| **Database** | Row Level Security on every table, a least-privilege `n8n_user` (no `CREATE`, 20 connections, 10 s query timeout), Supabase Data API disabled, append-only audit log. |
| **Abuse limits** | Max 3 upcoming confirmed appointments and 5 bookings per hour per phone number (`RATE_LIMITED`, HTTP 429). |
| **Data protection** | An existing patient record is never overwritten by a new booking. `manage_token` is returned only in the response of a new booking and in the patient's emails (confirmation, reschedule, reminder); lookup, reschedule, cancel and duplicate requests never return it, and WF01 strips it from every other route as a last guard. It is never written to logs or to the audit events. The booking code is 32 random characters. Reschedule and cancel stop working once the appointment starts, and the lookup ignores bookings older than 7 days. The lookup returns the doctor, specialty, time, status and patient name, never the email, phone or code. Error logs are scrubbed of emails, phones and tokens. |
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
| POST | `/appointments/lookup` | Check a booking with `manage_token`: returns doctor, specialty, time and status |
| POST | `/appointments/reschedule` | Reschedule with `manage_token` |
| POST | `/appointments/cancel` | Cancel with `manage_token` |

A successful new booking returns `201` with the booking code. A repeated request with the same `idempotency_key` returns `200` with `is_duplicate: true` and **no** code:

```json
{ "success": true, "error": null,
  "data": { "appointment_id": 125, "status": "confirmed", "doctor_id": 3,
            "start_at": "2026-12-20T17:00:00+02:00", "end_at": "2026-12-20T17:30:00+02:00",
            "is_duplicate": false, "manage_token": "<32-character code>" } }
```

```bash
curl -X POST "$BASE/appointments" \
  -H "Content-Type: application/json" -H "X-Clinic-Key: $CLINIC_API_KEY" \
  -d '{"idempotency_key":"7f3c2a9e-1b4d-4c8e-9a21-5d6e7f8a9b01",
       "patient":{"full_name":"Mona Adel","phone":"+201001234567","email":"mona.test@example.com"},
       "doctor_id":3,"start_at":"2026-12-20T17:00:00+02:00"}'
```

Lookup example (the code comes from the confirmation email):

```bash
curl -X POST "$BASE/appointments/lookup" \
  -H "Content-Type: application/json" -H "X-Clinic-Key: $CLINIC_API_KEY" \
  -d '{"manage_token":"<32-character code>"}'
```

All responses use one envelope: `{ "success": true|false, "data": ..., "error": null | { "code", "message", "details" } }`

| HTTP | `error.code` | Meaning |
|------|--------------|---------|
| 200 / 201 | none | Success / new booking created |
| 400 | `ERROR_VALIDATION` | Missing or invalid fields |
| 403 | none | Missing or wrong API key (or origin not allowed at the Worker) |
| 404 | `NOT_FOUND` | Doctor or booking not found (also: code unknown, or booking older than 7 days for lookup) |
| 409 | `SLOT_UNAVAILABLE` | Slot taken (response includes `details.alternatives`) |
| 409 | `ALREADY_BOOKED` | The same phone number already has a confirmed booking at this exact time with this doctor |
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
Run n8n in Docker with `GENERIC_TIMEZONE=Africa/Cairo`, create the credentials below, import every file in `workflows/`, then re-select the target workflow in each Execute Workflow node (IDs change on import). In `WF01_API_Entry`, select the `Clinic API Key` credential on all 6 webhooks. Set each workflow's Timezone to `Africa/Cairo` and Error Workflow to `WF07_Error_Handler`, then publish. In `WF04_Appointment_Management` (`Map Result to Envelope`) `ALREADY_BOOKED` must be in `CODE_MAP`, and in `WF01_API_Entry` (`Format HTTP Response`) it must map to 409. If you re-import `WF01_API_Entry`, deactivate the old copy first, because both would use the same webhook paths.

| Credential | Type |
|------------|------|
| Postgres (`n8n_user`) | Postgres, Supabase Session pooler |
| Gmail | Gmail OAuth2 (Google Cloud client) |
| Telegram | Bot token |
| API key | Header Auth, header name `X-Clinic-Key` |
| Google Calendar | OAuth2 (optional) |

### 3. Cloudflare Worker
Create a Worker from `cloudflare/worker.js`, set `ORIGIN` and `UP`, add the secret `CLINIC_API_KEY` (same value as the n8n API key), and deploy. The `ROUTES` list must contain all 6 routes, including `POST /appointments/lookup`. If you change the ngrok URL, update `UP` and deploy again.

### 4. Website
Open `docs/index.html` and `docs/manage.html` and set `API` in the `CFG` block to your Worker URL in **both** files. Keep `KEY` empty. Enable **Settings → Pages → `main` / `/docs`**. In `WF05_Notifications`, set `MANAGE_BASE_URL` in the `Build Email` node to your `manage.html` address, for example `https://userx-101.github.io/Clinic-Booking/manage.html`. The code adds `?token=` itself.

---

## Testing

- **Database:** `sql/05_tests.sql` covers booking, duplicates, slot conflicts, working hours, past times, unknown doctor, reschedule, cancel, invalid transitions, patient-record protection, rate limits and expired links.
- **Concurrency:** send two bookings for the same slot at the same moment with different keys. Exactly one succeeds (201) and the other gets 409.
- **Duplicate booking:** book a slot, then book the same phone, doctor and time again with a new `idempotency_key`. Expect `409 ALREADY_BOOKED`. The same key again returns `200` with `is_duplicate: true` and no `manage_token`.
- **Booking code:** a new booking returns `manage_token`; reschedule, cancel and lookup responses must not contain it. In the Postman test `no manage_token leaked`, skip `POST /appointments`.
- **Emails:** the code box appears in the confirmation, reschedule and reminder emails and not in the cancellation email.
- **Lookup:** call `POST /appointments/lookup` with a real code. Expect 200 with the doctor and time. A wrong code returns 404 `NOT_FOUND`, and a malformed code returns 400 `ERROR_VALIDATION`.
- **End to end:** book from the website, check the email arrives within a minute, open the link or paste the code in the Manage tab, check the booking, reschedule, cancel, and confirm the reminder and error alerts.
- **Reset test data (test database only):** `truncate appointments, appointment_events, notifications restart identity cascade;` clears bookings, events and notifications and restarts the numbering. Doctors, schedules and patients are kept (a patient record is never overwritten, so the old name and email are reused for the same phone). To clear patients too: `truncate patients restart identity cascade;`.

---

## Demo

- Video: _add link_
- Website: https://userx-101.github.io/Clinic-Booking/

## Team

**Automate & Elevate team**

| # | Member | Role |
|---|--------|------|
| 1 | AbdAllah Hamdy | Team Leader |
| 2 | Seif aldeen Mohamed | Team Member |
| 3 | Mahmoud Saad | Team Member |
| 4 | Omar Hadidi | Team Member |
| 5 | Ahmed Shaheen | Team Member |
| 6 | Ahmed Hatem | Team Member |

## License

Free for learning, study and personal, non-commercial use.
For commercial or enterprise use, please contact: abdallahahmedhamdy101@gmail.com

All data in this repository is fake test data.
