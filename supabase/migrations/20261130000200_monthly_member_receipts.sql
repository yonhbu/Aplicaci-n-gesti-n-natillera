begin;

alter table public.financial_operations add unique (workspace_id, cycle_id, id);
alter table public.savings_contributions add column receipt_operation_id uuid,
  add foreign key (workspace_id, cycle_id, receipt_operation_id) references public.financial_operations (workspace_id, cycle_id, id);
create unique index savings_one_allocation_per_receipt on public.savings_contributions (receipt_operation_id) where receipt_operation_id is not null;

do $$ declare rule text;
begin
  select pg_get_expr(conbin, conrelid) into rule from pg_constraint where conrelid = 'public.financial_operations'::regclass
    and conname = 'financial_operations_operation_type_check';
  alter table public.financial_operations drop constraint financial_operations_operation_type_check;
  execute format('alter table public.financial_operations add constraint financial_operations_operation_type_check check (%s or operation_type = %L)',
    rule, 'monthly_member_receipt');
end $$;

create function public.preview_monthly_member_receipt(p_cycle_member_id uuid, p_month integer, p_received_on date,
  p_total numeric, p_allocation text) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare cm public.cycle_members; c public.cycles;
  savings_due numeric := 0; polla_due numeric := 0; savings_amount numeric := 0; polla_amount numeric := 0;
begin
  select * into cm from public.cycle_members where id = p_cycle_member_id;
  if cm.id is null or not public.current_user_is_workspace_admin(cm.workspace_id) then
    raise exception 'No tiene permiso sobre este workspace.';
  end if;
  select * into c from public.cycles where id = cm.cycle_id;
  if c.year < 2027 or c.status <> 'active' then raise exception 'El registro mensual requiere un ciclo activo desde 2027.'; end if;
  if p_month is null or p_month not between cm.participation_start_month and cm.participation_end_month then
    raise exception 'El mes aplicado está fuera del rango de participación del socio.';
  end if;
  if cm.savings_status <> 'active' or exists (select 1 from public.member_settlements s
    where s.cycle_member_id = cm.id and s.status <> 'reversed') then
    raise exception 'El socio está retirado o tiene una liquidación vigente.';
  end if;
  if p_received_on is null or not isfinite(p_received_on) or p_received_on < c.starts_on or p_received_on > public.fin_civil_today() then
    raise exception 'La fecha de recepción debe estar entre el inicio del ciclo y hoy.';
  end if;
  perform public.assert_money_2(p_total, 'monto recibido', true);
  if p_total = 'Infinity'::numeric or p_total >= 10000000000000000 then raise exception 'Monto recibido fuera de rango.'; end if;
  if p_allocation is null or p_allocation not in ('automatic', 'savings', 'polla') then raise exception 'Distribución inválida.'; end if;

  if cm.participates_in_savings then
    select greatest(cm.monthly_quota - coalesce(sum(s.amount), 0), 0) into savings_due
    from public.savings_contributions s where s.cycle_member_id = cm.id and s.status <> 'reversed'
      and s.applied_year = c.year and s.applied_month = p_month;
  end if;
  if cm.participates_in_polla and cm.economic_mode <> 'fixed_yield' then
    select greatest(10000 - coalesce(sum(pc.amount), 0), 0) into polla_due
    from public.polla_contributions pc join public.polla_activities a on a.id = pc.activity_id
    where pc.cycle_id = c.id and a.cycle_id = c.id and a.period_year = c.year and a.period_month = p_month
      and a.cancelled_at is null and pc.cycle_member_id = cm.id and pc.status = 'posted';
  end if;

  if p_allocation in ('automatic', 'savings') then savings_amount := least(p_total, savings_due); end if;
  if p_allocation in ('automatic', 'polla') then polla_amount := least(p_total - savings_amount, polla_due); end if;
  return jsonb_build_object('savings_due', savings_due::text, 'polla_due', polla_due::text,
    'savings_amount', savings_amount::text, 'polla_amount', polla_amount::text,
    'unallocated', (p_total - savings_amount - polla_amount)::text);
end $$;

create function public.register_monthly_member_receipt(p_cycle_member_id uuid, p_month integer, p_received_on date,
  p_total numeric, p_allocation text, p_method text, p_bank_account_id uuid, p_expected_savings numeric,
  p_expected_polla numeric, p_idempotency_key text) returns public.financial_operations
