-- =====================================================================
-- MTC খরচ হিসাব — Supabase ডাটাবেস
-- Supabase Dashboard → SQL Editor → New query → এই পুরো ফাইল পেস্ট করে Run চাপুন।
-- একাধিকবার চালালেও সমস্যা নেই।
-- =====================================================================

-- ---------- টেবিল ----------
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  role text not null default 'member' check (role in ('admin','member')),
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.categories (
  id bigint generated always as identity primary key,
  name text not null unique,
  active boolean not null default true,
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);

-- খাতের আইকন (ইমোজি)
alter table public.categories add column if not exists icon text;

create table if not exists public.expenses (
  id bigint generated always as identity primary key,
  user_id uuid not null default auth.uid() references public.profiles(id),
  category_id bigint not null references public.categories(id),
  expense_date date not null,
  amount numeric(12,2) not null check (amount > 0),
  description text not null default '' check (length(description) <= 500),
  receipt_path text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists expenses_date_idx on public.expenses(expense_date);

-- ---------- নতুন ইউজার তৈরি হলে নিজে থেকে profile তৈরি ----------
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- নিরাপত্তার জন্য নতুন ইউজার "নিষ্ক্রিয়" থাকে; এডমিন "সদস্য" পাতা থেকে সক্রিয় করবেন
  insert into public.profiles (id, full_name, active)
  values (new.id, coalesce(new.raw_user_meta_data->>'full_name', split_part(new.email, '@', 1)), false)
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();
-- আগে থেকে থাকা ইউজারদের জন্যও profile
insert into public.profiles (id, full_name, active)
  select id, split_part(email, '@', 1), false from auth.users on conflict (id) do nothing;

-- ---------- সাহায্যকারী ফাংশন ----------
create or replace function public.is_active_user() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and active)
$$;
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and active and role = 'admin')
$$;

create or replace function public.touch_updated_at() returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end $$;
drop trigger if exists expenses_touch on public.expenses;
create trigger expenses_touch before update on public.expenses
  for each row execute function public.touch_updated_at();

-- সদস্য অন্য কারো নামে খরচ দিতে বা খরচের মালিক বদলাতে পারবে না
create or replace function public.guard_expense_owner() returns trigger language plpgsql as $$
begin
  if tg_op = 'UPDATE' and new.user_id <> old.user_id then
    raise exception 'খরচের মালিক বদলানো যাবে না';
  end if;
  if new.expense_date > (now() at time zone 'Asia/Riyadh')::date then
    raise exception 'ভবিষ্যতের তারিখে খরচ দেওয়া যাবে না';
  end if;
  return new;
end $$;
drop trigger if exists expenses_guard on public.expenses;
create trigger expenses_guard before insert or update on public.expenses
  for each row execute function public.guard_expense_owner();

-- মাসভিত্তিক মোট (ড্যাশবোর্ডের জন্য)
create or replace function public.monthly_totals(max_months int default 12)
returns table (month text, total numeric, entries bigint)
language sql stable security invoker as $$
  select to_char(expense_date, 'YYYY-MM') as month, sum(amount), count(*)
  from public.expenses group by 1 order by 1 desc limit max_months
$$;

-- ---------- নিরাপত্তা নিয়ম (Row Level Security) ----------
alter table public.profiles   enable row level security;
alter table public.categories enable row level security;
alter table public.expenses   enable row level security;

drop policy if exists "profiles read"   on public.profiles;
drop policy if exists "profiles admin"  on public.profiles;
create policy "profiles read"  on public.profiles for select to authenticated using (id = auth.uid() or public.is_active_user());
create policy "profiles admin" on public.profiles for update to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "categories read"  on public.categories;
drop policy if exists "categories admin" on public.categories;
create policy "categories read"  on public.categories for select to authenticated using (public.is_active_user());
create policy "categories admin" on public.categories for all    to authenticated using (public.is_admin()) with check (public.is_admin());

