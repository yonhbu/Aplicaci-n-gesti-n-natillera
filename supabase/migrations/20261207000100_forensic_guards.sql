-- V12.2. Preserve historical awards, settlements, receipts and ledger entries.

create or replace function public.reverse_polla_prize(p_prize_id uuid,p_idempotency_key text,p_effective_date date,p_reason text)
returns public.financial_operations language plpgsql security definer set search_path=public,pg_temp as $$
declare p public.polla_prizes%rowtype; c public.member_capital_credits%rowtype; pay public.polla_prize_payments%rowtype;
  result public.financial_operations%rowtype; cycle_status text; member_key uuid; award_date date; blocking record; withdrawal_id uuid;
begin
  select * into p from public.polla_prizes where id=p_prize_id;
  if p.id is null then raise exception 'Premio no encontrado.'; end if;
  if auth.uid() is null or not public.current_user_is_workspace_admin(p.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  select status into cycle_status from public.cycles where id=p.cycle_id for update;
  select * into p from public.polla_prizes where id=p_prize_id for update;
  select * into result from public.financial_operations where workspace_id=p.workspace_id and idempotency_key=trim(p_idempotency_key);
  if result.id is not null then
    if result.operation_type='polla_prize_cancelled' and result.payload->>'prize_id'=p.id::text and result.payload->>'reason'=trim(p_reason) and result.effective_date=p_effective_date then return result; end if;
    raise exception 'La clave de idempotencia del reverso ya existe con otro contenido.';
  end if;
  if cycle_status<>'active' then raise exception 'El ciclo debe estar activo para revertir.'; end if;
  if nullif(trim(p_idempotency_key),'') is null or nullif(trim(p_reason),'') is null then raise exception 'El reverso requiere clave y motivo.'; end if;
  if p_effective_date is null or not isfinite(p_effective_date) or p_effective_date>public.fin_civil_today() then raise exception 'Fecha de reverso invalida.'; end if;
  if p.status='reversed' then raise exception 'El premio ya fue revertido.'; end if;
  select member_id into member_key from public.cycle_members where id=p.winner_cycle_member_id;
  -- A settlement can depend on a pending award or on an earlier credit of it.
  -- A strictly later, undelivered award is independent only with dated ledger evidence.
  select o.effective_date into award_date from public.financial_operations o
  where o.id=p.award_operation_id and o.workspace_id=p.workspace_id and o.cycle_id=p.cycle_id
    and o.operation_type='polla_prize_awarded' and not exists (
      select 1 from public.financial_operations r where r.reverses_operation_id=o.id
    );
  select s.id,s.operation_id,s.cut_date into blocking
  from public.member_settlements s
  where s.workspace_id=p.workspace_id and s.cycle_id=p.cycle_id and s.status<>'reversed'
    and (
      exists(select 1 from public.member_settlement_prize_applications a where a.settlement_id=s.id and a.prize_id=p.id)
      or exists(select 1 from public.member_capital_credits credit
        where credit.prize_id=p.id and coalesce(s.snapshot->'credit_items','[]'::jsonb)
          @> jsonb_build_array(jsonb_build_object('credit_id',credit.id)))
      or (s.cycle_member_id=p.winner_cycle_member_id and (
        award_date is null or p.awarded_at is distinct from award_date or award_date<=s.cut_date
        or p.status<>'pending_payment' or p.paid_operation_id is not null
        or p.legacy_payment_status='historical_payment_unverified'
        or exists(select 1 from public.member_capital_credits credit where credit.prize_id=p.id)
        or exists(select 1 from public.polla_prize_payments delivery where delivery.prize_id=p.id)
        or exists(select 1 from public.financial_operations o where o.workspace_id=p.workspace_id and o.cycle_id=p.cycle_id
          and o.reference_id=p.id and o.operation_type in ('polla_prize_credited','polla_prize_paid'))
      ))
    )
  order by s.cut_date desc,s.id limit 1;
  if found then
    raise exception using errcode='P1221', message='El premio tiene una liquidacion dependiente; no se puede revertir por separado.',
      detail=jsonb_build_object('operation_id',blocking.operation_id,'cut_date',blocking.cut_date)::text;
  end if;
  if least(
    -(select coalesce(sum(e.amount),0) from public.ledger_entries e where e.cycle_id=p.cycle_id and e.account='admin_payable'),
    -(select coalesce(sum(e.amount),0) from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id
       where e.cycle_id=p.cycle_id and e.account='admin_payable' and o.effective_date<=p_effective_date)
  )<p.admin_commission then
    raise exception using errcode='P1222', message='La comision del premio ya se utilizo; debe resolverse ese retiro antes del reverso.';
  end if;
  -- A withdrawal has no per-prize allocation. In the narrow post-settlement
  -- exception, require a reconciliation when such an allocation is uncertain.
  if p.admin_commission>0 and exists (
    select 1 from public.member_settlements s where s.cycle_member_id=p.winner_cycle_member_id and s.status<>'reversed'
  ) then
    select o.id into withdrawal_id from public.financial_operations o
    where o.cycle_id=p.cycle_id and o.operation_type='admin_withdrawal' and o.effective_date>=award_date
      and not exists(select 1 from public.financial_operations r where r.reverses_operation_id=o.id)
    order by o.effective_date,o.id limit 1;
    if withdrawal_id is not null then
      raise exception using errcode='P1222', message='La comision del premio requiere conciliar un retiro posterior.',
        detail=jsonb_build_object('operation_id',withdrawal_id)::text;
    end if;
  end if;
  select * into c from public.member_capital_credits where prize_id=p.id and reversed_at is null for update;
  select * into pay from public.polla_prize_payments where prize_id=p.id and status='posted' for update;
  if c.id is not null and -(select coalesce(sum(amount),0) from public.ledger_entries where cycle_id=p.cycle_id and member_id=member_key and account='savings_liability')<c.amount then
    raise exception 'El capital del premio ya se utilizo; no se puede revertir por separado.';
  end if;
  if pay.id is not null then
    perform public.ops_reverse_prize_component(pay.operation_id,trim(p_idempotency_key)||':payment',p_effective_date,p_reason,p.id);
    update public.polla_prize_payments set status='reversed' where id=pay.id;
  end if;
  if c.id is not null then
    result:=public.ops_reverse_prize_component(c.operation_id,trim(p_idempotency_key)||':capital',p_effective_date,p_reason,p.id);
    update public.member_capital_credits set reversed_at=now(),reversal_operation_id=result.id where id=c.id;
  end if;
  result:=public.ops_reverse_prize_component(p.award_operation_id,trim(p_idempotency_key),p_effective_date,p_reason,p.id);
  update public.polla_prizes set status='reversed',paid_operation_id=null where id=p.id;
  update public.polla_activities set status='open' where id=p.activity_id
    and not exists(select 1 from public.polla_prizes where activity_id=p.activity_id and status<>'reversed');
  return result;
end $$;
revoke all on function public.reverse_polla_prize(uuid,text,date,text) from public,anon;
grant execute on function public.reverse_polla_prize(uuid,text,date,text) to authenticated;


-- A lost response is recovered by the original scoped key under the same cycle lock.
create or replace function public.polla_prize_reversal_status(p_prize_id uuid,p_idempotency_key text)
returns text language plpgsql security definer set search_path=public,pg_temp as $$
declare p public.polla_prizes%rowtype; operation public.financial_operations%rowtype;
begin
  select * into p from public.polla_prizes where id=p_prize_id;
  if p.id is null or auth.uid() is null or not public.current_user_is_workspace_admin(p.workspace_id) then
    raise exception using errcode='42501', message='No tiene permiso sobre este workspace.';
  end if;
  perform 1 from public.cycles where id=p.cycle_id for share;
  select * into operation from public.financial_operations
  where workspace_id=p.workspace_id and idempotency_key=btrim(p_idempotency_key);
  if operation.id is not null then
    if operation.cycle_id=p.cycle_id and operation.operation_type='polla_prize_cancelled'
      and operation.reverses_operation_id=p.award_operation_id and operation.payload->>'prize_id'=p.id::text then
      return 'posted';
    end if;
    return 'conflict';
  end if;
  if exists(select 1 from public.polla_prizes where id=p.id and status='reversed') then return 'already_reversed'; end if;
  return 'absent';
end $$;
revoke all on function public.polla_prize_reversal_status(uuid,text) from public,anon;
grant execute on function public.polla_prize_reversal_status(uuid,text) to authenticated;

-- The preview and the transaction use the same closing prerequisites.
create function public.settlement_close_requirement(p_cycle_id uuid,p_cut_date date)
returns text language plpgsql stable security invoker set search_path=public,pg_temp as $$
declare target_cycle public.cycles%rowtype;
begin
  select * into target_cycle from public.cycles where id=p_cycle_id;
  if target_cycle.settlement_rules_version is distinct from 'fin03-2026' or p_cut_date<target_cycle.closes_on then return null; end if;
  if (exists(select 1 from public.financial_operations o where o.cycle_id=p_cycle_id and o.operation_type in ('loan_payment','loan_prepayment'))
      or exists(select 1 from public.cycle_members m where m.cycle_id=p_cycle_id and m.economic_mode='fixed_yield'))
     and not exists(select 1 from public.loan_profit_period_distributions d where d.cycle_id=p_cycle_id and d.status<>'reversed') then
    return 'Primero confirme el reparto de utilidad de prestamos del cierre (financia el 12 % EA).';
  end if;
  if exists(select 1 from public.financial_operations o where o.cycle_id=p_cycle_id and o.operation_type='bank_interest_received')
     and not exists(select 1 from public.bank_yield_distributions d where d.cycle_id=p_cycle_id and d.status='confirmed') then
    return 'Primero confirme el reparto de rendimientos Pibank del cierre.';
  end if;
  return null;
end $$;
revoke all on function public.settlement_close_requirement(uuid,date) from public,anon,authenticated;

create or replace function public.fin07_enforce_close_order()
returns trigger language plpgsql security definer set search_path=public,pg_temp as $$
declare requirement text;
begin
  perform 1 from public.cycles where id=new.cycle_id for update;
  requirement:=public.settlement_close_requirement(new.cycle_id,new.cut_date);
  if requirement is not null then raise exception using errcode='P0001',message=requirement; end if;
  return new;
end $$;

alter function public.preview_member_settlement(uuid,date,numeric,numeric,numeric) rename to v122_quote_settlement_amounts;
revoke all on function public.v122_quote_settlement_amounts(uuid,date,numeric,numeric,numeric) from public,anon,authenticated;
create function public.preview_member_settlement(p_cycle_member_id uuid,p_cut_date date,p_annual_admin_fee numeric,
  p_penalty_amount numeric,p_other_discounts numeric default 0)
returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare quote jsonb; requirement text;
begin
  quote:=public.v122_quote_settlement_amounts(p_cycle_member_id,p_cut_date,p_annual_admin_fee,p_penalty_amount,p_other_discounts);
  requirement:=public.settlement_close_requirement((quote->>'cycle_id')::uuid,p_cut_date);
  -- The hash still covers the same financial quote. The insertion trigger
  -- checks these live prerequisites under the cycle lock.
  if requirement is null then return quote; end if;
  return quote||jsonb_build_object('close_order_blocker',requirement);
end $$;
revoke all on function public.preview_member_settlement(uuid,date,numeric,numeric,numeric) from public,anon;
grant execute on function public.preview_member_settlement(uuid,date,numeric,numeric,numeric) to authenticated;

-- Record the actual source in the disbursement itself. The compatibility RPC
-- still denotes cash and passes through the same balance and dependency checks.
create function public.confirm_located_loan_disbursement(p_loan_id uuid,p_idempotency_key text,p_disbursed_date date,
  p_location text,p_bank_account_id uuid)
returns public.loan_contracts language plpgsql security definer set search_path=public,pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
  operation public.financial_operations%rowtype;
  cycle_status text;
  payload jsonb;
  available numeric;
  minimum numeric;
begin
  select * into loan from public.loan_contracts where id=p_loan_id;
  if loan.id is null or auth.uid() is null or not public.current_user_is_workspace_admin(loan.workspace_id) then
    raise exception using errcode='42501',message='No tiene permiso sobre este prestamo.';
  end if;
  select status into cycle_status from public.cycles where id=loan.cycle_id for update;
  select * into loan from public.loan_contracts where id=p_loan_id for update;
  if p_disbursed_date is null or not isfinite(p_disbursed_date) then raise exception 'Fecha de desembolso invalida.'; end if;
  if p_location is null or p_location not in ('cash','bank') or (p_location='bank')<>(p_bank_account_id is not null) then
    raise exception 'Origen de desembolso invalido.';
  end if;
  payload:=jsonb_build_object('loan_id',loan.id,'principal',loan.principal,'liquidity_location',p_location);
  if p_bank_account_id is not null then payload:=payload||jsonb_build_object('bank_account_id',p_bank_account_id); end if;

  select * into operation from public.financial_operations where workspace_id=loan.workspace_id and idempotency_key=btrim(p_idempotency_key);
  if operation.id is not null then
    if operation.cycle_id=loan.cycle_id and operation.operation_type='loan_disbursement'
      and operation.reference_id=loan.id and operation.effective_date=p_disbursed_date and operation.payload=payload
      and (operation.id=loan.disbursed_operation_id
        or exists(select 1 from public.financial_operations r where r.reverses_operation_id=operation.id)) then
      return loan;
    end if;
    raise exception 'La clave de idempotencia del desembolso ya existe con otro contenido.';
  end if;
  if cycle_status<>'active' or loan.status<>'draft' or loan.disbursed_operation_id is not null then
    raise exception 'El prestamo no esta disponible para desembolso.';
  end if;
  if p_bank_account_id is not null and not exists (
    select 1 from public.bank_accounts b where b.id=p_bank_account_id and b.workspace_id=loan.workspace_id and b.status='active'
  ) then raise exception 'Cuenta bancaria no disponible.'; end if;
  if exists(select 1 from public.member_settlements s where s.cycle_id=loan.cycle_id
    and s.member_id=loan.borrower_member_id and s.status in ('confirmed','paid') and s.cut_date>=p_disbursed_date) then
    raise exception 'El desembolso retroactivo se cruza con una cuenta final confirmada.';
  end if;

  available:=public.cash_available_at(loan.cycle_id,p_disbursed_date,p_location,p_bank_account_id);
  with daily as (
    select o.effective_date,sum(e.amount) movement
    from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id
    where e.cycle_id=loan.cycle_id and e.account='cash' and e.liquidity_location=p_location
      and e.bank_account_id is not distinct from p_bank_account_id and o.effective_date>p_disbursed_date
    group by o.effective_date
  ), running as (select available+sum(movement) over(order by effective_date) balance from daily)
  select least(available,coalesce(min(balance),available)) into minimum from running;
  if minimum<loan.principal then
    raise exception using errcode='P1224',message='La ubicacion de desembolso no tiene fondos suficientes.';
  end if;
  operation:=public.create_b_operation(loan.workspace_id,loan.cycle_id,p_idempotency_key,'loan_disbursement',p_disbursed_date,
    'loan_contracts',loan.id,payload,jsonb_build_array(
      jsonb_build_object('account','loans_receivable','amount',loan.principal,'loan_id',loan.id),
      jsonb_build_object('account','cash','amount',-loan.principal,'loan_id',loan.id,'liquidity_location',p_location,'bank_account_id',p_bank_account_id)
    ));
  update public.loan_contracts set status='active',disbursed_operation_id=operation.id where id=loan.id returning * into loan;
  return loan;
end $$;
revoke all on function public.confirm_located_loan_disbursement(uuid,text,date,text,uuid) from public,anon;
grant execute on function public.confirm_located_loan_disbursement(uuid,text,date,text,uuid) to authenticated;

create or replace function public.confirm_loan_disbursement(p_loan_id uuid,p_idempotency_key text,p_disbursed_date date)
returns public.loan_contracts language sql security definer set search_path=public,pg_temp as $$
  select public.confirm_located_loan_disbursement($1,$2,$3,'cash',null)
$$;

create or replace function public.natillera_release_schema() returns text
language sql immutable set search_path=pg_catalog as $$ select '20261207000100'::text $$;

notify pgrst,'reload schema';

-- Remove inherited anonymous access from the audited administrative RPCs.
-- Preserve their existing authenticated ACL and internal trigger execution.
revoke execute on function
  public.create_loan_contract(uuid, text, uuid, text, uuid, numeric, text, text, numeric, integer, date),
  public.confirm_loan_prepayment(uuid, text, date),
  public.award_polla_prize(uuid, uuid, text, numeric, date),
  public.create_polla_activity(uuid, integer, integer, text),
  public.preview_bank_yield_distribution(uuid, date),
  public.record_manual_cash_movement(uuid, text, date, numeric, text, text),
  public.withdraw_admin_payable(uuid, text, date, numeric, text),
  public.create_bank_account(uuid, text, text, text),
  public.cash_available_at(uuid, date, text, uuid),
  public.record_bank_interest_received(uuid, uuid, text, date, numeric, numeric, numeric, text),
  public.create_bank_reconciliation(uuid, uuid, numeric, date, numeric, date, text),
  public.create_loan_profit_distribution_policy(uuid, text, text),
  public.record_bank_external_financing(uuid, uuid, text, date, numeric, text),
  public.record_bank_opening(uuid, uuid, text, date, numeric, text),
  public.record_bank_fee(uuid, uuid, text, date, numeric, text),
  public.record_internal_liquidity_transfer(uuid, text, date, text, uuid, text, uuid, numeric, text),
  public.pay_member_settlement(uuid, text, date, text, uuid, text),
  public.preview_loan_profit_distribution(uuid, date, text, numeric, numeric, numeric),
  public.confirm_loan_profit_distribution(uuid, text, date, text, numeric, numeric, numeric, text),
  public.pay_loan_profit_distribution(uuid, text, date, text, uuid, text),
  public.confirm_legacy_polla_prize_unpaid(uuid, text),
  public.locate_unknown_liquidity(uuid, text, date, text, uuid, numeric, text),
  public.credit_polla_prize_to_capital(uuid, text, date),
  public.confirm_bank_yield_distribution(uuid, date, text, text),
  public.pay_polla_prize(uuid, text, date),
  public.award_polla_prize_to_capital(uuid, uuid, text, numeric, date)
from public, anon;
grant execute on function
  public.create_loan_contract(uuid, text, uuid, text, uuid, numeric, text, text, numeric, integer, date),
  public.confirm_loan_prepayment(uuid, text, date),
  public.award_polla_prize(uuid, uuid, text, numeric, date),
  public.create_polla_activity(uuid, integer, integer, text),
  public.preview_bank_yield_distribution(uuid, date),
  public.record_manual_cash_movement(uuid, text, date, numeric, text, text),
  public.withdraw_admin_payable(uuid, text, date, numeric, text),
  public.create_bank_account(uuid, text, text, text),
  public.cash_available_at(uuid, date, text, uuid),
  public.record_bank_interest_received(uuid, uuid, text, date, numeric, numeric, numeric, text),
  public.create_bank_reconciliation(uuid, uuid, numeric, date, numeric, date, text),
  public.create_loan_profit_distribution_policy(uuid, text, text),
  public.record_bank_external_financing(uuid, uuid, text, date, numeric, text),
  public.record_bank_opening(uuid, uuid, text, date, numeric, text),
  public.record_bank_fee(uuid, uuid, text, date, numeric, text),
  public.record_internal_liquidity_transfer(uuid, text, date, text, uuid, text, uuid, numeric, text),
  public.pay_member_settlement(uuid, text, date, text, uuid, text),
  public.preview_loan_profit_distribution(uuid, date, text, numeric, numeric, numeric),
  public.confirm_loan_profit_distribution(uuid, text, date, text, numeric, numeric, numeric, text),
  public.pay_loan_profit_distribution(uuid, text, date, text, uuid, text),
  public.confirm_legacy_polla_prize_unpaid(uuid, text),
  public.locate_unknown_liquidity(uuid, text, date, text, uuid, numeric, text),
  public.credit_polla_prize_to_capital(uuid, text, date),
  public.confirm_bank_yield_distribution(uuid, date, text, text),
  public.pay_polla_prize(uuid, text, date),
  public.award_polla_prize_to_capital(uuid, uuid, text, numeric, date)
to authenticated;