language plpgsql security definer set search_path = public, pg_temp as $$
declare cm public.cycle_members; c public.cycles; a public.polla_activities; op public.financial_operations;
  savings_amount numeric; polla_amount numeric; savings_id uuid; preview jsonb; receipt jsonb; entries jsonb;
begin
  select * into cm from public.cycle_members where id = p_cycle_member_id;
  if cm.id is null or not public.current_user_is_workspace_admin(cm.workspace_id) then
    raise exception 'No tiene permiso sobre este workspace.';
  end if;
  select * into c from public.cycles where id = cm.cycle_id for no key update;
  select * into cm from public.cycle_members where id = p_cycle_member_id for update;
  receipt := jsonb_build_object('cycle_member_id', cm.id, 'month', p_month, 'total', p_total, 'allocation', p_allocation,
    'method', p_method, 'bank_account_id', p_bank_account_id, 'savings', p_expected_savings, 'polla', p_expected_polla);
  select * into op from public.financial_operations where workspace_id = cm.workspace_id and idempotency_key = trim(p_idempotency_key);
  if op.id is not null then
    if op.operation_type = 'monthly_member_receipt' and op.cycle_id = c.id and op.effective_date = p_received_on
      and op.payload = receipt then return op; end if;
    raise exception 'La clave de idempotencia del pago ya existe con otro contenido.';
  end if;
  if p_method is null or p_method not in ('cash', 'bank_transfer', 'bank_deposit')
    or ((p_method = 'cash') is distinct from (p_bank_account_id is null)) then
    raise exception 'Indique efectivo o seleccione la cuenta bancaria que recibió el pago.';
  end if;
  preview := public.preview_monthly_member_receipt(cm.id, p_month, p_received_on, p_total, p_allocation);
  savings_amount := (preview->>'savings_amount')::numeric;
  polla_amount := (preview->>'polla_amount')::numeric;
  if (preview->>'unallocated')::numeric <> 0 then raise exception 'El monto supera el pendiente de la distribución elegida.'; end if;
  if savings_amount is distinct from p_expected_savings or polla_amount is distinct from p_expected_polla then
    raise exception 'La distribución del pago cambió. Revise el pendiente y vuelva a previsualizar.';
  end if;

  entries := jsonb_build_array(jsonb_build_object('account', 'cash', 'amount', p_total, 'member_id', cm.member_id,
    'liquidity_location', case when p_method = 'cash' then 'cash' else 'bank' end, 'bank_account_id', p_bank_account_id));
  if savings_amount > 0 then
    savings_id := gen_random_uuid();
    entries := entries || jsonb_build_array(jsonb_build_object('account', 'savings_liability', 'amount', -savings_amount, 'member_id', cm.member_id));
  end if;
  if polla_amount > 0 then
    select * into a from public.polla_activities where cycle_id = c.id and period_year = c.year and period_month = p_month
      and status <> 'closed' and cancelled_at is null order by created_at, id limit 1 for update;
    if a.id is null then
      insert into public.polla_activities (workspace_id, cycle_id, period_year, period_month, name)
      values (cm.workspace_id, c.id, c.year, p_month, case when exists (
        select 1 from public.polla_activities other where other.cycle_id = c.id and other.period_year = c.year
          and other.period_month = p_month and other.name = 'Polla mensual'
      ) then 'Polla mensual · ' || left(gen_random_uuid()::text, 8) else 'Polla mensual' end) returning * into a;
    end if;
    entries := entries || jsonb_build_array(jsonb_build_object('account', 'polla_pool', 'amount', -polla_amount,
      'polla_activity_id', a.id, 'member_id', cm.member_id));
  end if;
  op := public.create_b_operation(cm.workspace_id, c.id, p_idempotency_key, 'monthly_member_receipt', p_received_on,
    case when savings_id is null then 'cycle_members' else 'savings_contributions' end, coalesce(savings_id, cm.id), receipt, entries);
  if savings_id is not null then
    insert into public.savings_contributions (id, workspace_id, cycle_id, member_id, cycle_member_id, idempotency_key,
      amount, effective_date, applied_year, applied_month, method, source, actor_user_id, receipt_operation_id)
    values (savings_id, cm.workspace_id, c.id, cm.member_id, cm.id, 'monthly-savings:' || op.id,
      savings_amount, p_received_on, c.year, p_month, p_method, 'manual', auth.uid(), op.id);
  end if;
  if a.id is not null then
    insert into public.polla_contributions (workspace_id, cycle_id, activity_id, cycle_member_id, operation_id, idempotency_key, amount, paid_date)
    values (cm.workspace_id, c.id, a.id, cm.id, op.id, 'monthly-polla:' || op.id, polla_amount, p_received_on);
    if polla_amount = (preview->>'polla_due')::numeric then
      insert into public.polla_participants (workspace_id, cycle_id, activity_id, cycle_member_id)
      values (cm.workspace_id, c.id, a.id, cm.id) on conflict (activity_id, cycle_member_id) do nothing;
    end if;
  end if;
  return op;
