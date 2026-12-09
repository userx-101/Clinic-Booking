-- 05_tests.sql  (Member 2) - run each statement on its own and compare with the expected result.
-- If the dates are in the past, change them to a future SUNDAY-THURSDAY date.

-- 1) normal booking -> ok:true, is_duplicate:false
select book_appointment('Test One', '+201001234567', 'test1@example.com', 3,
  '2026-12-20T17:00:00+02:00', '11111111-1111-4111-8111-111111111111', 'api');
-- 2) same key -> same booking, is_duplicate:true
select book_appointment('Test One', '+201001234567', 'test1@example.com', 3,
  '2026-12-20T17:00:00+02:00', '11111111-1111-4111-8111-111111111111', 'api');
-- 3) same slot, new key -> SLOT_UNAVAILABLE
select book_appointment('Test Two', '+201112345678', 'test2@example.com', 3,
  '2026-12-20T17:00:00+02:00', '22222222-2222-4222-8222-222222222222', 'api');
-- 4) outside working hours -> OUTSIDE_WORKING_HOURS
select book_appointment('Test Two', '+201112345678', 'test2@example.com', 3,
  '2026-12-20T09:00:00+02:00', '33333333-3333-4333-8333-333333333333', 'api');
-- 5) past time -> PAST_TIME
select book_appointment('Test Two', '+201112345678', 'test2@example.com', 3,
  '2020-01-05T17:00:00+02:00', '44444444-4444-4444-8444-444444444444', 'api');
-- 6) unknown doctor -> NOT_FOUND
select book_appointment('Test Two', '+201112345678', 'test2@example.com', 999,
  '2026-12-20T17:00:00+02:00', '55555555-5555-4555-8555-555555555555', 'api');
-- 7) reschedule -> ok:true, same appointment_id
select reschedule_appointment((select manage_token from appointments
  where idempotency_key = '11111111-1111-4111-8111-111111111111'), '2026-12-21T17:30:00+02:00');
-- 8) cancel -> ok:true, status:cancelled
select cancel_appointment((select manage_token from appointments
  where idempotency_key = '11111111-1111-4111-8111-111111111111'), 'Travelling');
-- 9) cancel again, or reschedule after cancel -> INVALID_STATUS_TRANSITION
select cancel_appointment((select manage_token from appointments
  where idempotency_key = '11111111-1111-4111-8111-111111111111'), 'again');
-- 10) wrong token -> NOT_FOUND
select cancel_appointment('wrong-token', null);
-- 11) notifications: confirmation (cancelled) + reschedule (cancelled) + cancellation (pending)
select notification_type, status, dedup_key from notifications order by notification_id;
-- 12) scheduled functions (return number of rows added)
select queue_due_reminders();
select queue_doctor_agendas('2026-12-20');
-- 13) real double-booking: open two SQL editor tabs, book the same slot with two different keys
--     at the same time - only one must succeed.
-- 13b) patient record is NOT overwritten: book again with the same phone but another name/email,
--      then check - the name must still be 'Test One'.
select book_appointment('Hacker Name', '+201001234567', 'attacker@example.com', 3,
  '2026-12-22T17:00:00+02:00', '66666666-6666-4666-8666-666666666666', 'api');
select full_name, email from patients where phone = '+201001234567';   -- expect: Test One / test1@example.com
-- 13c) rate limit: a 4th upcoming confirmed appointment for the same phone -> RATE_LIMITED
--      (run 13b-style bookings for 2026-12-23 and 2026-12-24 with new keys, then a 4th for 2026-12-27)
-- 13d) expired link: after an appointment's start time, cancel/reschedule return INVALID_STATUS_TRANSITION
-- 14) clean test data (appointment_events blocks DELETE, so use TRUNCATE).
--     DESTRUCTIVE: it is commented out on purpose. Remove the leading '-- ' only on a TEST database.
-- truncate appointments, appointment_events, notifications restart identity cascade;
