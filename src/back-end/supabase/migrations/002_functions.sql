-- FairLine backend · 002 functions
-- All reads that need computing and every write the app makes.
-- Call from the browser with supabase.rpc('<name>', { ...args }).
-- Errors are raised as plain messages the frontend shows to the user.

-- =====================================================================
-- Clock + small helpers (internal)
-- =====================================================================

-- Minutes since the fair opened (or the staff demo clock, when set).
create or replace function public.fair_now() returns int
language sql stable security definer set search_path = public as $$
  select coalesce(demo_now_min, floor(extract(epoch from (now() - starts_at)) / 60)::int)
  from public.fair where id = 1
$$;

-- "12:45" style label for a fair minute, in the fair's time zone.
create or replace function public._fmt(m int) returns text
language sql stable security definer set search_path = public as $$
  select to_char((starts_at + make_interval(mins => m)) at time zone timezone, 'FMHH12:MI')
  from public.fair where id = 1
$$;

create or replace function public._win(m int) returns text
language sql stable security definer set search_path = public as $$
  select public._fmt(m) || '–' || public._fmt(m + slot_min) || ' PM' from public.fair where id = 1
$$;

create or replace function public._require_user() returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles;
begin
  if auth.uid() is null then raise exception 'Sign in first.'; end if;
  select * into p from public.profiles where id = auth.uid();
  if not found then raise exception 'Your account is still being set up. Try again in a moment.'; end if;
  return p;
end $$;

-- Students do FastPass/check-in. Staff may too, so they can test the flow.
create or replace function public._require_student() returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  if p.role not in ('student', 'staff') then
    raise exception 'FastPass and check-in are for students signed in with an @mtu.edu email.';
  end if;
  return p;
end $$;

create or replace function public._require_staff() returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  if p.role <> 'staff' then raise exception 'Career Services staff only.'; end if;
  return p;
end $$;

create or replace function public._require_booth_runner(p_booth text) returns public.profiles
language plpgsql stable security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  if p.role = 'staff' then return p; end if;
  if p.role = 'recruiter' and p.booth_code = p_booth then return p; end if;
  raise exception 'Only the recruiters for booth % can do that.', p_booth;
end $$;

-- Booked passes whose grace period is over go back to the walk-up line.
create or replace function public.expire_passes() returns void
language sql security definer set search_path = public as $$
  update public.passes p
     set status = 'released', updated_at = now()
    from public.fair f
   where f.id = 1 and p.status = 'booked'
     and public.fair_now() > p.start_min + f.grace_after
$$;

-- Has this user scanned the entrance QR during this fair?
create or replace function public._entrance_ok(p public.profiles) returns boolean
language sql stable security definer set search_path = public as $$
  -- the fair is a single day, so "scanned in the last 12 hours" means "this fair"
  select p.entrance_scanned_at is not null and p.entrance_scanned_at > now() - interval '12 hours'
$$;

-- =====================================================================
-- Public reads (no sign-in needed)
-- =====================================================================

-- Everything the map needs, in the same shape the original bundle embedded
-- (FAIRDATA + JOBDATA), plus fields that now live in the database.
create or replace function public.fair_bundle() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'fair', (select jsonb_build_object(
        'name', f.name, 'venue', f.venue, 'startsAt', f.starts_at, 'tz', f.timezone,
        'startHour', extract(hour from f.starts_at at time zone f.timezone)::int,
        'startMinute', extract(minute from f.starts_at at time zone f.timezone)::int,
        'length', f.length_min, 'slot', f.slot_min, 'maxActive', f.max_active_passes,
        'graceBefore', f.grace_before, 'graceAfter', f.grace_after,
        'now', public.fair_now(), 'demo', f.demo_now_min is not null)
      from public.fair f where f.id = 1),
    'ind', (select coalesce(jsonb_object_agg(key, jsonb_build_object('name', name, 'color', color)), '{}') from public.industries),
    'majors', (select coalesce(jsonb_agg(name order by id), '[]') from public.majors),
    'emp', (select coalesce(jsonb_object_agg(b.code, jsonb_build_object(
        'n', b.name, 'i', b.industry, 'm', to_jsonb(b.majors), 'l', to_jsonb(b.levels), 'j', to_jsonb(b.job_types),
        'd', b.description, 'w', b.website, 'h1b', b.h1b_url,
        'spon', b.sponsorship, 'src', b.spon_source, 'date', b.spon_date,
        'crowd', b.crowd, 'avg', b.avg_min, 'brk', b.on_break, 'ratio', b.merge_ratio)), '{}')
      from public.booths b where b.active),
    'jobs', jsonb_build_object(
      'asOf', (select jobs_as_of from public.fair where id = 1),
      'searched', (select coalesce(jsonb_agg(code order by code), '[]') from public.booths where jobs_searched and active),
      'jobs', (select coalesce(jsonb_object_agg(booth_code, list), '{}') from (
          select j.booth_code, jsonb_agg(jsonb_build_object(
              'x', case when j.experienced then 1 else 0 end, 't', j.title, 'y', j.type, 'l', j.location,
              'p', j.posted, 'pay', j.pay, 'u', j.url, 'm', to_jsonb(j.majors)) order by j.sort, j.id) as list
          from public.jobs j join public.booths b on b.code = j.booth_code and b.active
          group by j.booth_code) t))
  )