end $$;

-- Legacy APIs retain their 2026 behavior. New receipts use the one-entry cash path.
alter function public.register_polla_contribution(uuid,uuid,text,numeric,date) rename to polla_register_contribution_legacy;
revoke all on function public.polla_register_contribution_legacy(uuid,uuid,text,numeric,date) from public, anon, authenticated;
create function public.register_polla_contribution(p_activity_id uuid, p_cycle_member_id uuid, p_idempotency_key text,
  p_amount numeric, p_paid_date date) returns public.polla_contributions
language plpgsql security definer set search_path = public, pg_temp as $$
declare c public.cycles;
begin
  select cy.* into c from public.cycles cy join public.polla_activities a on a.cycle_id = cy.id
    where a.id = p_activity_id and public.current_user_is_workspace_admin(a.workspace_id) for no key update of cy;
  if c.id is null then raise exception 'No tiene permiso sobre este workspace.'; end if;
  if c.year >= 2027 then raise exception 'Registre el pago de Polla desde el registro mensual.'; end if;
  return public.polla_register_contribution_legacy(p_activity_id, p_cycle_member_id, p_idempotency_key, p_amount, p_paid_date);
end $$;

alter function public.register_savings_contribution(uuid,text,numeric,date,integer,integer,text,text) rename to polla_register_savings_legacy;
revoke all on function public.polla_register_savings_legacy(uuid,text,numeric,date,integer,integer,text,text) from public, anon, authenticated;
create function public.register_savings_contribution(p_cycle_member_id uuid, p_idempotency_key text,
  p_amount numeric, p_effective_date date, p_applied_year integer, p_applied_month integer, p_method text,
  p_source text default 'manual') returns public.savings_contributions
language plpgsql security definer set search_path = public, pg_temp as $$
begin
  if exists (select 1 from public.cycle_members cm join public.cycles c on c.id = cm.cycle_id
    where cm.id = p_cycle_member_id and c.year >= 2027 and public.current_user_is_workspace_admin(cm.workspace_id)) then
    raise exception 'Registre el ahorro desde el registro mensual.';
  end if;
  return public.polla_register_savings_legacy(p_cycle_member_id, p_idempotency_key, p_amount, p_effective_date,
    p_applied_year, p_applied_month, p_method, p_source);
end $$;

alter function public.link_existing_savings_contribution_to_ledger(uuid) rename to polla_link_savings_legacy;
revoke all on function public.polla_link_savings_legacy(uuid) from public, anon, authenticated;
create function public.link_existing_savings_contribution_to_ledger(p_contribution_id uuid)
returns public.financial_operations language plpgsql security definer set search_path = public, pg_temp as $$
declare sc public.savings_contributions; op public.financial_operations;
begin
  select * into sc from public.savings_contributions where id = p_contribution_id;
  if sc.id is null or not public.current_user_is_workspace_admin(sc.workspace_id) then raise exception 'Aporte no encontrado.'; end if;
  if sc.receipt_operation_id is null then return public.polla_link_savings_legacy(sc.id); end if;
  select * into op from public.financial_operations where id = sc.receipt_operation_id;
  return op;
end $$;

