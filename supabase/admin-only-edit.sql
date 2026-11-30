-- =====================================================================
-- MTC খরচ হিসাব — খরচ এডিট ও মোছা শুধু এডমিন পারবেন
-- সদস্যরা শুধু নতুন খরচ যোগ করতে পারবে; ভুল হলে এডমিনকে জানাবে।
-- Supabase → SQL Editor → New query → এই পুরো ফাইল পেস্ট করে Run। একাধিকবার চালালেও সমস্যা নেই।
-- (আগের মতো সদস্যদের নিজের খরচ এডিট/মোছার সুযোগ ফেরত দিতে চাইলে deleted-history.sql আবার চালান
--  আর নিচের "expenses update" অংশটা schema.sql থেকে চালান।)
-- =====================================================================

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