$$;

-- Live line counts for the map (no personal data). Called every ~15 s.
create or replace function public.booth_live() returns jsonb
language plpgsql security definer set search_path = public as $$
declare res jsonb;
begin
  perform public.expire_passes();
  select jsonb_build_object(
    'now', public.fair_now(),
    'demo', (select demo_now_min is not null from public.fair where id = 1),
    'booths', coalesce((
      select jsonb_object_agg(b.code, jsonb_build_object(
          'walk', coalesce(q.walk, 0), 'fp', coalesce(q.fp, 0),
          'served', coalesce(q.served, 0), 'noshow', coalesce(q.noshow, 0),
          'brk', b.on_break, 'ratio', b.merge_ratio))
      from public.booths b
      left join (
        select booth_code,
               count(*) filter (where status = 'waiting' and kind = 'walk') as walk,
               count(*) filter (where status = 'waiting' and kind = 'fp')   as fp,
               count(*) filter (where status = 'served') as served,
               count(*) filter (where status = 'noshow') as noshow
        from public.queue_entries group by booth_code) q on q.booth_code = b.code
      where b.active and (b.on_break or b.merge_ratio <> 2 or q.booth_code is not null)), '{}'::jsonb),
    'occ', (select coalesce(jsonb_object_agg(room, count), '{}') from public.occupancy)
  ) into res;
  return res;
end $$;

-- FastPass windows still open at a booth, with spots left for the caller.
-- Signed-in students who scanned the entrance also see the same-day spot.
create or replace function public.booth_windows(p_booth text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  f public.fair; b public.booths; p public.profiles; sd boolean := false;
  nowm int := public.fair_now(); t int; reg int; sdn int; out jsonb := '[]';
begin
  select * into f from public.fair where id = 1;
  select * into b from public.booths where code = p_booth and active;
  if not found then raise exception 'There is no booth %.', p_booth; end if;
  if auth.uid() is not null then
    select * into p from public.profiles where id = auth.uid();
    if found then sd := public._entrance_ok(p); end if;
  end if;
  t := ((nowm + 1 + f.slot_min - 1) / f.slot_min) * f.slot_min;    -- next window strictly after now
  if t < 0 then t := 0; end if;
  while t < f.length_min loop
    select count(*) filter (where not same_day), count(*) filter (where same_day)
      into reg, sdn
      from public.passes where booth_code = p_booth and start_min = t and status <> 'cancelled';
    out := out || jsonb_build_object('start', t,
      'left', greatest(0, b.fp_per_window - reg) + case when sd then greatest(0, f.same_day_extra - sdn) else 0 end);
    t := t + f.slot_min;
  end loop;
  return jsonb_build_object('booth', p_booth, 'now', nowm, 'sameDay', sd, 'windows', out);
end $$;

-- =====================================================================
-- The signed-in user's own state
-- =====================================================================

create or replace function public.my_state() returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles;
begin
  if auth.uid() is null then return jsonb_build_object('signedIn', false, 'now', public.fair_now()); end if;
  perform public.expire_passes();
  select * into p from public.profiles where id = auth.uid();
  if not found then return jsonb_build_object('signedIn', true, 'pending', true, 'now', public.fair_now()); end if;
  return jsonb_build_object(
    'signedIn', true,
    'now', public.fair_now(),
    'profile', jsonb_build_object('id', p.id, 'email', p.email, 'role', p.role, 'booth', p.booth_code,
        'name', p.display_name, 'major', p.major, 'level', p.level, 'entranceScanned', public._entrance_ok(p)),
    'passes', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'code', booth_code, 'start', start_min, 'status', status)
                         order by start_min, id)
                        from public.passes where student_id = p.id and not hidden and status <> 'cancelled'), '[]'),
    'met', coalesce((select jsonb_object_agg(booth_code, at_min) from public.checkins where student_id = p.id), '{}'),
    'lines', coalesce((select jsonb_object_agg(booth_code, kind) from public.queue_entries
                       where student_id = p.id and status = 'waiting'), '{}')
  );