drop policy if exists "expenses read"   on public.expenses;
drop policy if exists "expenses insert" on public.expenses;
drop policy if exists "expenses update" on public.expenses;
drop policy if exists "expenses delete" on public.expenses;
-- সব সক্রিয় সদস্য সবার খরচ দেখতে পারবে
create policy "expenses read"   on public.expenses for select to authenticated using (public.is_active_user());
-- শুধু নিজের নামে খরচ যোগ
create policy "expenses insert" on public.expenses for insert to authenticated with check (public.is_active_user() and user_id = auth.uid());
-- নিজের খরচ, বা এডমিন হলে সবার খরচ এডিট/মুছতে পারবে
create policy "expenses update" on public.expenses for update to authenticated
  using (public.is_active_user() and (user_id = auth.uid() or public.is_admin()))
  with check (public.is_active_user() and (user_id = auth.uid() or public.is_admin()));
create policy "expenses delete" on public.expenses for delete to authenticated
  using (public.is_active_user() and (user_id = auth.uid() or public.is_admin()));

-- ---------- রসিদের ছবি রাখার জায়গা (Storage) ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('receipts', 'receipts', false, 8388608,
        array['image/jpeg','image/png','image/webp','image/heic','image/heif','application/pdf'])
on conflict (id) do nothing;

drop policy if exists "receipts read"   on storage.objects;
drop policy if exists "receipts upload" on storage.objects;
drop policy if exists "receipts delete" on storage.objects;
create policy "receipts read" on storage.objects for select to authenticated
  using (bucket_id = 'receipts' and public.is_active_user());
-- প্রত্যেকে নিজের ফোল্ডারে (user id) আপলোড করবে
create policy "receipts upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'receipts' and public.is_active_user() and (storage.foldername(name))[1] = auth.uid()::text);
create policy "receipts delete" on storage.objects for delete to authenticated
  using (bucket_id = 'receipts' and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin()));

-- ---------- শুরুর খাতগুলো (প্রথমবার) ----------
insert into public.categories (name, sort_order)
select n, o from (values
  ('খাবার (Food)', 1), ('যাতায়াত (Transport)', 2), ('জ্বালানি (Fuel)', 3),
  ('নির্মাণ সামগ্রী (Materials)', 4), ('শ্রমিক মজুরি (Labour)', 5),
  ('যন্ত্রপাতি ভাড়া (Equipment)', 6), ('অফিস খরচ (Office)', 7), ('অন্যান্য (Other)', 8)
) v(n, o)
where not exists (select 1 from public.categories);

-- =====================================================================
-- প্রথম এডমিন বানানো: ইউজার তৈরির পর নিচের লাইনে নিজের ইমেইল বসিয়ে আলাদা করে চালান
-- update public.profiles set role = 'admin', active = true, full_name = 'Admin'
--   where id = (select id from auth.users where email = 'your-email@example.com');
-- =====================================================================

-- ---------- মুছে ফেলা খরচ এডমিনের কাছে থাকে (deleted-history.sql এর মতোই) ----------
alter table public.expenses add column if not exists deleted_at timestamptz;
alter table public.expenses add column if not exists deleted_by uuid references public.profiles(id);
create index if not exists expenses_deleted_idx on public.expenses(deleted_at);

-- মুছে ফেলা খরচ শুধু এডমিন দেখবেন
drop policy if exists "expenses read" on public.expenses;
create policy "expenses read" on public.expenses for select to authenticated
  using (public.is_active_user() and (deleted_at is null or public.is_admin()));

-- আসল (স্থায়ী) মুছে ফেলা শুধু এডমিন পারবেন
drop policy if exists "expenses delete" on public.expenses;
create policy "expenses delete" on public.expenses for delete to authenticated
  using (public.is_admin());

