-- FairLine backend · 001 schema
-- Tables, types, row-level security and the sign-up trigger.
-- Every write goes through the SECURITY DEFINER functions in 002_functions.sql,
-- so the tables only get SELECT policies.

create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------- types
create type public.user_role   as enum ('guest', 'student', 'recruiter', 'staff');
create type public.pass_status as enum ('booked', 'arrived', 'served', 'noshow', 'released', 'cancelled');
create type public.queue_kind  as enum ('walk', 'fp');
create type public.queue_status as enum ('waiting', 'served', 'noshow', 'left');
create type public.spon_status as enum ('yes', 'no', 'unknown');

-- ---------------------------------------------------------------- the fair (one row)
create table public.fair (
  id                int primary key default 1 check (id = 1),
  name              text not null default 'MTU Fall Career Fair',
  venue             text not null default 'Student Development Complex',
  starts_at         timestamptz not null,           -- doors open; minute 0 of the fair clock
  timezone          text not null default 'America/Detroit',
  length_min        int  not null default 300,      -- 12:00–5:00 PM
  slot_min          int  not null default 15,       -- FastPass window length
  grace_before      int  not null default 5,        -- can check in this many minutes early
  grace_after       int  not null default 20,       -- booked pass is released after this
  max_active_passes int  not null default 3,
  same_day_extra    int  not null default 1,        -- extra spot per window after the entrance scan
  scan_proof_min    int  not null default 10,       -- a booth scan counts as "at the booth" for this long
  demo_now_min      int,                            -- when set, overrides the real clock (testing)
  jobs_as_of        text,
  updated_at        timestamptz not null default now()
);

-- secrets that must never be readable through the API
create table public.fair_secrets (
  id             int primary key default 1 check (id = 1),
  entrance_token text not null default encode(extensions.gen_random_bytes(12), 'hex')
);

-- ---------------------------------------------------------------- reference data
create table public.industries (
  key   text primary key,
  name  text not null,
  color text not null,
  sort  int  not null default 0
);

create table public.majors (
  id   int primary key,          -- matches the index used by the original bundle
  name text not null unique
);

create table public.booths (
  code           text primary key,                -- booth code, e.g. A15
  name           text not null,
  industry       text not null references public.industries(key),
  majors         int[]  not null default '{}',    -- majors.id values
  levels         text[] not null default '{}',
  job_types      text[] not null default '{}',
  description    text not null default '',
  website        text not null default '',
  h1b_url        text,
  sponsorship    public.spon_status not null default 'unknown',
  spon_source    text not null default '',
  spon_date      text not null default '',
  crowd          text not null default 'low' check (crowd in ('low', 'med', 'high')),
  avg_min        int  not null default 4 check (avg_min between 1 and 30),
  fp_per_window  int  not null default 2 check (fp_per_window between 0 and 10),
  merge_ratio    int  not null default 2 check (merge_ratio in (1, 2)),   -- walk-ups per FastPass
  on_break       boolean not null default false,
  walk_since_fp  int  not null default 2,          -- internal: walk-ups served since last FastPass
  jobs_searched  boolean not null default false,
  active         boolean not null default true,
  updated_at     timestamptz not null default now()
);

create table public.booth_secrets (
  code       text primary key references public.booths(code) on delete cascade,
  sign_token text not null default encode(extensions.gen_random_bytes(9), 'hex')
);

create table public.jobs (
  id          bigserial primary key,
  booth_code  text not null references public.booths(code) on delete cascade,
  sort        int  not null default 0,
  experienced boolean not null default false,
  title       text not null,
  type        text not null default 'Other',
  location    text not null default '',
  posted      text not null default '',
  pay         text not null default '',
  url         text not null default '',
  majors      int[] not null default '{}'
);
create index jobs_booth_idx on public.jobs (booth_code, sort);

-- ---------------------------------------------------------------- people
create table public.staff_emails (
  email text primary key check (email = lower(email))
);

create table public.profiles (
  id                  uuid primary key references auth.users(id) on delete cascade,
  email               text not null,
  role                public.user_role not null default 'guest',
  booth_code          text references public.booths(code) on delete set null,
  display_name        text not null default '',
  major               text,
  level               text,
  entrance_scanned_at timestamptz,
  created_at          timestamptz not null default now()
);

create table public.invites (
  code       text primary key default upper(encode(extensions.gen_random_bytes(4), 'hex')),
  role       public.user_role not null check (role in ('recruiter', 'staff')),
  booth_code text references public.booths(code) on delete cascade,
  max_uses   int not null default 5,
  uses       int not null default 0,
  expires_at timestamptz not null default now() + interval '14 days',
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  check (role = 'staff' or booth_code is not null)
);

