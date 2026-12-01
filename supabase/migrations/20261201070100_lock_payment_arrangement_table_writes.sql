revoke all on table public.task_payment_arrangements from public, anon, authenticated;
grant select on table public.task_payment_arrangements to authenticated;
alter publication supabase_realtime add table public.task_payment_arrangements;