-- সদস্য সরাসরি deleted_at বদলাতে বা মুছে ফেলা খরচ এডিট করতে পারবে না
create or replace function public.guard_expense_soft_delete() returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('mtc.soft_delete', true), '') <> 'on' and not public.is_admin()
     and (old.deleted_at is not null or new.deleted_at is distinct from old.deleted_at
          or new.deleted_by is distinct from old.deleted_by) then
    raise exception 'মুছে ফেলা খরচ শুধু এডমিন বদলাতে পারবেন';
  end if;
  if new.deleted_at is null then new.deleted_by := null; end if;
  return new;
end $$;
drop trigger if exists expenses_soft_delete on public.expenses;
create trigger expenses_soft_delete before update on public.expenses
  for each row execute function public.guard_expense_soft_delete();

-- "মুছুন" বাটন এই ফাংশন চালায়: নিজের খরচ (এডমিন হলে যেকোনো খরচ) মুছে ফেলা তালিকায় যায়
create or replace function public.delete_expense(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_active_user() then raise exception 'অনুমতি নেই'; end if;
  perform set_config('mtc.soft_delete', 'on', true);
  update public.expenses set deleted_at = now(), deleted_by = auth.uid()
   where id = p_id and deleted_at is null and (user_id = auth.uid() or public.is_admin());
  if not found then raise exception 'এই খরচ মোছার অনুমতি আপনার নেই'; end if;
end $$;
revoke all on function public.delete_expense(bigint) from public, anon;
grant execute on function public.delete_expense(bigint) to authenticated;

-- মাসভিত্তিক মোট থেকে মুছে ফেলা খরচ বাদ
create or replace function public.monthly_totals(max_months int default 12)
returns table (month text, total numeric, entries bigint)
language sql stable security invoker as $$
  select to_char(expense_date, 'YYYY-MM') as month, sum(amount), count(*)
  from public.expenses where deleted_at is null group by 1 order by 1 desc limit max_months
$$;

-- রসিদের ছবি শুধু এডমিন মুছতে পারবেন
drop policy if exists "receipts delete" on storage.objects;
create policy "receipts delete" on storage.objects for delete to authenticated
  using (bucket_id = 'receipts' and public.is_admin());

notify pgrst, 'reload schema';

-- ---------- খরচ এডিট ও মোছা শুধু এডমিন (admin-only-edit.sql এর মতোই) ----------
drop policy if exists "expenses update" on public.expenses;
create policy "expenses update" on public.expenses for update to authenticated
  using (public.is_admin()) with check (public.is_admin());

-- "মুছুন" (মুছে ফেলা তালিকায় পাঠানো) — শুধু এডমিন
create or replace function public.delete_expense(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'খরচ মোছার অনুমতি শুধু এডমিনের'; end if;
  perform set_config('mtc.soft_delete', 'on', true);
  update public.expenses set deleted_at = now(), deleted_by = auth.uid()
   where id = p_id and deleted_at is null;
  if not found then raise exception 'খরচটি পাওয়া যায়নি'; end if;
end $$;
revoke all on function public.delete_expense(bigint) from public, anon;
grant execute on function public.delete_expense(bigint) to authenticated;

notify pgrst, 'reload schema';

-- ---------- ভিউয়ার (Viewer): শুধু দেখতে পারবে, খরচ যোগ/এডিট/মোছা কিছুই না ----------
alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles add constraint profiles_role_check check (role in ('admin', 'member', 'viewer'));

-- খরচ যোগ করতে পারবে শুধু সক্রিয় এডমিন ও সদস্য (ভিউয়ার না)
create or replace function public.can_add_expense() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from profiles where id = auth.uid() and active and role in ('admin', 'member'))
$$;
drop policy if exists "expenses insert" on public.expenses;
create policy "expenses insert" on public.expenses for insert to authenticated
  with check (public.can_add_expense() and user_id = auth.uid());
drop policy if exists "receipts upload" on storage.objects;
create policy "receipts upload" on storage.objects for insert to authenticated
  with check (bucket_id = 'receipts' and public.can_add_expense() and (storage.foldername(name))[1] = auth.uid()::text);
