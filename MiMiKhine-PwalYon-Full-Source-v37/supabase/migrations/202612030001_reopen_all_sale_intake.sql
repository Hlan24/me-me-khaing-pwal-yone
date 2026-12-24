begin;

-- အကုန်ရောင်းရန် မှားရွေးခဲ့သော pending allocation ကို
-- ပြန်ဖွင့်ခဲ့ကြောင်း audit အဖြစ် မပျောက်အောင် သိမ်းထားမည့် table
create table if not exists public.intake_allocation_reopens (
  id uuid primary key default gen_random_uuid(),

  -- Browser retry လုပ်လျှင် ထပ်မဖျက်စေရန်
  request_id uuid not null unique,

  -- ဖျက်မည့် allocation ၏ မူလ ID
  allocation_id uuid not null,

  -- မူလ အိတ်ချိန် batch
  batch_id uuid not null
    references public.weighing_batches(id)
    on update restrict
    on delete restrict,

  -- မူလ ရောင်း/အပ် ခွဲထားမှု အပြည့်အစုံ
  allocation_snapshot jsonb not null,

  -- ပြင်ရသည့်အကြောင်းရင်း
  reason text not null
    check (char_length(trim(reason)) between 3 and 500),

  reopened_by uuid not null
    references auth.users(id)
    on update restrict
    on delete restrict,

  reopened_at timestamptz not null default now()
);

create index if not exists intake_allocation_reopens_batch_idx
  on public.intake_allocation_reopens(batch_id, reopened_at desc);

alter table public.intake_allocation_reopens enable row level security;
alter table public.intake_allocation_reopens force row level security;

revoke all on table public.intake_allocation_reopens
  from anon, authenticated;

grant select on table public.intake_allocation_reopens
  to authenticated;

drop policy if exists "Owner can read intake allocation reopens"
  on public.intake_allocation_reopens;

create policy "Owner can read intake allocation reopens"
on public.intake_allocation_reopens
for select
to authenticated
using (public.current_staff_has_role(array['owner']));

-- SECURITY DEFINER RPC မှ log သိမ်းသည့်အချိန်သာ INSERT ခွင့်ရှိမည်။
-- Browser က table ကို တိုက်ရိုက် INSERT မရပါ။
drop policy if exists "Owner RPC can log intake allocation reopens"
  on public.intake_allocation_reopens;

create policy "Owner RPC can log intake allocation reopens"
on public.intake_allocation_reopens
for insert
to public
with check (public.current_staff_has_role(array['owner']));


-- ပုံမှန်ဆို intake allocation ကို ပြင်/ဖျက်မရပါ။
-- သို့သော် reopen RPC အတွင်း app.intake_allocation_reopen = on ဖြစ်သော
-- တစ်ခါတည်းသော transaction တွင်သာ DELETE ကို ခွင့်ပြုမည်။
create or replace function public.guard_intake_allocation_mutation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'DELETE'
     and current_setting('app.intake_allocation_reopen', true) = 'on' then
    return old;
  end if;

  -- Crop settlement RPC လုပ်သည့် ပုံမှန် update ကို ဆက်ခွင့်ပြုထားသည်။
  if tg_op = 'UPDATE'
     and old.sale_state = 'PENDING_SETTLEMENT'
     and new.sale_state = 'SETTLED'
     and (to_jsonb(new) - 'sale_state')
       = (to_jsonb(old) - 'sale_state') then
    return new;
  end if;

  raise exception 'Intake allocations are immutable outside approved workflows'
    using errcode = '42501';
end;
$$;


