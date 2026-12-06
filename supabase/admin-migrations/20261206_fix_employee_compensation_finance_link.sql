-- Fix employee compensation sync: link each salary payment to the expense row it creates.
-- Backfill only the six verified December 2026 rows. No finance rows are inserted here.

create or replace function public.pay_employee_compensation(
  p_employee_id uuid,
  p_amount numeric,
  p_payment_date date,
  p_payment_method text,
  p_period_start date,
  p_period_end date,
  p_notes text default '',
  p_category text default 'Maaş'
)
returns uuid
language plpgsql
set search_path = public
as $function$
declare
  v_payment_id uuid;
  v_finance_id uuid;
  v_employee_name text;
begin
  if auth.uid() is null then
    raise exception 'İcazəsiz əməliyyat';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'Məbləğ sıfırdan böyük olmalıdır';
  end if;
  if p_period_start is null or p_period_end is null or p_period_start > p_period_end then
    raise exception 'Ödəniş dövrü yanlışdır';
  end if;
  if p_category not in ('Maaş','Təmizlik haqqı') then
    raise exception 'Ödəniş kateqoriyası yanlışdır';
  end if;
  if p_payment_method not in ('cash','bank','card','transfer') then
    raise exception 'Ödəniş üsulu yanlışdır';
  end if;

  select full_name into v_employee_name
  from public.employees
  where id = p_employee_id and active = true
  for update;

  if not found then
    raise exception 'Aktiv işçi tapılmadı';
  end if;

  insert into public.salary_payments(
    employee_id, amount, payment_date, period_start, period_end,
    payment_method, notes
  )
  values(
    p_employee_id, p_amount, p_payment_date, p_period_start, p_period_end,
    p_payment_method,
    case when coalesce(p_notes, '') = '' then p_category
         else p_category || ' — ' || p_notes end
  )
  returning id into v_payment_id;

  insert into public.finance_transactions(
    transaction_type, category, amount, payment_method, description, transaction_date
  )
  values(
    'expense', p_category, p_amount, p_payment_method,
    v_employee_name || ' — ' || lower(p_category), p_payment_date
  )
  returning id into v_finance_id;

  update public.salary_payments
  set finance_transaction_id = v_finance_id
  where id = v_payment_id;

  return v_payment_id;
end;
$function$;

-- Link existing expenses to the corresponding payment rows; do not create expenses again.
with mapping(salary_payment_id, finance_transaction_id) as (
  values
    ('d729a6f5-2591-4c2c-a30e-5c930f165a03'::uuid, 'f84a2d76-30b9-4dd4-8980-b044a769fc48'::uuid),
    ('5c42eddf-cc4a-4062-9a85-7802dc4032eb'::uuid, '3941ead7-7fc5-4f6f-9e20-680433e9580d'::uuid),
    ('facb300d-d8d5-4132-94b6-3e27e1b9ec72'::uuid, '33c09ca3-4823-40b1-8cc3-325b947d1280'::uuid),
    ('15788f6e-4ebc-4e16-be5b-293488f6dcaf'::uuid, '342421dd-7598-4fbc-9368-23471204cc05'::uuid),
    ('2ac6a70d-2c6f-4715-8f2e-a0e9b4574b68'::uuid, 'fa633464-8815-4057-90f9-34bf46532032'::uuid),
    ('295941c0-d554-4a17-9488-28130cee8254'::uuid, '6065faf4-9132-460f-9b73-e28c43a70fc4'::uuid)
),
verified as (
  select m.salary_payment_id, m.finance_transaction_id
  from mapping m
  join public.salary_payments sp
    on sp.id = m.salary_payment_id
   and sp.finance_transaction_id is null
  join public.finance_transactions ft
    on ft.id = m.finance_transaction_id
   and ft.transaction_type = 'expense'
   and ft.category = 'Təmizlik haqqı'
   and ft.description = 'Novruzova İlhamə Zeynur qızı — təmizlik haqqı'
   and ft.amount = sp.amount
   and ft.transaction_date = sp.payment_date
)
update public.salary_payments sp
set finance_transaction_id = v.finance_transaction_id
from verified v
where sp.id = v.salary_payment_id;

do $$
begin
  if (
    select count(*)
    from public.salary_payments
    where id in (
      'd729a6f5-2591-4c2c-a30e-5c930f165a03'::uuid,
      '5c42eddf-cc4a-4062-9a85-7802dc4032eb'::uuid,
      'facb300d-d8d5-4132-94b6-3e27e1b9ec72'::uuid,
      '15788f6e-4ebc-4e16-be5b-293488f6dcaf'::uuid,
      '2ac6a70d-2c6f-4715-8f2e-a0e9b4574b68'::uuid,
      '295941c0-d554-4a17-9488-28130cee8254'::uuid
    )
    and finance_transaction_id is not null
  ) <> 6 then
    raise exception 'Gözlənilən 6 ödənişin hamısı maliyyə əməliyyatına bağlanmadı; yoxlama dayandırıldı';
  end if;
end;
$$;

notify pgrst, 'reload schema';
