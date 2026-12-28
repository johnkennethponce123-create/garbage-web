-- CleanTrack database setup
-- Paste this whole file into Supabase > SQL Editor and press Run.
-- It is safe to run again: it keeps your real data. If you ran the first version
-- of CleanTrack, it also upgrades it and removes the old sample records once.

-- 1. TABLES ---------------------------------------------------------------

create table if not exists public.areas (
  id   bigint generated always as identity primary key,
  name text not null unique check (char_length(name) between 1 and 60)
);

-- One row per account. Supabase keeps the email and password in auth.users.
create table if not exists public.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  full_name  text not null default '' check (char_length(full_name) <= 80),
  email      text,
  phone      text check (char_length(phone) <= 20),
  address    text check (char_length(address) <= 200),
  area_id    bigint references public.areas (id) on delete set null,
  role       text not null default 'resident' check (role in ('resident', 'collector', 'official')),
  created_at timestamptz not null default now()
);

alter table public.profiles add column if not exists phone text check (char_length(phone) <= 20);
alter table public.profiles add column if not exists address text check (char_length(address) <= 200);

create table if not exists public.schedules (
  id           bigint generated always as identity primary key,
  area_id      bigint not null references public.areas (id) on delete cascade,
  weekday      int not null check (weekday between 0 and 6),   -- 0 = Sunday, 1 = Monday ... 6 = Saturday
  start_time   time not null,
  end_time     time not null,
  waste_types  text[] not null check (
    cardinality(waste_types) > 0
    and waste_types <@ array['Biodegradable', 'Recyclable', 'Residual', 'Special']
  ),
  collector_id uuid references public.profiles (id) on delete set null,
  check (end_time > start_time)
);

-- What happened on one collection day. No row means "Scheduled".
create table if not exists public.collection_runs (
  id          bigint generated always as identity primary key,
  schedule_id bigint not null references public.schedules (id) on delete cascade,
  run_date    date not null,
  status      text not null check (status in ('On the way', 'Collected', 'Not collected')),
  note        text check (char_length(note) <= 300),
  updated_at  timestamptz not null default now(),
  unique (schedule_id, run_date)
);

create table if not exists public.reports (
  id            bigint generated always as identity primary key,
  code          text not null unique
                default 'CT-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6)),
  reporter_id   uuid default auth.uid() references public.profiles (id) on delete set null,
  category      text not null check (category in
                  ('Overflowing garbage bin', 'Missed collection', 'Improper waste disposal', 'Other waste concern')),
  description   text not null check (char_length(description) between 10 and 1000),
  area_id       bigint references public.areas (id) on delete set null,
  location_text text not null check (char_length(location_text) between 3 and 200),
  lat           double precision check (lat between -90 and 90),
  lng           double precision check (lng between -180 and 180),
  photo_path    text,
  status        text not null default 'Pending' check (status in ('Pending', 'In Progress', 'Resolved')),
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create table if not exists public.report_updates (
  id         bigint generated always as identity primary key,
  report_id  bigint not null references public.reports (id) on delete cascade,
  status     text not null,
  note       text check (char_length(note) <= 500),
  created_at timestamptz not null default now()
);

create table if not exists public.announcements (
  id         bigint generated always as identity primary key,
  title      text not null check (char_length(title) between 3 and 120),
  body       text not null check (char_length(body) between 3 and 1000),
  area_id    bigint references public.areas (id) on delete cascade,  -- empty = the whole barangay
  created_at timestamptz not null default now()
);

create table if not exists public.notifications (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  title      text not null,
  body       text,
  link       text,
  read       boolean not null default false,
  created_at timestamptz not null default now()
);

-- People who ask for collector access, with proof that they do this work.
create table if not exists public.collector_requests (
  id          bigint generated always as identity primary key,
  user_id     uuid not null default auth.uid() references public.profiles (id) on delete cascade,
  employer    text not null check (char_length(employer) between 2 and 120),
  job_title   text not null check (char_length(job_title) between 2 and 80),
  note        text check (char_length(note) <= 500),
  proof_path  text not null,
  status      text not null default 'Pending' check (status in ('Pending', 'Approved', 'Rejected')),
  answer      text check (char_length(answer) <= 500),
  reviewed_by uuid references public.profiles (id) on delete set null,
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz
);
create unique index if not exists one_waiting_request on public.collector_requests (user_id) where status = 'Pending';

-- Private settings, such as the email key. The website cannot read this schema.
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
create table if not exists private.settings (key text primary key, value text not null);

create index if not exists reports_reporter_idx on public.reports (reporter_id);
create index if not exists reports_status_idx on public.reports (status, created_at desc);
create index if not exists report_updates_report_idx on public.report_updates (report_id);
create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);
create index if not exists schedules_area_idx on public.schedules (area_id);