-- ---------------------------------------------------------------- FastPass + lines
create table public.passes (
  id         bigserial primary key,
  student_id uuid not null references public.profiles(id) on delete cascade,
  booth_code text not null references public.booths(code) on delete cascade,
  start_min  int  not null,
  status     public.pass_status not null default 'booked',
  same_day   boolean not null default false,     -- used the extra same-day spot
  source     text not null default 'booked' check (source in ('booked', 'at_booth')),
  hidden     boolean not null default false,     -- student cleared it from their list
  arrived_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index passes_one_per_booth on public.passes (student_id, booth_code) where status in ('booked', 'arrived');
create unique index passes_one_per_window on public.passes (student_id, start_min) where status in ('booked', 'arrived');
create index passes_booth_window on public.passes (booth_code, start_min);

create table public.queue_entries (
  id         bigserial primary key,
  booth_code text not null references public.booths(code) on delete cascade,
  student_id uuid references public.profiles(id) on delete cascade,  -- null = walk-up added by recruiter
  pass_id    bigint references public.passes(id) on delete set null,
  kind       public.queue_kind not null,
  status     public.queue_status not null default 'waiting',
  joined_at  timestamptz not null default now(),
  done_at    timestamptz,
  done_by    uuid references public.profiles(id) on delete set null
);
create unique index queue_one_waiting on public.queue_entries (student_id, booth_code) where status = 'waiting' and student_id is not null;
create index queue_booth_waiting on public.queue_entries (booth_code, status, joined_at);

-- ---------------------------------------------------------------- scans + check-ins
create table public.scans (
  id         bigserial primary key,
  student_id uuid not null references public.profiles(id) on delete cascade,
  booth_code text references public.booths(code) on delete cascade,   -- null = entrance
  at         timestamptz not null default now()
);
create index scans_student_idx on public.scans (student_id, booth_code, at desc);

create table public.checkins (
  student_id uuid not null references public.profiles(id) on delete cascade,
  booth_code text not null references public.booths(code) on delete cascade,
  at         timestamptz not null default now(),
  at_min     int not null,
  primary key (student_id, booth_code)
);

-- ---------------------------------------------------------------- staff side
create table public.reports (
  id         bigserial primary key,
  booth_code text not null references public.booths(code) on delete cascade,
  kind       text not null check (kind in ('Major tag wrong', 'Sponsorship wrong', 'Not at this booth', 'Says all majors')),
  student_id uuid references public.profiles(id) on delete set null,
  resolved   boolean not null default false,
  created_at timestamptz not null default now()
);

create table public.occupancy (
  room       text primary key check (room in ('main', 'over')),
  count      int not null default 0 check (count >= 0),
  capacity   int not null,
  updated_at timestamptz not null default now()
);

create table public.occupancy_log (
  id     bigserial primary key,
  room   text not null references public.occupancy(room),
  count  int not null,
  at     timestamptz not null default now(),
  at_min int not null
);

-- ---------------------------------------------------------------- helpers used by policies
create or replace function public.my_role() returns public.user_role
language sql stable security definer set search_path = public as $$
  select coalesce((select role from public.profiles where id = auth.uid()), 'guest'::public.user_role)
$$;

create or replace function public.my_booth() returns text
language sql stable security definer set search_path = public as $$
  select booth_code from public.profiles where id = auth.uid() and role = 'recruiter'
$$;

-- ---------------------------------------------------------------- row-level security
alter table public.fair          enable row level security;
alter table public.fair_secrets  enable row level security;
alter table public.industries    enable row level security;
alter table public.majors        enable row level security;
alter table public.booths        enable row level security;
alter table public.booth_secrets enable row level security;
alter table public.jobs          enable row level security;
alter table public.staff_emails  enable row level security;
alter table public.profiles      enable row level security;
alter table public.invites       enable row level security;
alter table public.passes        enable row level security;
alter table public.queue_entries enable row level security;
alter table public.scans         enable row level security;
alter table public.checkins      enable row level security;
alter table public.reports       enable row level security;
alter table public.occupancy     enable row level security;
alter table public.occupancy_log enable row level security;

-- public fair data: anyone, signed in or not, can read
create policy "read fair"       on public.fair       for select to anon, authenticated using (true);
create policy "read industries" on public.industries for select to anon, authenticated using (true);
create policy "read majors"     on public.majors     for select to anon, authenticated using (true);
create policy "read booths"     on public.booths     for select to anon, authenticated using (active or public.my_role() = 'staff');
create policy "read jobs"       on public.jobs       for select to anon, authenticated using (true);
create policy "read occupancy"  on public.occupancy  for select to anon, authenticated using (true);

-- personal data: yourself, your booth's recruiters, and staff
create policy "read own profile" on public.profiles for select to authenticated
  using (id = auth.uid() or public.my_role() = 'staff');

create policy "read passes" on public.passes for select to authenticated
  using (student_id = auth.uid() or booth_code = public.my_booth() or public.my_role() = 'staff');

create policy "read queue" on public.queue_entries for select to authenticated
  using (student_id = auth.uid() or booth_code = public.my_booth() or public.my_role() = 'staff');

create policy "read checkins" on public.checkins for select to authenticated
  using (student_id = auth.uid() or booth_code = public.my_booth() or public.my_role() = 'staff');

create policy "read scans" on public.scans for select to authenticated
  using (student_id = auth.uid() or public.my_role() = 'staff');

create policy "staff read reports"   on public.reports       for select to authenticated using (public.my_role() = 'staff');
create policy "staff read invites"   on public.invites       for select to authenticated using (public.my_role() = 'staff');
create policy "staff read occ log"   on public.occupancy_log for select to authenticated using (public.my_role() = 'staff');
create policy "staff read staff list" on public.staff_emails for select to authenticated using (public.my_role() = 'staff');
-- fair_secrets and booth_secrets have no policies at all: unreadable through the API.

-- belt and braces: no direct writes from the API roles
revoke insert, update, delete on all tables in schema public from anon, authenticated;

-- ---------------------------------------------------------------- sign-up trigger
-- Staff emails become staff, @mtu.edu becomes student, anyone else is a guest
-- until they redeem a recruiter invite code.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  e text := lower(coalesce(new.email, ''));
  r public.user_role;
begin
  if exists (select 1 from public.staff_emails s where s.email = e) then
    r := 'staff';
  elsif e like '%@mtu.edu' then
    r := 'student';
  else
    r := 'guest';
  end if;
  insert into public.profiles (id, email, role, display_name)
  values (new.id, e, r, initcap(split_part(split_part(e, '@', 1), '.', 1)))
  on conflict (id) do nothing;
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------- realtime
-- Clients subscribe to these; Supabase Realtime applies the SELECT policies above.
alter publication supabase_realtime add table public.passes, public.queue_entries, public.booths, public.occupancy;