-- “အကုန်ရောင်းရန်” မှားရွေးခဲ့သော record ကိုသာ ပြန်ဖွင့်ပေးမည့် RPC
create or replace function public.reopen_all_sale_intake_allocation(
  p_request_id uuid,
  p_allocation_id uuid,
  p_reason text
)
returns uuid
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  v_allocation public.intake_allocations%rowtype;
  v_batch public.weighing_batches%rowtype;
  v_existing public.intake_allocation_reopens%rowtype;
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
begin
  perform public.require_staff_roles(array['owner']);

  if p_request_id is null
     or p_allocation_id is null
     or v_reason is null
     or char_length(v_reason) > 500 then
    raise exception 'Allocation correction input is invalid'
      using errcode = '22023';
  end if;

  -- Network retry တွင် နှစ်ကြိမ် reopen မဖြစ်စေရန်
  select *
    into v_existing
  from public.intake_allocation_reopens
  where request_id = p_request_id;

  if found then
    return v_existing.batch_id;
  end if;

  select *
    into v_allocation
  from public.intake_allocations
  where id = p_allocation_id
  for update;

  if not found then
    raise exception 'Intake allocation was not found'
      using errcode = 'P0002';
  end if;

  select *
    into v_batch
  from public.weighing_batches
  where id = v_allocation.batch_id
  for update;

  if not found then
    raise exception 'Weighing batch was not found'
      using errcode = 'P0002';
  end if;

  -- ငွေရှင်းပြီး/Stock တင်ပြီးသားကို မပြင်စေရန်
  if v_batch.status <> 'SUBMITTED'
     or v_allocation.sale_state <> 'PENDING_SETTLEMENT'
     or v_allocation.sale_reserved_centi_pyitha <> v_allocation.net_centi_pyitha
     or v_allocation.consigned_centi_pyitha <> 0 then
    raise exception
      'Only a pending all-sale allocation may be reopened'
      using errcode = '55000';
  end if;

  -- Crop Settlement, Cash Book, Stock movement ဖြစ်ပြီးသားဆို လုံးဝမပြင်ရ။
  if exists (
    select 1
    from public.crop_settlements
    where allocation_id = v_allocation.id
  ) then
    raise exception
      'This allocation is already financially settled; use a reversal voucher'
      using errcode = '55000';
  end if;

  -- အကုန်ရောင်းရန် record ဖြစ်ရမည်၊ အပ်ပဲ Lot ပါခဲ့လျှင်
  -- ဒီ quick-reopen မသုံးဘဲ correction workflow သီးသန့်လိုသည်။
  if exists (
    select 1
    from public.consignment_lots
    where batch_id = v_allocation.batch_id
  ) then
    raise exception
      'This allocation already has a consignment lot; use a custody correction workflow'
      using errcode = '55000';
  end if;

  perform set_config('app.intake_allocation_reopen', 'on', true);

  -- အဟောင်းကို Audit အဖြစ်အရင်သိမ်း
  insert into public.intake_allocation_reopens (
    request_id,
    allocation_id,
    batch_id,
    allocation_snapshot,
    reason,
    reopened_by
  ) values (
    p_request_id,
    v_allocation.id,
    v_allocation.batch_id,
    to_jsonb(v_allocation),
    v_reason,
    auth.uid()
  );

  -- Cash/Stock/Settlement မဖြစ်သေးသော pending allocation ကိုသာ ပြန်ဖွင့်
  delete from public.intake_allocations
  where id = v_allocation.id;

  -- မူလအိတ်ချိန် record ကို ရောင်း/အပ် ပြန်ခွဲရန် အဆင်သင့်ပြန်ထား
  update public.weighing_batches
  set
    intake_mode = 'UNALLOCATED',
    intake_mode_set_at = null,
    intake_mode_set_by = null,
    updated_at = now()
  where id = v_batch.id;

  return v_batch.id;
end;
$$;

revoke all on function public.reopen_all_sale_intake_allocation(
  uuid,
  uuid,
  text
) from public, anon, authenticated;

grant execute on function public.reopen_all_sale_intake_allocation(
  uuid,
  uuid,
  text
) to authenticated, service_role;

notify pgrst, 'reload schema';

commit;