-- 2. FUNCTIONS --------------------------------------------------------------

-- The role of whoever is signed in. The security rules below use it.
create or replace function public.my_role() returns text
language sql stable security definer set search_path = '' as $$
  select role from public.profiles where id = (select auth.uid());
$$;

-- Creates the profile when someone signs up. New accounts are always residents.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  wanted text := new.raw_user_meta_data ->> 'area_id';
  area   bigint;
begin
  if wanted ~ '^[0-9]{1,9}$' then
    select id into area from public.areas where id = wanted::bigint;
  end if;
  insert into public.profiles (id, full_name, email, phone, address, area_id)
  values (new.id, left(coalesce(new.raw_user_meta_data ->> 'full_name', ''), 80), new.email,
          nullif(left(new.raw_user_meta_data ->> 'phone', 20), ''),
          nullif(left(new.raw_user_meta_data ->> 'address', 200), ''), area)
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists cleantrack_new_user on auth.users;
create trigger cleantrack_new_user after insert on auth.users
  for each row execute function public.handle_new_user();

-- Slows down spam: at most 10 reports per person per hour.
create or replace function public.limit_reports() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if new.reporter_id is not null and (
    select count(*) from public.reports
    where reporter_id = new.reporter_id and created_at > now() - interval '1 hour'
  ) >= 10 then
    raise exception 'You have sent 10 reports in the last hour. Please try again later.';
  end if;
  return new;
end $$;

drop trigger if exists cleantrack_limit_reports on public.reports;
create trigger cleantrack_limit_reports before insert on public.reports
  for each row execute function public.limit_reports();

-- Tells every official about a new report.
create or replace function public.notify_new_report() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.notifications (user_id, title, body, link)
  select id, 'New report: ' || new.category, new.location_text, new.code
  from public.profiles where role = 'official';
  return new;
end $$;

drop trigger if exists cleantrack_new_report on public.reports;
create trigger cleantrack_new_report after insert on public.reports
  for each row execute function public.notify_new_report();

-- Sends an announcement to everyone, or only to the area it is for.
create or replace function public.notify_announcement() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.notifications (user_id, title, body)
  select id, new.title, new.body from public.profiles
  where new.area_id is null or area_id = new.area_id;
  return new;
end $$;

drop trigger if exists cleantrack_announcement on public.announcements;
create trigger cleantrack_announcement after insert on public.announcements
  for each row execute function public.notify_announcement();

