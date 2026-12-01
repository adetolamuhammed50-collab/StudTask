-- Migration: optional task funding and instant moderation
-- Tasks publish immediately in pending-review state. Admins receive a notification and can approve or remove.

CREATE OR REPLACE FUNCTION private.notify_admin_new_task()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  insert into public.notifications(user_id,task_id,type,title,message,is_read)
  select a.user_id,new.id,'admin_task_posted','New task posted',
         'A new task "' || left(new.title,120) || '" was posted and is live. Review it against the StudTask guidelines.',
         false
  from public.admin_users a;
  return new;
end;
$function$


CREATE OR REPLACE FUNCTION public.create_task_with_funding(p_title text, p_description text, p_category text, p_location text, p_budget numeric, p_deadline timestamp with time zone, p_university_id uuid DEFAULT NULL::uuid, p_university_other text DEFAULT NULL::text, p_campus_id uuid DEFAULT NULL::uuid, p_campus_other text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid := auth.uid();
  task_id uuid;
begin
  if uid is null then raise exception 'Not authenticated.'; end if;
  if trim(coalesce(p_title,''))='' or trim(coalesce(p_description,''))='' or trim(coalesce(p_category,''))='' or trim(coalesce(p_location,''))='' then
    raise exception 'All task details are required.';
  end if;
  if p_budget is null or p_budget<=0 then raise exception 'Budget must be greater than zero.'; end if;
  if p_deadline is null or p_deadline<=now() then raise exception 'Deadline must be in the future.'; end if;
  if exists(
    select 1 from public.user_moderation
    where user_id=uid and status='banned'
      and (ban_type='permanent' or (ban_type='temporary' and banned_until is not null and banned_until>now()))
  ) then raise exception 'Account restricted.'; end if;

  insert into public.tasks(
    user_id,title,description,category,location,budget,deadline,status,moderation_status,
    university_id,university_other,campus_id,campus_other
  )
  values(
    uid,trim(p_title),trim(p_description),trim(p_category),trim(p_location),p_budget,p_deadline,
    'open','pending',p_university_id,nullif(trim(coalesce(p_university_other,'')),''),
    p_campus_id,nullif(trim(coalesce(p_campus_other,'')),'')
  )
  returning id into task_id;

  return task_id;
end;
$function$


CREATE OR REPLACE FUNCTION public.get_smart_task_recommendations(p_limit integer DEFAULT 12)
 RETURNS TABLE(id uuid, title text, description text, category text, location text, budget numeric, deadline timestamp with time zone, university_id uuid, campus_id uuid, score integer, reasons text[])
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  uid uuid:=auth.uid();
  avg_budget numeric;
begin
  if uid is null then raise exception 'Authentication required'; end if;
  p_limit:=least(greatest(coalesce(p_limit,12),1),30);

  select avg(x.budget) into avg_budget
  from (
    select t.budget from public.saved_tasks s join public.tasks t on t.id=s.task_id where s.user_id=uid
    union all
    select t.budget from public.task_applications a join public.tasks t on t.id=a.task_id where a.runner_id=uid
  ) x;

  return query
  with prefs as (
    select p.university_id,p.campus_id,lower(trim(coalesce(p.location,''))) as user_location
    from public.profiles p where p.id=uid
  ),
  category_counts as (
    select t.category,count(*)::integer as cnt
    from (
      select s.task_id from public.saved_tasks s where s.user_id=uid
      union all
      select a.task_id from public.task_applications a where a.runner_id=uid
      union all
      select t0.id as task_id from public.tasks t0 where t0.runner_id=uid and t0.status='completed'
    ) x
    join public.tasks t on t.id=x.task_id
    where t.category is not null and trim(t.category)<>''
    group by t.category
  ),
  candidates as (
    select t.*,
      (case when p.university_id is not null and t.university_id=p.university_id then 40 else 0 end)+
      (case when p.campus_id is not null and t.campus_id=p.campus_id then 30 else 0 end)+
      (case when p.user_location<>'' and lower(trim(coalesce(t.location,'')))=p.user_location then 15 else 0 end)+
      (case when coalesce(cc.cnt,0)>0 then least(20,cc.cnt*5) else 0 end)+
      (case when avg_budget is not null and t.budget between avg_budget*.7 and avg_budget*1.3 then 10 else 0 end)+
      (case when t.created_at >= now()-interval '48 hours' then 5 else 0 end) as calc_score,
      array_remove(array[
        case when p.university_id is not null and t.university_id=p.university_id then 'Your university' end,
        case when p.campus_id is not null and t.campus_id=p.campus_id then 'Your campus' end,
        case when p.user_location<>'' and lower(trim(coalesce(t.location,'')))=p.user_location then 'Your location' end,
        case when coalesce(cc.cnt,0)>0 then 'Matches your task interests' end,
        case when avg_budget is not null and t.budget between avg_budget*.7 and avg_budget*1.3 then 'Fits your usual budget range' end,
        case when t.created_at >= now()-interval '48 hours' then 'Recently posted' end
      ],null) as calc_reasons
    from public.tasks t
    cross join prefs p
    left join category_counts cc on cc.category=t.category
    where t.status='open'
      and t.moderation_status in ('pending','approved')
      and t.deadline is not null
      and t.deadline>=now()
      and t.user_id<>uid
      and not exists(select 1 from public.task_applications a where a.task_id=t.id and a.runner_id=uid)
      and not exists(
        select 1 from public.user_blocks b
        where (b.blocker_id=uid and b.blocked_id=t.user_id)
           or (b.blocker_id=t.user_id and b.blocked_id=uid)
      )
      and not exists(
        select 1 from public.user_moderation um
        where um.user_id=t.user_id and um.status='banned'
          and (um.ban_type='permanent' or (um.ban_type='temporary' and um.banned_until is not null and um.banned_until>now()))
      )
  )
  select c.id,c.title,c.description,c.category,c.location,c.budget,c.deadline,c.university_id,c.campus_id,c.calc_score,c.calc_reasons
  from candidates c
  where c.calc_score>0
  order by c.calc_score desc,c.deadline asc,c.created_at desc
  limit p_limit;
end;
$function$


CREATE OR REPLACE FUNCTION public.save_task(p_task_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if auth.uid() is null then raise exception 'Authentication required.'; end if;
  if not exists (
    select 1 from public.tasks t
    where t.id = p_task_id
      and t.status = 'open'
      and t.moderation_status in ('pending','approved')
      and t.deadline >= now()
  ) then raise exception 'This task is not available to save.'; end if;
  insert into public.saved_tasks(user_id, task_id)
  values (auth.uid(), p_task_id)
  on conflict (user_id, task_id) do nothing;
end;
$function$


CREATE OR REPLACE FUNCTION public.select_task_runner(target_task_id uuid, target_application_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_uid uuid := auth.uid();
  v_task public.tasks%rowtype;
  v_application public.task_applications%rowtype;
  v_payment public.task_payments%rowtype;
  v_has_payment boolean := false;
begin
  if v_uid is null then raise exception 'AUTH_REQUIRED'; end if;

  select * into v_task
  from public.tasks
  where id = target_task_id
  for update;
  if not found then raise exception 'TASK_NOT_FOUND'; end if;
  if v_task.user_id <> v_uid then raise exception 'NOT_TASK_OWNER'; end if;
  if v_task.status <> 'open' then raise exception 'TASK_NOT_OPEN'; end if;
  if v_task.moderation_status not in ('pending','approved') then raise exception 'TASK_NOT_AVAILABLE'; end if;
  if v_task.deadline <= now() then raise exception 'TASK_DEADLINE_PASSED'; end if;

  select * into v_application
  from public.task_applications
  where id = target_application_id
    and task_id = target_task_id
  for update;
  if not found then raise exception 'APPLICATION_NOT_FOUND'; end if;
  if v_application.status <> 'pending' then raise exception 'APPLICATION_NOT_PENDING'; end if;
  if v_application.runner_id = v_uid then raise exception 'OWNER_CANNOT_BE_RUNNER'; end if;

  select * into v_payment
  from public.task_payments
  where task_id = target_task_id
  for update;
  v_has_payment := found;

  -- A locked legacy/escrow payment is still validated. A task with no payment
  -- record is a valid direct-payment task and can proceed without wallet funds.
  if v_has_payment then
    if v_payment.status <> 'locked' then raise exception 'TASK_PAYMENT_NOT_AVAILABLE'; end if;
    if v_payment.poster_id <> v_task.user_id or v_payment.amount <> v_task.budget then
      raise exception 'TASK_PAYMENT_INTEGRITY_FAILED';
    end if;
  end if;

  if v_task.runner_id is not null and v_task.runner_id <> v_application.runner_id then
    raise exception 'TASK_SELECTION_CONFLICT';
  end if;

  perform set_config('app.allow_task_system_update','on',true);

  update public.tasks
  set runner_id = v_application.runner_id,
      status = 'accepted'
  where id = target_task_id
    and status = 'open';

  if not found then raise exception 'TASK_SELECTION_CONFLICT'; end if;

  if v_has_payment then
    update public.task_payments
    set runner_id = v_application.runner_id
    where task_id = target_task_id
      and status = 'locked';
  end if;

  update public.task_applications
  set status = case when id = target_application_id then 'selected' else 'rejected' end
  where task_id = target_task_id
    and status = 'pending';

  return true;
end;
$function$



drop policy if exists "Users can view tasks" on public.tasks;
create policy "Users can view tasks" on public.tasks for select
using (((moderation_status in ('pending','approved')) and status='open') or user_id=(select auth.uid()) or runner_id=(select auth.uid()));

drop policy if exists "Users can accept open tasks" on public.tasks;
create policy "Users can accept open tasks" on public.tasks for update
using (user_id<>(select auth.uid()) and status='open' and moderation_status in ('pending','approved'))
with check (status='accepted' and moderation_status in ('pending','approved') and runner_id=(select auth.uid()));

drop policy if exists "Runners can submit tasks for verification" on public.tasks;
create policy "Runners can submit tasks for verification" on public.tasks for update
using (runner_id=(select auth.uid()) and status='in_progress' and moderation_status in ('pending','approved'))
with check (runner_id=(select auth.uid()) and status='awaiting_verification' and moderation_status in ('pending','approved'));

drop policy if exists "Runners can start accepted tasks" on public.tasks;
create policy "Runners can start accepted tasks" on public.tasks for update
using (runner_id=(select auth.uid()) and status='accepted' and moderation_status in ('pending','approved'))
with check (runner_id=(select auth.uid()) and status='in_progress' and moderation_status in ('pending','approved'));

revoke all on function private.notify_admin_new_task() from public, anon, authenticated;
drop trigger if exists notify_admin_after_task_posted on public.tasks;
create trigger notify_admin_after_task_posted after insert on public.tasks
for each row execute function private.notify_admin_new_task();
