create table public.task_payment_arrangements (
  task_id uuid primary key references public.tasks(id) on delete cascade,
  taskee_choice text check (taskee_choice in ('direct')),
  tasker_choice text check (tasker_choice in ('direct')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.task_payment_arrangements enable row level security;

create policy "Task participants can view payment arrangement"
on public.task_payment_arrangements
for select
to authenticated
using (
  exists (
    select 1
    from public.tasks t
    where t.id = task_payment_arrangements.task_id
      and (t.user_id = (select auth.uid()) or t.runner_id = (select auth.uid()))
  )
);

grant select on public.task_payment_arrangements to authenticated;
revoke insert, update, delete on public.task_payment_arrangements from anon, authenticated;
revoke all on public.task_payment_arrangements from anon;

create or replace function public.set_task_payment_choice(p_task_id uuid, p_choice text)
returns table (
  taskee_choice text,
  tasker_choice text,
  agreement_status text
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_poster uuid;
  v_runner uuid;
  v_other uuid;
  v_taskee_choice text;
  v_tasker_choice text;
  v_status text;
begin
  if auth.uid() is null then
    raise exception 'You must be signed in.';
  end if;

  if p_choice is distinct from 'direct' then
    raise exception 'StudTask Protected Payment is not available yet. You can currently select Direct Payment.';
  end if;

  select t.user_id, t.runner_id
    into v_poster, v_runner
  from public.tasks t
  where t.id = p_task_id
  for update;

  if not found or v_runner is null then
    raise exception 'This task does not have an assigned Tasker.';
  end if;

  if auth.uid() <> v_poster and auth.uid() <> v_runner then
    raise exception 'Only the Taskee and assigned Tasker can choose the payment arrangement.';
  end if;

  if auth.uid() = v_poster then
    v_other := v_runner;
    insert into public.task_payment_arrangements as a (task_id, taskee_choice, updated_at)
    values (p_task_id, p_choice, now())
    on conflict (task_id) do update
      set taskee_choice = excluded.taskee_choice,
          updated_at = now();
  else
    v_other := v_poster;
    insert into public.task_payment_arrangements as a (task_id, tasker_choice, updated_at)
    values (p_task_id, p_choice, now())
    on conflict (task_id) do update
      set tasker_choice = excluded.tasker_choice,
          updated_at = now();
  end if;

  select a.taskee_choice, a.tasker_choice
    into v_taskee_choice, v_tasker_choice
  from public.task_payment_arrangements a
  where a.task_id = p_task_id;

  v_status := case
    when v_taskee_choice is null or v_tasker_choice is null then 'awaiting_agreement'
    when v_taskee_choice = v_tasker_choice then 'agreed'
    else 'choice_mismatch'
  end;

  insert into public.notifications (user_id, task_id, type, title, message)
  values (
    v_other,
    p_task_id,
    'payment_arrangement_updated',
    'Payment arrangement updated',
    case
      when v_status = 'agreed' then 'The payment arrangement is now agreed: Direct Payment.'
      when v_status = 'choice_mismatch' then 'The other participant changed their payment choice. Please review the arrangement.'
      else 'The other participant selected Direct Payment. Confirm your choice in the task chat.'
    end
  );

  return query select v_taskee_choice, v_tasker_choice, v_status;
end;
$function$;

revoke all on function public.set_task_payment_choice(uuid, text) from public, anon;
grant execute on function public.set_task_payment_choice(uuid, text) to authenticated;
