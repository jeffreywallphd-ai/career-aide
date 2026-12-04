-- End-to-end scenario against the local test database (run via test/run.sh).
-- Lines starting with "EXPECT ERROR" should be followed by an ERROR line.
\set QUIET on
\pset tuples_only on
\pset format unaligned

-- ---------- setup as superuser
insert into public.staff_emails values ('staff@mtu.edu');
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-00000000000a', 'staff@mtu.edu'),
  ('00000000-0000-0000-0000-0000000000a1', 'alice.smith@mtu.edu'),
  ('00000000-0000-0000-0000-0000000000b0', 'bob@mtu.edu'),
  ('00000000-0000-0000-0000-0000000000c0', 'carol@mtu.edu'),
  ('00000000-0000-0000-0000-0000000000d0', 'recruiter@cat.com');
\echo == profiles created by trigger
select email || ' -> ' || role from public.profiles order by email;
select set_config('test.tok_b03', (select sign_token from public.booth_secrets where code = 'B03'), false);
select set_config('test.tok_ent', (select entrance_token from public.fair_secrets), false);
\echo

-- ---------- anonymous visitor
set role anon;
\echo == anon: bundle has 372 employers, 132 majors, jobs, fair clock
select jsonb_object_keys(fair_bundle()) order by 1;
select (select count(*) from jsonb_object_keys(fair_bundle()->'emp')) || ' employers, ' ||
       jsonb_array_length(fair_bundle()->'majors') || ' majors, now=' || (fair_bundle()->'fair'->>'now') ||
       ', startHour=' || (fair_bundle()->'fair'->>'startHour');
\echo == anon can read booths table, not secrets or profiles
select count(*) || ' booths visible' from public.booths;
\echo == anon reading booth_secrets returns no rows (expect 0)
select count(*) from public.booth_secrets;
select count(*) || ' profiles visible (expect 0)' from public.profiles;
\echo EXPECT ERROR (anon cannot book)
select book_pass('A15', 45);
reset role;

-- ---------- alice books
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', false);
\echo == alice my_state
select my_state()->'profile'->>'role', my_state()->'profile'->>'name';
\echo == alice books A15 @45, A01 @60, B03 @75
select jsonb_array_length(book_pass('A15', 45)->'passes');
select jsonb_array_length(book_pass('A01', 60)->'passes');
select jsonb_array_length(book_pass('B03', 75)->'passes');
\echo EXPECT ERROR (4th active pass)
select book_pass('A05', 90);
\echo EXPECT ERROR (window in the past; clock is 30)
select book_pass('A05', 30);
\echo EXPECT ERROR (direct insert blocked)
insert into public.passes (student_id, booth_code, start_min) values (auth.uid(), 'A05', 120);
\echo == alice cancels A01
select jsonb_array_length(cancel_pass((select id from public.passes where booth_code = 'A01' and student_id = auth.uid()))->'passes');
\echo EXPECT ERROR (window clash)
select book_pass('A05', 45);
\echo EXPECT ERROR (already holds A15)
select book_pass('A15', 105);
reset role;

-- ---------- capacity: B03 @75 has 2 spots (alice has one)
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b0', false);
\echo == bob takes the second B03 @75 spot
select jsonb_array_length(book_pass('B03', 75)->'passes');
\echo == bob cannot see alices passes (expect 1 = only his own)
select count(*) from public.passes;
reset role;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c0', false);
\echo == B03 windows for carol before entrance scan (75 should show 0 left)
select (w->>'start') || ':' || (w->>'left') from jsonb_array_elements(booth_windows('B03')->'windows') w limit 3;
\echo EXPECT ERROR (window full)
select book_pass('B03', 75);
\echo EXPECT ERROR (bad entrance token)
select scan_entrance('nope');
select scan_entrance(current_setting('test.tok_ent'))->>'message';
\echo == after entrance scan carol sees 1 same-day spot @75 and books it
select (w->>'start') || ':' || (w->>'left') from jsonb_array_elements(booth_windows('B03')->'windows') w limit 3;
select jsonb_array_length(book_pass('B03', 75)->'passes');
reset role;

