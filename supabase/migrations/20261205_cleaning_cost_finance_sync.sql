begin;

-- 1) Keep an immutable link from the recognized cleaning cost to its task.
alter table public.finance_transactions
  add column if not exists source_cleaning_task_id uuid
  references public.cleaning_tasks(id) on delete set null;

create unique index if not exists finance_transactions_source_cleaning_task_uidx
  on public.finance_transactions(source_cleaning_task_id)
  where source_cleaning_task_id is not null;

-- An accrued cleaning cost is recognized when the work is completed, not when cash is paid.
-- It therefore has no payment method. Actual payments remain separate cash/bank transactions.
alter table public.finance_transactions
  alter column payment_method drop not null;

-- 2) Reclassify historical cleaner-payment rows so they are not counted twice in P&L.
update public.finance_transactions f
set category = 'Təmizlik ödənişi'
where f.category = 'Təmizlik haqqı'
  and f.id in (
    select distinct p.finance_transaction_id
    from public.cleaning_task_payments p
    where p.finance_transaction_id is not null
  );

-- 3) Idempotent task-cost synchronizer. Uses the authenticated caller's RLS context.
create or replace function public.sync_cleaning_task_finance_expense()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_employee_name text;
  v_description text;
begin
  if new.status = 'completed' and coalesce(new.amount, 0) > 0 then
    if new.employee_id is not null then
      select e.full_name
        into v_employee_name
      from public.employees e
      where e.id = new.employee_id;
    end if;

    v_description := concat_ws(
      ' - ',
      nullif(btrim(coalesce(new.house_name, '')), ''),
      case when new.house_type = 'aframe' then 'A-Frame' else 'Skandinav' end,
      nullif(btrim(coalesce(v_employee_name, '')), ''),
      'təmizlik xidməti'
    );

    insert into public.finance_transactions (
      owner_id,
      transaction_type,
      category,
      amount,
      payment_method,
      description,
      transaction_date,
      expense_scope,
      source_cleaning_task_id
    )
    values (
      new.owner_id,
      'expense',
      'Təmizlik haqqı',
      greatest(coalesce(new.amount, 0), 0),
      null,
      v_description,
      new.task_date,
      'business',
      new.id
    )
    on conflict (source_cleaning_task_id)
      where source_cleaning_task_id is not null
    do update set
      owner_id = excluded.owner_id,
      transaction_type = 'expense',
      category = 'Təmizlik haqqı',
      amount = excluded.amount,
      payment_method = null,
      description = excluded.description,
      transaction_date = excluded.transaction_date,
      expense_scope = 'business';
  else
    -- If a completed task is reopened, retain its audit row but neutralize its cost.
    update public.finance_transactions
    set amount = 0
    where source_cleaning_task_id = new.id
      and owner_id = new.owner_id
      and category = 'Təmizlik haqqı';
  end if;

  return new;
end;
$function$;

drop trigger if exists trg_sync_cleaning_task_finance_expense
  on public.cleaning_tasks;

create trigger trg_sync_cleaning_task_finance_expense
after insert or update of status, amount, task_date, house_name, house_type, employee_id, owner_id
on public.cleaning_tasks
for each row
execute function public.sync_cleaning_task_finance_expense();

-- 4) Record cleaner cash payments separately from the recognized service cost.
create or replace function public.record_cleaning_task_payment(
  p_cleaning_task_id uuid,
  p_amount numeric,
  p_payment_date date,
  p_payment_method text,
  p_notes text default null,
  p_request_key uuid default gen_random_uuid()
)
returns uuid
language plpgsql
security definer
set search_path to public
as $function$
declare
  v_task public.cleaning_tasks%rowtype;
  v_paid numeric(12,2);
  v_payment_id uuid;
  v_finance_id uuid;
  v_employee_name text;
begin
  if auth.uid() is null
     or (auth.jwt()->>'aal') <> 'aal2'
     or (auth.jwt()->'app_metadata'->>'role') <> 'admin' then
    raise exception 'İcazəsiz əməliyyat: admin MFA tələb olunur';
  end if;

  if p_amount is null or p_amount <= 0 or p_payment_date is null
     or p_payment_method not in ('cash','bank','card') or p_request_key is null then
    raise exception 'Ödəniş məlumatları düzgün deyil';
  end if;

  select * into v_task
  from public.cleaning_tasks
  where id = p_cleaning_task_id and owner_id = auth.uid()
  for update;

  if not found then raise exception 'Təmizlik tapşırığı tapılmadı'; end if;
  if v_task.status <> 'completed' then
    raise exception 'Əvvəlcə təmizlik tapşırığını tamamlayın';
  end if;

  select id into v_payment_id
  from public.cleaning_task_payments
  where request_key = p_request_key;

  if v_payment_id is not null then return v_payment_id; end if;

  select coalesce(sum(amount), 0)
    into v_paid
  from public.cleaning_task_payments
  where cleaning_task_id = p_cleaning_task_id;

  if v_paid + p_amount > v_task.amount then
    raise exception 'Ödəniş tapşırığın qalıq məbləğindən çox ola bilməz. Qalıq: %',
      (v_task.amount - v_paid);
  end if;

  if v_task.employee_id is not null then
    select full_name into v_employee_name
    from public.employees
    where id = v_task.employee_id;
  end if;

  insert into public.finance_transactions (
    owner_id, transaction_type, category, amount, payment_method,
    description, transaction_date, expense_scope
  )
  values (
    auth.uid(),
    'expense',
    'Təmizlik ödənişi',
    p_amount,
    p_payment_method,
    coalesce(v_task.house_name, v_task.house_type)
      || coalesce(' - ' || v_employee_name, '')
      || ' - təmizlik ödənişi',
    p_payment_date,
    'business'
  )
  returning id into v_finance_id;

  insert into public.cleaning_task_payments (
    owner_id, cleaning_task_id, amount, payment_date, payment_method,
    notes, request_key, finance_transaction_id
  )
  values (
    auth.uid(), p_cleaning_task_id, p_amount, p_payment_date,
    p_payment_method, nullif(trim(coalesce(p_notes, '')), ''),
    p_request_key, v_finance_id
  )
  returning id into v_payment_id;

  return v_payment_id;
end;
$function$;

-- 5) Backfill every completed task. The unique source index prevents duplicate expenses.
update public.cleaning_tasks
set status = status
where status = 'completed';

commit;