end $$;

create or replace function public.update_my_profile(p_name text default null, p_major text default null, p_level text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  update public.profiles set
    display_name = coalesce(nullif(trim(left(p_name, 60)), ''), display_name),
    major = coalesce(p_major, major),
    level = coalesce(p_level, level)
  where id = p.id;
  return public.my_state();
end $$;

create or replace function public.redeem_invite(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_user(); i public.invites;
begin
  select * into i from public.invites where code = upper(trim(p_code)) for update;
  if not found then raise exception 'That invite code is not valid.'; end if;
  if i.expires_at < now() then raise exception 'That invite code has expired. Ask Career Services for a new one.'; end if;
  if i.uses >= i.max_uses then raise exception 'That invite code has been used up. Ask Career Services for a new one.'; end if;
  if p.role = 'staff' and i.role = 'recruiter' then raise exception 'Staff accounts can already run every booth.'; end if;
  update public.profiles set role = i.role, booth_code = i.booth_code where id = p.id;
  update public.invites set uses = uses + 1 where code = i.code;
  return public.my_state();
end $$;

-- =====================================================================
-- FastPass
-- =====================================================================

-- Core booking rule set, shared by every booking path. Locks the booth row
-- so two students can't take the last spot in a window at the same time.
create or replace function public._book(p_student uuid, p_booth text, p_start int, p_source text)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  f public.fair; b public.booths; p public.profiles; nowm int := public.fair_now();
  reg int; sdn int; use_sd boolean := false; new_id bigint; clash text;
begin
  select * into f from public.fair where id = 1;
  select * into p from public.profiles where id = p_student;
  select * into b from public.booths where code = p_booth and active for update;
  if not found then raise exception 'There is no booth %.', p_booth; end if;
  if b.on_break then raise exception '% is on break right now. Try again when it reopens.', b.name; end if;
  if p_start % f.slot_min <> 0 or p_start <= nowm or p_start >= f.length_min then
    raise exception 'That return window is not available any more.';
  end if;
  if (select count(*) from public.passes where student_id = p_student and status in ('booked', 'arrived')) >= f.max_active_passes then
    raise exception 'You can hold % FastPasses at a time. Use or give up one first.', f.max_active_passes;
  end if;
  if exists (select 1 from public.passes where student_id = p_student and booth_code = p_booth and status in ('booked', 'arrived')) then
    raise exception 'You already hold a FastPass for %.', b.name;
  end if;
  select bb.name into clash from public.passes pp join public.booths bb on bb.code = pp.booth_code
   where pp.student_id = p_student and pp.start_min = p_start and pp.status in ('booked', 'arrived');
  if clash is not null then raise exception 'You already have % at %.', clash, public._fmt(p_start); end if;

  select count(*) filter (where not same_day), count(*) filter (where same_day) into reg, sdn
    from public.passes where booth_code = p_booth and start_min = p_start and status <> 'cancelled';
  if reg >= b.fp_per_window then
    if public._entrance_ok(p) and sdn < f.same_day_extra then use_sd := true;
    else raise exception 'The % window at % is full.', public._fmt(p_start), b.name;
    end if;
  end if;

  insert into public.passes (student_id, booth_code, start_min, same_day, source)
  values (p_student, p_booth, p_start, use_sd, p_source) returning id into new_id;
  return new_id;
end $$;

-- Book a specific window from the booth card.
create or replace function public.book_pass(p_booth text, p_start int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_student();
begin
  perform public.expire_passes();
  perform public._book(p.id, p_booth, p_start, 'booked');
  return public.my_state();
end $$;

-- "Scan booth QR · get 1:15–1:30": the next open window, for a student who
-- scanned this booth's QR within the last few minutes.
create or replace function public.get_pass_at_booth(p_booth text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  p public.profiles := public._require_student(); f public.fair; nowm int := public.fair_now();
  w jsonb; t int; up record;
begin
  select * into f from public.fair where id = 1;
  perform public.expire_passes();
  if not exists (select 1 from public.scans where student_id = p.id and booth_code = p_booth
                  and at > now() - make_interval(mins => f.scan_proof_min)) then
    raise exception 'Scan the QR code on the % booth sign with your phone camera first.', p_booth;
  end if;
  select pp.start_min, bb.name into up from public.passes pp join public.booths bb on bb.code = pp.booth_code
   where pp.student_id = p.id and pp.status = 'booked' and pp.start_min > nowm order by pp.start_min limit 1;
  if found then
    raise exception 'You hold a FastPass for % at %. You can get your next one when that window starts.', up.name, public._fmt(up.start_min);
  end if;
  for w in select * from jsonb_array_elements(public.booth_windows(p_booth) -> 'windows') loop
    if (w ->> 'left')::int > 0 then t := (w ->> 'start')::int; exit; end if;
  end loop;
  if t is null then raise exception 'No FastPass return times are left today at this booth. Join the walk-up line instead.'; end if;
  perform public._book(p.id, p_booth, t, 'at_booth');
  return public.my_state() || jsonb_build_object('message',
    'FastPass issued for ' || public._win(t) || '. Come back then and scan the booth QR again.');
end $$;

create or replace function public.cancel_pass(p_pass bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  update public.passes set status = 'cancelled', updated_at = now()
   where id = p_pass and student_id = p.id and status in ('booked', 'arrived');
  if not found then raise exception 'That FastPass is no longer active.'; end if;
  update public.queue_entries set status = 'left', done_at = now() where pass_id = p_pass and status = 'waiting';
  return public.my_state();
end $$;

-- Move a booked pass to another window (used when the booth goes on break).
create or replace function public.move_pass(p_pass bigint, p_start int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_student(); old public.passes;
begin
  select * into old from public.passes where id = p_pass and student_id = p.id and status = 'booked' for update;
  if not found then raise exception 'That FastPass can no longer be moved.'; end if;
  update public.passes set status = 'cancelled', updated_at = now() where id = old.id;
  perform public._book(p.id, old.booth_code, p_start, old.source);   -- rolls back the cancel if this fails
  return public.my_state();
end $$;

-- Keep the pass while the booth is on break and go first when it reopens.
create or replace function public.pass_front_of_line(p_pass bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_student(); pp public.passes;
begin
  select * into pp from public.passes where id = p_pass and student_id = p.id and status in ('booked', 'arrived') for update;
  if not found then raise exception 'That FastPass is no longer active.'; end if;
  update public.passes set status = 'arrived', arrived_at = coalesce(arrived_at, now()), updated_at = now() where id = pp.id;
  update public.queue_entries set kind = 'fp', pass_id = pp.id
   where student_id = p.id and booth_code = pp.booth_code and status = 'waiting';
  if not found then
    insert into public.queue_entries (booth_code, student_id, pass_id, kind) values (pp.booth_code, p.id, pp.id, 'fp');
  end if;
  return public.my_state() || jsonb_build_object('message', 'You will be first in line when the booth reopens.');
end $$;

-- "Clear expired": hide finished passes from the student's list.
create or replace function public.hide_finished_passes() returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  perform public.expire_passes();
  update public.passes set hidden = true where student_id = p.id and status not in ('booked', 'arrived');
  return public.my_state();
end $$;

-- =====================================================================
-- QR scans: entrance + booth check-in
-- =====================================================================

-- QR on the entrance sign: ?entrance=<token>. Unlocks the same-day spot.
create or replace function public.scan_entrance(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_student();
begin
  if not exists (select 1 from public.fair_secrets where id = 1 and entrance_token = p_token) then
    raise exception 'That entrance code is not valid. Scan the QR on the entrance sign again.';
  end if;
  update public.profiles set entrance_scanned_at = now() where id = p.id;
  insert into public.scans (student_id, booth_code) values (p.id, null);
  return public.my_state() || jsonb_build_object('message',
    'Welcome in. Same-day FastPass spots are unlocked for you.');
end $$;

-- QR on a booth sign: ?scan=<booth>&t=<token>.
-- Records the visit, checks a FastPass in during its window, or joins the walk-up line.
create or replace function public.scan_booth(p_booth text, p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  p public.profiles := public._require_student(); f public.fair; b public.booths;
  nowm int := public.fair_now(); pp public.passes; msg text; waiting public.queue_entries;
begin
  select * into f from public.fair where id = 1;
  select * into b from public.booths where code = p_booth and active;
  if not found then raise exception 'There is no booth %.', p_booth; end if;
  if not exists (select 1 from public.booth_secrets where code = p_booth and sign_token = p_token) then
    raise exception 'That booth code is not valid. Scan the QR on the % booth sign again.', p_booth;
  end if;
  perform public.expire_passes();

  insert into public.scans (student_id, booth_code) values (p.id, p_booth);
  insert into public.checkins (student_id, booth_code, at_min) values (p.id, p_booth, nowm)
  on conflict (student_id, booth_code) do nothing;

  select * into waiting from public.queue_entries where student_id = p.id and booth_code = p_booth and status = 'waiting';
  select * into pp from public.passes where student_id = p.id and booth_code = p_booth and status in ('booked', 'arrived') for update;

  if found and pp.status = 'arrived' then
    msg := 'You are already checked in for your FastPass at ' || b.name || '.';
  elsif found and nowm between pp.start_min - f.grace_before and pp.start_min + f.grace_after then
    update public.passes set status = 'arrived', arrived_at = now(), updated_at = now() where id = pp.id;
    if waiting.id is not null then
      update public.queue_entries set kind = 'fp', pass_id = pp.id where id = waiting.id;
    else
      insert into public.queue_entries (booth_code, student_id, pass_id, kind) values (p_booth, p.id, pp.id, 'fp');
    end if;
    msg := 'Checked in for your FastPass. You are in the FastPass line.';
  elsif found then
    msg := 'Checked in. Your FastPass window is ' || public._win(pp.start_min) || '; come back then, within '
        || f.grace_before || ' minutes of the start.';
  elsif waiting.id is not null then
    msg := 'You are already in the ' || case when waiting.kind = 'fp' then 'FastPass' else 'walk-up' end || ' line at ' || b.name || '.';
  else
    insert into public.queue_entries (booth_code, student_id, kind) values (p_booth, p.id, 'walk');
    msg := 'Checked in as a walk-up. ' || b.name || ' is saved to Companies I met.';
  end if;

  return public.my_state() || jsonb_build_object('message', msg, 'booth', p_booth);
end $$;

create or replace function public.leave_line(p_booth text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  update public.queue_entries set status = 'left', done_at = now()
   where student_id = p.id and booth_code = p_booth and status = 'waiting';
  return public.my_state();
end $$;

create or replace function public.report_booth(p_booth text, p_kind text) returns void
language plpgsql security definer set search_path = public as $$
declare p public.profiles := public._require_user();
begin
  if not exists (select 1 from public.reports where student_id = p.id and booth_code = p_booth and kind = p_kind and not resolved) then
    insert into public.reports (booth_code, kind, student_id) values (p_booth, p_kind, p.id);
  end if;
end $$;

-- =====================================================================
-- Recruiter tools
-- =====================================================================

-- The line in the exact order "Next" will serve it: one FastPass, then
-- `merge_ratio` walk-ups, repeating. walk_since_fp carries the rhythm over.
create or replace function public._queue_order(p_booth text)
returns table (pos int, entry_id bigint) language plpgsql stable security definer set search_path = public as $$
declare
  b public.booths; fps bigint[]; walks bigint[]; fi int := 1; wi int := 1; c int; n int := 0;
begin
  select * into b from public.booths where code = p_booth;
  select coalesce(array_agg(q.id order by coalesce(pp.start_min, 0), q.joined_at, q.id), '{}') into fps
    from public.queue_entries q left join public.passes pp on pp.id = q.pass_id
   where q.booth_code = p_booth and q.status = 'waiting' and q.kind = 'fp';
  select coalesce(array_agg(q.id order by q.joined_at, q.id), '{}') into walks
    from public.queue_entries q where q.booth_code = p_booth and q.status = 'waiting' and q.kind = 'walk';
  c := b.walk_since_fp;
  while fi <= cardinality(fps) or wi <= cardinality(walks) loop
    n := n + 1; pos := n;
    if fi <= cardinality(fps) and (c >= b.merge_ratio or wi > cardinality(walks)) then
      entry_id := fps[fi]; fi := fi + 1; c := 0;
    else
      entry_id := walks[wi]; wi := wi + 1; c := c + 1;
    end if;
    return next;
  end loop;
end $$;

create or replace function public.recruiter_queue(p_booth text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  me public.profiles := public._require_booth_runner(p_booth); b public.booths; nowm int;
begin
  perform public.expire_passes();
  nowm := public.fair_now();
  select * into b from public.booths where code = p_booth;
  return jsonb_build_object(
    'booth', b.code, 'name', b.name, 'onBreak', b.on_break, 'ratio', b.merge_ratio, 'now', nowm,
    'served', (select count(*) from public.queue_entries where booth_code = p_booth and status = 'served'),
    'noshow', (select count(*) from public.queue_entries where booth_code = p_booth and status = 'noshow'),
    'walk',   (select count(*) from public.queue_entries where booth_code = p_booth and status = 'waiting' and kind = 'walk'),
    'fp',     (select count(*) from public.queue_entries where booth_code = p_booth and status = 'waiting' and kind = 'fp'),
    'queue', coalesce((
      select jsonb_agg(jsonb_build_object(
          'id', q.id, 'kind', q.kind,
          'name', coalesce(nullif(pr.display_name, ''), case when q.student_id is null then 'Walk-up (no app)' else 'Student' end),
          'major', pr.major, 'level', pr.level, 'start', pp.start_min,
          'label', coalesce(nullif(pr.display_name, ''), case when q.student_id is null then 'Walk-up (no app)' else 'Student' end)
                   || case when q.kind = 'fp' then ' · FastPass ' || coalesce(public._fmt(pp.start_min), '') else ' · Walk-up' end
        ) order by o.pos)
      from public._queue_order(p_booth) o
      join public.queue_entries q on q.id = o.entry_id
      left join public.profiles pr on pr.id = q.student_id
      left join public.passes pp on pp.id = q.pass_id), '[]'),
    'upcoming', coalesce((
      select jsonb_agg(jsonb_build_object('name', coalesce(nullif(pr.display_name, ''), 'Student'), 'start', pp.start_min,
                                          'label', coalesce(nullif(pr.display_name, ''), 'Student') || ' · FastPass ' || public._fmt(pp.start_min) || ' (not here yet)')
                       order by pp.start_min)
      from public.passes pp join public.profiles pr on pr.id = pp.student_id
      where pp.booth_code = p_booth and pp.status = 'booked' and nowm >= pp.start_min - 5), '[]')
  );
end $$;

-- "Next" (served) or "No-show" for whoever is at the front of the line.
create or replace function public.recruiter_next(p_booth text, p_outcome text default 'served') returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_booth_runner(p_booth); b public.booths; q public.queue_entries;
begin
  if p_outcome not in ('served', 'noshow') then raise exception 'Outcome must be served or noshow.'; end if;
  select * into b from public.booths where code = p_booth for update;
  select qe.* into q from public._queue_order(p_booth) o join public.queue_entries qe on qe.id = o.entry_id
   order by o.pos limit 1;
  if not found then raise exception 'Nobody is waiting.'; end if;
  update public.queue_entries set status = p_outcome::public.queue_status, done_at = now(), done_by = me.id where id = q.id;
  if q.pass_id is not null then
    update public.passes set status = p_outcome::public.pass_status, updated_at = now() where id = q.pass_id;
  end if;
  update public.booths set walk_since_fp = case when q.kind = 'fp' then 0 else walk_since_fp + 1 end where code = p_booth;
  return public.recruiter_queue(p_booth);
end $$;

-- For people in line who don't use the app, so wait times stay honest.
create or replace function public.recruiter_add_walkups(p_booth text, p_count int default 1) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_booth_runner(p_booth);
begin
  if p_count < 1 or p_count > 20 then raise exception 'Add between 1 and 20 walk-ups at a time.'; end if;
  insert into public.queue_entries (booth_code, kind) select p_booth, 'walk' from generate_series(1, p_count);
  return public.recruiter_queue(p_booth);
end $$;

create or replace function public.recruiter_set_break(p_booth text, p_on boolean) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_booth_runner(p_booth);
begin
  update public.booths set on_break = p_on, updated_at = now() where code = p_booth;
  return public.recruiter_queue(p_booth);
end $$;

create or replace function public.recruiter_set_ratio(p_booth text, p_ratio int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_booth_runner(p_booth);
begin
  if p_ratio not in (1, 2) then raise exception 'Ratio must be 1 or 2.'; end if;
  update public.booths set merge_ratio = p_ratio, updated_at = now() where code = p_booth;
  return public.recruiter_queue(p_booth);
end $$;

-- Recruiter confirms sponsorship and/or class levels at the booth.
create or replace function public.recruiter_update_booth(p_booth text, p_sponsorship text default null, p_levels text[] default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_booth_runner(p_booth); tz text;
begin
  select timezone into tz from public.fair where id = 1;
  if p_levels is not null and cardinality(p_levels) = 0 then raise exception 'Keep at least one class level.'; end if;
  update public.booths set
    sponsorship = coalesce(p_sponsorship::public.spon_status, sponsorship),
    levels      = coalesce(p_levels, levels),
    spon_source = 'Confirmed by recruiter at booth',
    spon_date   = to_char(now() at time zone tz, 'Mon FMDD, YYYY'),
    updated_at  = now()
  where code = p_booth;
  return (select jsonb_build_object('code', code, 'spon', sponsorship, 'src', spon_source, 'date', spon_date, 'l', to_jsonb(levels))
          from public.booths where code = p_booth);
end $$;

-- =====================================================================
-- Career Services (staff)
-- =====================================================================

create or replace function public.staff_kpis() returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff(); nowm int; issued int; missed int;
begin
  perform public.expire_passes();
  nowm := public.fair_now();
  select count(*) into issued from public.passes where status <> 'cancelled';
  select count(*) into missed from public.passes where status in ('noshow', 'released');
  return jsonb_build_object(
    'now', nowm,
    'checkins', (select count(*) from public.checkins),
    'students', (select count(distinct student_id) from public.scans),
    'issued', issued,
    'missed', missed,
    'noshowRate', case when issued = 0 then 0 else round(missed * 100.0 / issued) end,
    'verified', (select count(*) from public.booths where active and sponsorship <> 'unknown'),
    'booths', (select count(*) from public.booths where active),
    'occ', (select coalesce(jsonb_object_agg(room, jsonb_build_object('count', count, 'capacity', capacity)), '{}') from public.occupancy),
    -- last main-room count in each 30-minute block so far
    'occSeries', (select coalesce(jsonb_agg(c order by blk), '[]') from (
        select distinct on (at_min / 30) at_min / 30 as blk, count as c
        from public.occupancy_log where room = 'main' and at_min >= 0
        order by at_min / 30, at desc) s),
    'topLines', (select coalesce(jsonb_agg(x order by (x ->> 'wait')::int desc), '[]') from (
        select jsonb_build_object('code', b.code, 'name', b.name, 'walk', count(q.id), 'wait', count(q.id) * b.avg_min) x
        from public.booths b join public.queue_entries q on q.booth_code = b.code and q.status = 'waiting'
        group by b.code order by count(q.id) * b.avg_min desc limit 5) t),
    'reports', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'code', r.booth_code, 'name', b.name, 'kind', r.kind) order by r.created_at desc), '[]')
                from (select * from public.reports where not resolved order by created_at desc limit 30) r
                join public.booths b on b.code = r.booth_code)
  );
end $$;

-- Demo clock: set minutes since opening (0–300), or null for the real clock.
create or replace function public.staff_set_clock(p_min int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff();
begin
  update public.fair set demo_now_min = case when p_min is null then null else greatest(0, least(p_min, length_min)) end,
                         updated_at = now() where id = 1;
  return public.booth_live();
end $$;

create or replace function public.staff_bump_occupancy(p_room text, p_delta int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff(); c int;
begin
  update public.occupancy set count = greatest(0, count + p_delta), updated_at = now() where room = p_room returning count into c;
  if not found then raise exception 'Unknown room %.', p_room; end if;
  insert into public.occupancy_log (room, count, at_min) values (p_room, c, public.fair_now());
  return public.staff_kpis();
end $$;

create or replace function public.staff_create_invite(p_role text, p_booth text default null, p_max_uses int default 5, p_days int default 14)
returns text language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff(); c text;
begin
  insert into public.invites (role, booth_code, max_uses, expires_at, created_by)
  values (p_role::public.user_role, p_booth, p_max_uses, now() + make_interval(days => p_days), me.id)
  returning code into c;
  return c;
end $$;

-- Everything needed to print the QR signs (booth + entrance).
create or replace function public.staff_qr_tokens() returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff();
begin
  return jsonb_build_object(
    'entrance', (select entrance_token from public.fair_secrets where id = 1),
    'booths', (select coalesce(jsonb_agg(jsonb_build_object('code', b.code, 'name', b.name, 'token', s.sign_token) order by b.code), '[]')
               from public.booths b join public.booth_secrets s on s.code = b.code where b.active));
end $$;

-- If a sign's QR leaks (photo in a group chat), make a new one and reprint it.
create or replace function public.staff_rotate_token(p_booth text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff();
begin
  if p_booth is null then
    update public.fair_secrets set entrance_token = encode(extensions.gen_random_bytes(12), 'hex') where id = 1;
  else
    update public.booth_secrets set sign_token = encode(extensions.gen_random_bytes(9), 'hex') where code = p_booth;
    if not found then raise exception 'There is no booth %.', p_booth; end if;
  end if;
  return public.staff_qr_tokens();
end $$;

-- Add or edit an employer/booth. Only the keys present in p are changed.
-- Keys: code, name, industry, majors (int[]), levels, job_types, description, website,
-- h1b_url, sponsorship, spon_source, crowd, avg_min, fp_per_window, active
create or replace function public.staff_upsert_booth(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff(); c text := upper(trim(p ->> 'code'));
begin
  if c is null or c !~ '^[A-Z][0-9]{2}$' then raise exception 'Booth code must look like A15.'; end if;
  insert into public.booths (code, name, industry)
  values (c, coalesce(p ->> 'name', 'New employer'), coalesce(p ->> 'industry', 'eng'))
  on conflict (code) do nothing;
  update public.booths set
    name          = coalesce(p ->> 'name', name),
    industry      = coalesce(p ->> 'industry', industry),
    majors        = coalesce((select array_agg(x::int) from jsonb_array_elements_text(p -> 'majors') x), case when p ? 'majors' then '{}' end, majors),
    levels        = coalesce((select array_agg(x) from jsonb_array_elements_text(p -> 'levels') x), case when p ? 'levels' then '{}' end, levels),
    job_types     = coalesce((select array_agg(x) from jsonb_array_elements_text(p -> 'job_types') x), case when p ? 'job_types' then '{}' end, job_types),
    description   = coalesce(p ->> 'description', description),
    website       = coalesce(p ->> 'website', website),
    h1b_url       = case when p ? 'h1b_url' then p ->> 'h1b_url' else h1b_url end,
    sponsorship   = coalesce((p ->> 'sponsorship')::public.spon_status, sponsorship),
    spon_source   = coalesce(p ->> 'spon_source', spon_source),
    spon_date     = case when p ? 'sponsorship' then to_char(now(), 'Mon FMDD, YYYY') else spon_date end,
    crowd         = coalesce(p ->> 'crowd', crowd),
    avg_min       = coalesce((p ->> 'avg_min')::int, avg_min),
    fp_per_window = coalesce((p ->> 'fp_per_window')::int, fp_per_window),
    active        = coalesce((p ->> 'active')::boolean, active),
    updated_at    = now()
  where code = c;
  insert into public.booth_secrets (code) values (c) on conflict do nothing;
  return (select to_jsonb(b) - 'walk_since_fp' from public.booths b where code = c);
end $$;

create or replace function public.staff_resolve_report(p_report bigint) returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.profiles := public._require_staff();
begin
  update public.reports set resolved = true where id = p_report;
  return public.staff_kpis();
end $$;

-- =====================================================================
-- Permissions: only the public API functions are callable from the browser
-- =====================================================================
revoke execute on all functions in schema public from public, anon, authenticated;

grant execute on function
  public.fair_now(), public.fair_bundle(), public.booth_live(), public.booth_windows(text), public.my_state()
to anon, authenticated;

grant execute on function
  public.update_my_profile(text, text, text), public.redeem_invite(text),
  public.book_pass(text, int), public.get_pass_at_booth(text), public.cancel_pass(bigint),
  public.move_pass(bigint, int), public.pass_front_of_line(bigint), public.hide_finished_passes(),
  public.scan_entrance(text), public.scan_booth(text, text), public.leave_line(text), public.report_booth(text, text),
  public.recruiter_queue(text), public.recruiter_next(text, text), public.recruiter_add_walkups(text, int),
  public.recruiter_set_break(text, boolean), public.recruiter_set_ratio(text, int), public.recruiter_update_booth(text, text, text[]),
  public.staff_kpis(), public.staff_set_clock(int), public.staff_bump_occupancy(text, int),
  public.staff_create_invite(text, text, int, int), public.staff_qr_tokens(), public.staff_rotate_token(text),
  public.staff_upsert_booth(jsonb), public.staff_resolve_report(bigint),
  -- used inside RLS policies, so the API roles must be able to run them
  public.my_role(), public.my_booth()
to authenticated;
grant execute on function public.my_role(), public.my_booth() to anon;