-- Officials: change a report's status, keep the history, tell the resident.
create or replace function public.update_report_status(p_report_id bigint, p_status text, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare r public.reports;
begin
  if public.my_role() is distinct from 'official' then
    raise exception 'Only barangay officials can update a report.';
  end if;
  update public.reports set status = p_status, updated_at = now()
  where id = p_report_id returning * into r;
  if r.id is null then raise exception 'That report no longer exists.'; end if;
  insert into public.report_updates (report_id, status, note)
  values (r.id, p_status, nullif(trim(p_note), ''));
  if r.reporter_id is not null then
    insert into public.notifications (user_id, title, body, link)
    values (r.reporter_id, 'Your report is now ' || p_status,
            coalesce(nullif(trim(p_note), ''), r.category || ', ' || r.location_text), r.code);
  end if;
end $$;

-- Collectors: record today's progress on a route assigned to them.
create or replace function public.update_collection(p_schedule_id bigint, p_status text, p_note text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  s     public.schedules;
  today date := (now() at time zone 'Asia/Manila')::date;
begin
  select * into s from public.schedules where id = p_schedule_id;
  if s.id is null then raise exception 'That schedule no longer exists.'; end if;
  if not (coalesce(public.my_role() = 'official', false)
          or coalesce(public.my_role() = 'collector' and s.collector_id = auth.uid(), false)) then
    raise exception 'This route is not assigned to you.';
  end if;
  if extract(dow from today) <> s.weekday then
    raise exception 'This route is not scheduled for today.';
  end if;
  insert into public.collection_runs (schedule_id, run_date, status, note)
  values (s.id, today, p_status, nullif(trim(p_note), ''))
  on conflict (schedule_id, run_date)
  do update set status = excluded.status, note = excluded.note, updated_at = now();
end $$;

-- Officials: make someone a collector or an official.
create or replace function public.set_user_role(p_user_id uuid, p_role text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if public.my_role() is distinct from 'official' then
    raise exception 'Only barangay officials can change roles.';
  end if;
  if p_user_id = auth.uid() then
    raise exception 'You cannot change your own role.';
  end if;
  update public.profiles set role = p_role where id = p_user_id;
  if p_role <> 'collector' then
    update public.schedules set collector_id = null where collector_id = p_user_id;
  end if;
end $$;

-- Emails the admin through Resend. It does nothing until the email settings are
-- filled in (see the setup guide), and a failed email never blocks the website.
create or replace function private.send_admin_email(p_subject text, p_body text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  api_key text := (select value from private.settings where key = 'resend_key');
  send_to text := (select value from private.settings where key = 'admin_email');
begin
  if api_key is null or send_to is null then return; end if;
  perform net.http_post(
    url := 'https://api.resend.com/emails',
    headers := jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || api_key),
    body := jsonb_build_object('from', 'CleanTrack <onboarding@resend.dev>', 'to', jsonb_build_array(send_to),
                               'subject', p_subject, 'text', p_body));
exception when others then
  raise warning 'CleanTrack email was not sent: %', sqlerrm;
end $$;

-- At most 3 applications per person per day.
create or replace function public.limit_collector_requests() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if (select count(*) from public.collector_requests
      where user_id = new.user_id and created_at > now() - interval '1 day') >= 3 then
    raise exception 'You have applied 3 times today. Please try again tomorrow.';
  end if;
  return new;
end $$;

drop trigger if exists cleantrack_limit_requests on public.collector_requests;
create trigger cleantrack_limit_requests before insert on public.collector_requests
  for each row execute function public.limit_collector_requests();

-- Tells every official, and emails the admin, about a new application.
-- The proof itself is not emailed: officials open it on the admin site.
create or replace function public.notify_collector_request() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  p    public.profiles;
  site text := (select rtrim(value, '/') from private.settings where key = 'site_url');
begin
  select * into p from public.profiles where id = new.user_id;
  insert into public.notifications (user_id, title, body, link)
  select id, 'Collector application: ' || p.full_name, new.job_title || ', ' || new.employer, 'requests'
  from public.profiles where role = 'official';
  perform private.send_admin_email(
    'CleanTrack: ' || p.full_name || ' applied to be a collector',
    concat_ws(E'\n',
      'Name: ' || p.full_name,
      'Email: ' || p.email,
      'Mobile: ' || coalesce(p.phone, 'not given'),
      'Address: ' || coalesce(p.address, 'not given'),
      'Job: ' || new.job_title,
      'Works for: ' || new.employer,
      'Note: ' || coalesce(new.note, 'none'),
      '',
      'Open the admin site to see the proof, then approve or reject within 24 hours.',
      site || '/admin.html#users'));
  return new;
end $$;

drop trigger if exists cleantrack_new_request on public.collector_requests;
create trigger cleantrack_new_request after insert on public.collector_requests
  for each row execute function public.notify_collector_request();

-- Officials: approve or reject an application. Only this gives the access.
create or replace function public.review_collector_request(p_request_id bigint, p_approve boolean, p_answer text default null)
returns void language plpgsql security definer set search_path = '' as $$
declare r public.collector_requests;
begin
  if public.my_role() is distinct from 'official' then
    raise exception 'Only barangay officials can review applications.';
  end if;
  update public.collector_requests
  set status = case when p_approve then 'Approved' else 'Rejected' end,
      answer = nullif(trim(p_answer), ''), reviewed_by = auth.uid(), reviewed_at = now()
  where id = p_request_id and status = 'Pending' returning * into r;
  if r.id is null then raise exception 'This application was already answered or no longer exists.'; end if;
  if p_approve then
    update public.profiles set role = 'collector' where id = r.user_id and role = 'resident';
  end if;
  insert into public.notifications (user_id, title, body, link)
  values (r.user_id, case when p_approve then 'You now have collector access' else 'Your collector application was not approved' end,
          coalesce(r.answer, 'Log in on the admin site to see your routes.'), 'apply');
end $$;

-- Removes one account. Reports are deleted too, or kept without a name.
-- Only the two functions below may call this.
create or replace function public.remove_account(p_user_id uuid, p_delete_reports boolean)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if p_delete_reports then
    delete from public.reports where reporter_id = p_user_id;
  end if;
  delete from auth.users where id = p_user_id;  -- also deletes the profile and notifications
end $$;

-- Everyone: delete your own account.
create or replace function public.delete_my_account(p_delete_reports boolean default false)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'Log in first.'; end if;
  if public.my_role() = 'official' and (select count(*) from public.profiles where role = 'official') = 1 then
    raise exception 'You are the only official. Give another person official access first, so the barangay is not locked out.';
  end if;
  perform public.remove_account(auth.uid(), p_delete_reports);
end $$;

-- Officials: delete someone else's account.
create or replace function public.delete_user(p_user_id uuid, p_delete_reports boolean default false)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if public.my_role() is distinct from 'official' then
    raise exception 'Only barangay officials can delete a user.';
  end if;
  if p_user_id = auth.uid() then
    raise exception 'Delete your own account under My account.';
  end if;
  perform public.remove_account(p_user_id, p_delete_reports);
end $$;

-- The first version had public totals and public tracking by code. Now each
-- resident sees only their own reports, and only officials see all of them.
drop function if exists public.report_stats();
drop function if exists public.recent_reports();
drop function if exists public.track_report(text);

-- 3. SECURITY RULES -----------------------------------------------------------
-- Row Level Security is what makes it safe to have the publishable key in a
-- public GitHub repository. Do not turn it off.

alter table public.areas           enable row level security;
alter table public.profiles        enable row level security;
alter table public.schedules       enable row level security;
alter table public.collection_runs enable row level security;
alter table public.reports         enable row level security;
alter table public.report_updates  enable row level security;
alter table public.announcements   enable row level security;
alter table public.notifications   enable row level security;
alter table public.collector_requests enable row level security;

-- Start from nothing, then allow only what each kind of user needs.
revoke all on public.areas, public.profiles, public.schedules, public.collection_runs, public.reports,
              public.report_updates, public.announcements, public.notifications from anon, authenticated;
grant all on public.areas, public.profiles, public.schedules, public.collection_runs, public.reports,
             public.report_updates, public.announcements, public.notifications to service_role;

revoke all on public.collector_requests from anon, authenticated;
grant all on public.collector_requests to service_role;
grant select on public.collector_requests to authenticated;
grant insert (employer, job_title, note, proof_path) on public.collector_requests to authenticated;

grant select on public.areas, public.collection_runs, public.announcements to anon, authenticated;
grant select (id, area_id, weekday, start_time, end_time, waste_types) on public.schedules to anon;
grant select on public.schedules, public.profiles, public.reports, public.report_updates, public.notifications to authenticated;

grant insert, update, delete on public.areas, public.schedules to authenticated;
grant insert, delete on public.announcements to authenticated;
grant insert (category, description, area_id, location_text, lat, lng, photo_path) on public.reports to authenticated;
grant delete on public.reports to authenticated;
grant update (full_name, phone, address, area_id) on public.profiles to authenticated;   -- never the role
grant update (read) on public.notifications to authenticated;

drop policy if exists "anyone reads areas" on public.areas;
create policy "anyone reads areas" on public.areas for select using (true);
drop policy if exists "officials manage areas" on public.areas;
create policy "officials manage areas" on public.areas for all to authenticated
  using ((select public.my_role()) = 'official') with check ((select public.my_role()) = 'official');

drop policy if exists "anyone reads schedules" on public.schedules;
create policy "anyone reads schedules" on public.schedules for select using (true);
drop policy if exists "officials manage schedules" on public.schedules;
create policy "officials manage schedules" on public.schedules for all to authenticated
  using ((select public.my_role()) = 'official') with check ((select public.my_role()) = 'official');

drop policy if exists "anyone reads collection progress" on public.collection_runs;
create policy "anyone reads collection progress" on public.collection_runs for select using (true);

drop policy if exists "anyone reads announcements" on public.announcements;
create policy "anyone reads announcements" on public.announcements for select using (true);
drop policy if exists "officials manage announcements" on public.announcements;
create policy "officials manage announcements" on public.announcements for all to authenticated
  using ((select public.my_role()) = 'official') with check ((select public.my_role()) = 'official');

drop policy if exists "read own profile, officials read all" on public.profiles;
create policy "read own profile, officials read all" on public.profiles for select to authenticated
  using (id = (select auth.uid()) or (select public.my_role()) = 'official');
drop policy if exists "update own profile" on public.profiles;
create policy "update own profile" on public.profiles for update to authenticated
  using (id = (select auth.uid())) with check (id = (select auth.uid()));

drop policy if exists "read own reports, officials read all" on public.reports;
create policy "read own reports, officials read all" on public.reports for select to authenticated
  using (reporter_id = (select auth.uid()) or (select public.my_role()) = 'official');
drop policy if exists "send a report as yourself" on public.reports;
create policy "send a report as yourself" on public.reports for insert to authenticated
  with check (reporter_id = (select auth.uid())
    and (photo_path is null or photo_path like (select auth.uid())::text || '/%'));
drop policy if exists "officials delete reports" on public.reports;
create policy "officials delete reports" on public.reports for delete to authenticated
  using ((select public.my_role()) = 'official');

drop policy if exists "read updates on reports you can see" on public.report_updates;
create policy "read updates on reports you can see" on public.report_updates for select to authenticated
  using (exists (select 1 from public.reports r where r.id = report_id));

drop policy if exists "read own applications, officials read all" on public.collector_requests;
create policy "read own applications, officials read all" on public.collector_requests for select to authenticated
  using (user_id = (select auth.uid()) or (select public.my_role()) = 'official');
drop policy if exists "residents apply as themselves" on public.collector_requests;
create policy "residents apply as themselves" on public.collector_requests for insert to authenticated
  with check (user_id = (select auth.uid()) and (select public.my_role()) = 'resident'
    and proof_path like (select auth.uid())::text || '/%');

drop policy if exists "read own notifications" on public.notifications;
create policy "read own notifications" on public.notifications for select to authenticated
  using (user_id = (select auth.uid()));
drop policy if exists "mark own notifications read" on public.notifications;
create policy "mark own notifications read" on public.notifications for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

revoke execute on function public.my_role(), public.handle_new_user(), public.limit_reports(),
  public.notify_new_report(), public.notify_announcement(), public.update_report_status(bigint, text, text),
  public.update_collection(bigint, text, text), public.set_user_role(uuid, text),
  public.remove_account(uuid, boolean), public.delete_my_account(boolean), public.delete_user(uuid, boolean),
  public.limit_collector_requests(), public.notify_collector_request(), public.review_collector_request(bigint, boolean, text)
  from public, anon, authenticated;
grant execute on function public.my_role(), public.update_report_status(bigint, text, text),
  public.update_collection(bigint, text, text), public.set_user_role(uuid, text),
  public.delete_my_account(boolean), public.delete_user(uuid, boolean),
  public.review_collector_request(bigint, boolean, text) to authenticated;
revoke execute on function private.send_admin_email(text, text) from public, anon, authenticated;

-- 4. PHOTO STORAGE --------------------------------------------------------------
-- A private bucket: only the sender and the officials can open a photo.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('report-photos', 'report-photos', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists "cleantrack upload own photo" on storage.objects;
create policy "cleantrack upload own photo" on storage.objects for insert to authenticated
  with check (bucket_id = 'report-photos' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "cleantrack view photo" on storage.objects;
create policy "cleantrack view photo" on storage.objects for select to authenticated
  using (bucket_id = 'report-photos'
    and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.my_role()) = 'official'));
drop policy if exists "cleantrack delete own photo" on storage.objects;
create policy "cleantrack delete own photo" on storage.objects for delete to authenticated
  using (bucket_id = 'report-photos' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "cleantrack officials delete photo" on storage.objects;
create policy "cleantrack officials delete photo" on storage.objects for delete to authenticated
  using (bucket_id = 'report-photos' and (select public.my_role()) = 'official');

-- Proof of work is private too: only the sender and the officials can open it.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('job-proofs', 'job-proofs', false, 5242880, array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
on conflict (id) do nothing;

drop policy if exists "cleantrack upload own proof" on storage.objects;
create policy "cleantrack upload own proof" on storage.objects for insert to authenticated
  with check (bucket_id = 'job-proofs' and (storage.foldername(name))[1] = (select auth.uid())::text);
drop policy if exists "cleantrack view proof" on storage.objects;
create policy "cleantrack view proof" on storage.objects for select to authenticated
  using (bucket_id = 'job-proofs'
    and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.my_role()) = 'official'));
drop policy if exists "cleantrack delete proof" on storage.objects;
create policy "cleantrack delete proof" on storage.objects for delete to authenticated
  using (bucket_id = 'job-proofs'
    and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.my_role()) = 'official'));

-- 5. REMOVE THE OLD SAMPLE DATA ----------------------------------------------------
-- Runs only once, on a database made with the first version. It deletes the 25
-- sample reports, the welcome announcement, the sample Monday and Thursday
-- schedule, and any sample purok that no real person or report uses.

do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'reports' and column_name = 'is_sample') then
    delete from public.reports where is_sample;
    delete from public.announcements where title = 'Welcome to CleanTrack';
    delete from public.schedules s using public.areas a
    where a.id = s.area_id and s.collector_id is null
      and a.name in ('Purok 1', 'Purok 2', 'Purok 3', 'Purok 4', 'Purok 5', 'Purok 6')
      and (s.weekday, s.waste_types) in ((1, array['Biodegradable', 'Residual']), (4, array['Recyclable', 'Residual']))
      and (s.start_time, s.end_time) in ((time '06:00', time '08:00'), (time '08:30', time '10:30'));
    delete from public.areas a
    where a.name in ('Purok 1', 'Purok 2', 'Purok 3', 'Purok 4', 'Purok 5', 'Purok 6')
      and not exists (select 1 from public.schedules where area_id = a.id)
      and not exists (select 1 from public.profiles where area_id = a.id)
      and not exists (select 1 from public.reports where area_id = a.id);
    alter table public.reports drop column is_sample;
  end if;
end $$;

-- Tell the API to notice the new tables right away.
notify pgrst, 'reload schema';

select 'CleanTrack database is ready.' as result;