-- ---------- booth QR scan, walk-up line, FastPass at the booth
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b0', false);
\echo EXPECT ERROR (get pass without scanning)
select get_pass_at_booth('A05');
\echo EXPECT ERROR (bad booth token)
select scan_booth('B03', 'wrong');
reset role;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', false);
\echo == alice scans B03 at 12:30 (her pass is 1:15) -> checked in, told to come back
select scan_booth('B03', current_setting('test.tok_b03'))->>'message';
reset role;

-- staff moves the clock to 1:12 PM (minute 72)
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
\echo == staff sets demo clock to 72
select staff_set_clock(72)->>'now';
reset role;

set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', false);
\echo == alice scans B03 again inside her window -> FastPass line
select scan_booth('B03', current_setting('test.tok_b03'))->>'message';
select my_state()->'lines';
reset role;

-- three walk-ups via the app: bob is not one (he has a B03 pass); use a fresh student
insert into auth.users (id, email) values ('00000000-0000-0000-0000-0000000000e0', 'erin@mtu.edu'), ('00000000-0000-0000-0000-0000000000f0', 'finn@mtu.edu');
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000e0', false);
select scan_booth('B03', current_setting('test.tok_b03'))->>'message';
\echo == erin (already scanned B03) gets the next open FastPass at the booth
select get_pass_at_booth('B03')->>'message';
reset role;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000f0', false);
select scan_booth('B03', current_setting('test.tok_b03'))->>'message';
reset role;

-- ---------- recruiter
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select set_config('test.invite', staff_create_invite('recruiter', 'B03', 3, 7), false);
reset role;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000d0', false);
\echo == guest recruiter before invite
select my_state()->'profile'->>'role';
\echo EXPECT ERROR (guest cannot run queue)
select recruiter_queue('B03');
\echo EXPECT ERROR (guest cannot book)
select book_pass('A05', 90);
\echo == redeem invite
select (redeem_invite(current_setting('test.invite'))->'profile')->>'role';
select recruiter_add_walkups('B03', 2)->>'walk';
\echo == queue order (ratio 2, starts with FastPass)
select string_agg(e->>'label', ' | ') from jsonb_array_elements(recruiter_queue('B03')->'queue') e;
\echo == upcoming (booked, within 5 min, not here yet)
select recruiter_queue('B03')->'upcoming';
\echo == recruiter can see B03 passes (not others)
select string_agg(distinct booth_code, ',') from public.passes;
\echo == next x2, no-show x1
select string_agg(e->>'label', ' | ') from jsonb_array_elements(recruiter_next('B03', 'served')->'queue') e;
select string_agg(e->>'label', ' | ') from jsonb_array_elements(recruiter_next('B03', 'served')->'queue') e;
select (recruiter_next('B03', 'noshow')->>'noshow') || ' no-shows';
select recruiter_set_break('B03', true)->>'onBreak';
select recruiter_update_booth('B03', 'yes', array['Junior','Senior']);
\echo EXPECT ERROR (other booth)
select recruiter_queue('A15');
reset role;

set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', false);
\echo == alice B03 pass after recruiter served her
select string_agg(booth_code || '@' || start_min || '=' || status, ', ' order by start_min) from public.passes where student_id = auth.uid();
\echo EXPECT ERROR (booth on break)
select book_pass('B03', 150);
reset role;

-- ---------- expiry + KPIs
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-00000000000a', false);
select staff_set_clock(100)->>'now';
select staff_bump_occupancy('main', 25)->'occ';
select report_booth('C58', 'Major tag wrong');
\echo == KPIs
select staff_kpis() - 'reports' - 'occ';
select jsonb_array_length(staff_kpis()->'reports') || ' open reports';
select jsonb_array_length(staff_qr_tokens()->'booths') || ' booth QR tokens';
reset role;
set role authenticated; select set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b0', false);
\echo == bob B03 @75 pass should be released (clock 100 > 75+20)
select string_agg(booth_code || '=' || status, ',') from public.passes where student_id = auth.uid();
\echo EXPECT ERROR (student cannot read KPIs)
select staff_kpis();
select jsonb_array_length(hide_finished_passes()->'passes') || ' passes after clearing finished';
reset role;
\echo == live counts
set role anon;
select booth_live()->'booths'->'B03';
reset role;
