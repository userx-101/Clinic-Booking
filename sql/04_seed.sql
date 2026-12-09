-- 04_seed.sql  (Member 2) - fake data. Change the emails to yours so messages reach you.
insert into doctors (doctor_name, specialty, consultation_duration_minutes, email) values
 ('Dr. Sara Hassan',  'General Medicine', 20, 'dr.sara.test@example.com'),
 ('Dr. Omar Fathy',   'Pediatrics',       30, 'dr.omar.test@example.com'),
 ('Dr. Karim Nabil',  'Dermatology',      30, 'dr.karim.test@example.com'),  -- doctor_id = 3 like the examples
 ('Dr. Mariam Adel',  'Dentistry',        45, 'dr.mariam.test@example.com');

-- Sunday to Thursday (0..4)
insert into doctor_schedules (doctor_id, day_of_week, start_time, end_time)
select d.doctor_id, g.dow, v.st, v.et
from doctors d
join (values
  ('Dr. Sara Hassan',  '09:00'::time, '14:00'::time),
  ('Dr. Omar Fathy',   '12:00'::time, '18:00'::time),
  ('Dr. Karim Nabil',  '16:00'::time, '20:00'::time),
  ('Dr. Mariam Adel',  '10:00'::time, '16:00'::time)
) as v(name, st, et) on v.name = d.doctor_name
cross join generate_series(0, 4) as g(dow);

-- test vacation
insert into doctor_time_off (doctor_id, start_at, end_at, reason)
select doctor_id, '2026-12-27T00:00:00+02:00', '2026-12-29T00:00:00+02:00', 'Vacation (seed)'
from doctors where doctor_name = 'Dr. Sara Hassan';

insert into patients (full_name, phone, email) values
 ('Mona Adel',    '+201001234567', 'mona.test@example.com'),
 ('Omar Saeed',   '+201112345678', 'omar.test@example.com'),
 ('Hana Youssef', '+201223456789', 'hana.test@example.com'),
 ('Ali Mostafa',  '+201512345678', 'ali.test@example.com');