alter function public.reverse_financial_operation(uuid,text,date,text) rename to polla_reverse_base;
revoke all on function public.polla_reverse_base(uuid,text,date,text) from public, anon, authenticated;
create function public.reverse_financial_operation(p_operation_id uuid, p_idempotency_key text, p_effective_date date, p_reason text)
returns public.financial_operations language plpgsql security definer set search_path = public, pg_temp as $$
declare original public.financial_operations; result public.financial_operations;
begin
  select * into original from public.financial_operations where id = p_operation_id;
  if original.id is null or not public.current_user_is_workspace_admin(original.workspace_id) then
    raise exception 'No tiene permiso sobre este workspace.';
  end if;
  if original.operation_type in ('polla_contribution', 'monthly_member_receipt') then
    perform 1 from public.cycles where id = original.cycle_id for update;
    if not exists (select 1 from public.financial_operations where reverses_operation_id = original.id) then
      if exists (select 1 from public.polla_contributions pc join public.polla_activities source on source.id = pc.activity_id
        join public.polla_activities target on target.cycle_id = source.cycle_id and target.period_year = source.period_year
          and target.period_month = source.period_month join public.polla_prizes p on p.activity_id = target.id
        where pc.operation_id = original.id and p.status <> 'reversed') then
        raise exception 'Primero revierta los premios vigentes de este mes antes de retirar sus aportes.';
      end if;
      if original.operation_type = 'monthly_member_receipt' and exists (select 1 from public.member_settlements s
        where s.cycle_member_id = (original.payload->>'cycle_member_id')::uuid and s.status <> 'reversed') then
        raise exception 'El pago tiene una liquidación dependiente.';
      end if;
    end if;
  end if;
  result := public.polla_reverse_base(p_operation_id,p_idempotency_key,p_effective_date,p_reason);
  if original.operation_type = 'monthly_member_receipt' then
    update public.savings_contributions set status = 'reversed' where receipt_operation_id = original.id and status <> 'reversed';
    update public.polla_contributions set status = 'reversed' where operation_id = original.id and status <> 'reversed';
    delete from public.polla_participants pp using public.polla_activities a, public.polla_contributions pc
    where pc.operation_id = original.id and pp.cycle_member_id = pc.cycle_member_id and a.id = pp.activity_id
      and a.cycle_id = pc.cycle_id and a.period_year = (select year from public.cycles where id = a.cycle_id)
      and a.period_month = (original.payload->>'month')::integer and not exists (
        select 1 from public.polla_winner_rights(a.cycle_id, a.period_year, a.period_month, public.fin_civil_today()) r
        where r.cycle_member_id = pp.cycle_member_id and r.paid >= 10000);
  end if;
  return result;
end $$;

-- The existing V10 trigger still validates legacy contributions; modern receipts were validated above.
do $$ declare definition text;
begin
  definition := pg_get_functiondef('public.fin03_validate_polla_contribution()'::regprocedure);
  if strpos(definition, '  -- FIN-07:') = 0 then raise exception 'No se encontró el validador previo de aportes de Polla.'; end if;
  execute replace(definition, '  -- FIN-07:',
    E'  if exists (select 1 from public.financial_operations where id = new.operation_id and operation_type = ''monthly_member_receipt'') then return new; end if;\n  -- FIN-07:');
end $$;

revoke all on function public.preview_monthly_member_receipt(uuid,integer,date,numeric,text),
  public.register_monthly_member_receipt(uuid,integer,date,numeric,text,text,uuid,numeric,numeric,text),
  public.register_polla_contribution(uuid,uuid,text,numeric,date), public.register_savings_contribution(uuid,text,numeric,date,integer,integer,text,text),
  public.link_existing_savings_contribution_to_ledger(uuid), public.reverse_financial_operation(uuid,text,date,text) from public, anon;
grant execute on function public.preview_monthly_member_receipt(uuid,integer,date,numeric,text),
  public.register_monthly_member_receipt(uuid,integer,date,numeric,text,text,uuid,numeric,numeric,text),
  public.register_polla_contribution(uuid,uuid,text,numeric,date), public.register_savings_contribution(uuid,text,numeric,date,integer,integer,text,text),
  public.link_existing_savings_contribution_to_ledger(uuid), public.reverse_financial_operation(uuid,text,date,text) to authenticated;

notify pgrst, 'reload schema';
commit;
