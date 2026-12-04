-- V12. Cash cancellation and final-account compensation share one dated debt quote.
-- Existing snapshots, applications, ledger entries and contractual schedules are retained.
create function public.loan_exit_payments_at(p_loan_id uuid, p_cut_date date)
returns setof public.loan_payments
language sql stable set search_path = public, pg_temp as $$
  select p.*
  from public.loan_payments p
  join public.financial_operations o on o.id = p.operation_id
  where p.loan_id = p_loan_id and o.effective_date <= p_cut_date
    and (p.status = 'posted' or exists (
      select 1 from public.financial_operations r
      where r.reverses_operation_id = o.id and r.effective_date > p_cut_date
    ))
    and not exists (
      select 1 from public.financial_operations r
      where r.reverses_operation_id = o.id and r.effective_date <= p_cut_date
    )
$$;

create function public.loan_exit_quote(p_loan_id uuid, p_cut_date date)
returns jsonb
language plpgsql stable set search_path = public, pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
  principal_due numeric;
  cash_interest numeric;
  compensated_interest numeric;
  interest_satisfied numeric;
  verified_payments jsonb;
  prior_compensations jsonb;
  first_quota jsonb;
  matured_quotas jsonb;
  scheduled_pending numeric := 0;
  interest_due numeric := 0;
  agreement_interest numeric := 0;
  covered_until date;
  cursor_date date;
  balance numeric;
  accrued numeric := 0;
  covered_interest numeric := 0;
  contiguous boolean := true;
  contractual_interest numeric;
  policy text;
  blocking_reason text;
  quota record;
  receipt record;
begin
  select * into strict loan from public.loan_contracts where id = p_loan_id;
  if p_cut_date is null or not isfinite(p_cut_date) or p_cut_date < loan.start_date then
    raise exception 'Fecha de prepago invalida.';
  end if;

  select loan.principal - loan.legacy_paid_capital_amount - coalesce(sum(p.capital_amount), 0),
    coalesce(sum(p.interest_amount), 0),
    coalesce(jsonb_agg(jsonb_build_object('payment_id', p.id, 'operation_id', p.operation_id,
      'effective_date', p.payment_date, 'capital', p.capital_amount, 'interest', p.interest_amount)
      order by p.payment_date, p.id), '[]')
  into principal_due, cash_interest, verified_payments
  from public.loan_exit_payments_at(loan.id, p_cut_date) p;

  select principal_due - coalesce(sum(e.principal_amount), 0), coalesce(sum(e.interest_amount), 0),
    coalesce(jsonb_agg(jsonb_build_object('settlement_id', e.settlement_id,
      'effective_date', e.effective_date, 'capital', e.principal_amount, 'interest', e.interest_amount)
      order by e.effective_date, e.settlement_id), '[]')
  into principal_due, compensated_interest, prior_compensations
  from public.loan_settlement_effects e
  where e.loan_id = loan.id and e.effective_date <= p_cut_date
    and (e.reversal_date is null or e.reversal_date > p_cut_date);

  interest_satisfied := loan.legacy_paid_interest_amount + cash_interest + compensated_interest;
  select jsonb_build_object('schedule_id', s.id, 'due_date', s.due_date, 'interest', s.interest_due)
  into first_quota from public.loan_schedules s where s.loan_id = loan.id and s.installment_number = 1;

  covered_until := loan.start_date;
  matured_quotas := '[]';
  for quota in
    select s.id, s.due_date, s.interest_due, s.legacy_declared_paid,
      coalesce(sum(a.interest_amount), 0) as applied_interest
    from public.loan_schedules s
    left join (public.loan_payment_applications a
      join public.loan_exit_payments_at(loan.id, p_cut_date) p on p.id = a.payment_id)
      on a.schedule_id = s.id
    where s.loan_id = loan.id and s.due_date <= p_cut_date and s.status <> 'cancelled'
    group by s.id
    order by s.installment_number, s.id
  loop
    matured_quotas := matured_quotas || jsonb_build_array(jsonb_build_object(
      'schedule_id', quota.id, 'due_date', quota.due_date, 'interest', quota.interest_due,
      'applied_interest', quota.applied_interest, 'legacy_declared_paid', quota.legacy_declared_paid));
    if not quota.legacy_declared_paid then
      scheduled_pending := scheduled_pending + greatest(quota.interest_due - quota.applied_interest, 0);
    end if;
    contiguous := contiguous and quota.applied_interest >= quota.interest_due;
    if contiguous then
      covered_until := quota.due_date;
      covered_interest := covered_interest + quota.applied_interest;
    end if;
  end loop;

  if loan.settlement_agreement_code = 'P013_FIRST_MONTH' or loan.rate_unit <> 'EA' or loan.method <> 'amortized' then
    policy := case when loan.settlement_agreement_code = 'P013_FIRST_MONTH'
      then 'P013_FIRST_MONTH' else 'contract-fixed-policy' end;
    covered_until := null;
    contractual_interest := loan.prepayment_first_month_interest;
    if contractual_interest is null and loan.rate_value = 0
       and coalesce((first_quota->>'interest')::numeric, 0) = 0 then
      contractual_interest := 0;
    end if;
    if contractual_interest is null then
      blocking_reason := 'El primer interes contractual no esta documentado. Concilie el contrato.';
    end if;
    interest_due := greatest(contractual_interest - interest_satisfied, 0);
    if policy = 'P013_FIRST_MONTH' then agreement_interest := interest_due; end if;
  else
    policy := 'fin-qa008-ea-act365f-v1';
    if loan.legacy_paid_interest_amount > 0 or exists (
      select 1 from public.loan_schedules where loan_id = loan.id and legacy_declared_paid
    ) then
      blocking_reason := 'Los intereses historicos no tienen periodo verificado. Concilie la cobertura antes de cotizar el prepago EA.';
    elsif compensated_interest > 0 or exists (
      select 1 from public.loan_exit_payments_at(loan.id, p_cut_date) p
      join public.loan_payment_applications a on a.payment_id = p.id
      where a.schedule_id is null and a.interest_amount > 0
    ) then
      blocking_reason := 'Hay intereses sin periodo conciliado. Verifique su cobertura antes del prepago EA.';
    end if;

    select loan.principal - loan.legacy_paid_capital_amount - coalesce(sum(p.capital_amount), 0)
    into balance from public.loan_exit_payments_at(loan.id, p_cut_date) p
    where p.payment_date <= covered_until;
    cursor_date := covered_until;
    -- The existing EA policy starts at the end of the last completely covered period.
    for receipt in
      select p.payment_date, sum(p.capital_amount) as capital
      from public.loan_exit_payments_at(loan.id, p_cut_date) p
      where p.payment_date > covered_until
      group by p.payment_date having sum(p.capital_amount) > 0 order by p.payment_date
    loop
      accrued := accrued + balance * (power(1 + loan.rate_value, (receipt.payment_date - cursor_date)::numeric / 365) - 1);
      balance := balance - receipt.capital;
      cursor_date := receipt.payment_date;
    end loop;
    accrued := accrued + balance * (power(1 + loan.rate_value, (p_cut_date - cursor_date)::numeric / 365) - 1);
    interest_due := greatest(round(accrued - (cash_interest - covered_interest), 2), 0);
  end if;

  if blocking_reason is null and policy <> 'P013_FIRST_MONTH' and scheduled_pending > interest_due then
    blocking_reason := 'El cronograma vencido supera el interes de cancelacion. Concilie la cobertura y el contrato antes de extinguir el prestamo.';
  end if;
  if principal_due + interest_due > 0 and jsonb_array_length(prior_compensations) > 0 then
    blocking_reason := 'El prestamo tiene una compensacion anterior y un saldo residual. Concilie la aplicacion registrada.';
  end if;
  if principal_due < 0 then
    blocking_reason := 'El capital aplicado supera el capital del contrato. Concilie el prestamo.';
  end if;
  if exists (
    select 1 from public.loan_payments p
    join public.financial_operations o on o.id = p.operation_id
    where p.loan_id = loan.id and (
      (p.status = 'posted' and o.effective_date > p_cut_date)
      or exists (select 1 from public.financial_operations r where r.reverses_operation_id = o.id and r.effective_date > p_cut_date)
    )
  ) or exists (
    select 1 from public.loan_settlement_effects e where e.loan_id = loan.id
      and (e.effective_date > p_cut_date or e.reversal_date > p_cut_date)
  ) then
    blocking_reason := 'Hay cobros, compensaciones o reversos posteriores; el cierre retroactivo requiere conciliacion.';
  end if;

  return jsonb_build_object(
    'loan_id', loan.id, 'quote_date', p_cut_date, 'rule_version', policy,
    'principal_due', round(principal_due, 2), 'interest_due', round(interest_due, 2),
    'interest_due_at_cut', round(interest_due - agreement_interest, 2),
    'special_agreement_interest', round(agreement_interest, 2),
    'interest_satisfied', round(interest_satisfied, 2), 'scheduled_interest_pending', round(scheduled_pending, 2),
    'total_due', round(principal_due + interest_due, 2), 'interest_covered_until', covered_until,
    'blocking_reason', blocking_reason,
    'evidence', jsonb_build_object('method', loan.method, 'rate_unit', loan.rate_unit, 'rate', loan.rate_value,
      'start_date', loan.start_date, 'agreement_code', loan.settlement_agreement_code, 'first_quota', first_quota,
      'contractual_first_interest', contractual_interest, 'ea_accrual', case when covered_until is not null then round(accrued, 2) end,
      'legacy_interest', loan.legacy_paid_interest_amount, 'legacy_capital', loan.legacy_paid_capital_amount,
      'cash_interest', cash_interest, 'compensated_interest', compensated_interest,
      'verified_payments', verified_payments, 'prior_compensations', prior_compensations, 'matured_quotas', matured_quotas)
  );
end
$$;
revoke all on function public.loan_exit_payments_at(uuid,date), public.loan_exit_quote(uuid,date)
from public, anon, authenticated;

-- Retain the public function and hash protocol used by all cash-prepayment confirmations.
create or replace function public.qa008_quote_loan_prepayment_base(p_loan_id uuid, p_quote_date date)
returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
  quote jsonb;
begin
  select * into loan from public.loan_contracts where id = p_loan_id;
  if loan.id is null then raise exception 'Prestamo no encontrado.'; end if;
  if not public.current_user_is_workspace_admin(loan.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  if loan.status <> 'active' or exists (
    select 1 from public.loan_settlement_effects e where e.loan_id = loan.id and e.reversal_date is null
  ) then raise exception 'Solo se cotizan prepagos de prestamos activos.'; end if;
  if exists (
    select 1 from public.financial_operations o where o.id = loan.disbursed_operation_id and o.effective_date > p_quote_date
  ) then raise exception 'La fecha de prepago precede al desembolso.'; end if;
  quote := public.loan_exit_quote(loan.id, p_quote_date);
  if quote->>'blocking_reason' is not null then raise exception '%', quote->>'blocking_reason'; end if;
  return quote;
end
$$;

alter function public.preview_member_settlement(uuid,date,numeric,numeric,numeric) rename to v12_settlement_preview_base;
revoke all on function public.v12_settlement_preview_base(uuid,date,numeric,numeric,numeric) from public, anon, authenticated;

create function public.preview_member_settlement(
  p_cycle_member_id uuid, p_cut_date date, p_annual_admin_fee numeric,
  p_penalty_amount numeric, p_other_discounts numeric default 0
)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  snapshot jsonb;
  loan record;
  quote jsonb;
  items jsonb := '[]';
  blockers jsonb := '[]';
  principal_total numeric := 0;
  interest_total numeric := 0;
  agreed_total numeric := 0;
  satisfied_total numeric := 0;
  debt_total numeric;
  net numeric;
  transfer numeric;
begin
  snapshot := public.v12_settlement_preview_base(
    p_cycle_member_id, p_cut_date, p_annual_admin_fee, p_penalty_amount, p_other_discounts
  ) - 'preview_hash';
  if exists (
    select 1 from public.loan_contracts l
    where l.cycle_id = (snapshot->>'cycle_id')::uuid and l.borrower_member_id = (snapshot->>'member_id')::uuid
      and l.status = 'active' and l.disbursed_operation_id is null
      and not exists (
        select 1 from public.financial_operations o where o.workspace_id = l.workspace_id and o.cycle_id = l.cycle_id
          and o.reference_table = 'loan_contracts' and o.reference_id = l.id and o.operation_type = 'legacy_opening'
      )
  ) then
    raise exception 'El socio tiene un prestamo activo sin evidencia de desembolso. Concilie el prestamo.';
  end if;
  for loan in
    select l.id, l.status, l.legacy_id, l.start_date, o.effective_date
    from public.loan_contracts l
    join public.financial_operations o on o.id = l.disbursed_operation_id or (
      l.disbursed_operation_id is null and o.workspace_id = l.workspace_id and o.cycle_id = l.cycle_id
      and o.reference_table = 'loan_contracts' and o.reference_id = l.id and o.operation_type = 'legacy_opening'
    )
    where l.cycle_id = (snapshot->>'cycle_id')::uuid and l.borrower_member_id = (snapshot->>'member_id')::uuid
      and not exists (select 1 from public.financial_operations r where r.reverses_operation_id = o.id and r.effective_date <= p_cut_date)
      and (l.status = 'active' or (o.effective_date <= p_cut_date and l.start_date <= p_cut_date
           and public.loan_remaining_principal_at(l.id, p_cut_date) <> 0))
    order by l.id
  loop
    if loan.effective_date > p_cut_date or loan.start_date > p_cut_date then
      blockers := blockers || jsonb_build_array(format('Préstamo %s: el desembolso es posterior al corte.',
        coalesce(loan.legacy_id, left(loan.id::text, 8))));
      continue;
    end if;
    quote := public.loan_exit_quote(loan.id, p_cut_date);
    if quote->>'blocking_reason' is not null then
      blockers := blockers || jsonb_build_array(format('Préstamo %s: %s',
        coalesce(loan.legacy_id, left(loan.id::text, 8)), quote->>'blocking_reason'));
    elsif loan.status <> 'active' then
      blockers := blockers || jsonb_build_array(format('Préstamo %s: su estado actual difiere del saldo al corte. Concilia el préstamo.',
        coalesce(loan.legacy_id, left(loan.id::text, 8))));
    end if;
    if (quote->>'total_due')::numeric = 0 then continue; end if;
    items := items || jsonb_build_array(jsonb_build_object(
      'loan_id', loan.id, 'principal_amount', quote->'principal_due', 'interest_amount', quote->'interest_due',
      'quote', quote || jsonb_build_object('quote_hash', md5(quote::text))
    ));
    principal_total := principal_total + (quote->>'principal_due')::numeric;
    interest_total := interest_total + (quote->>'interest_due')::numeric;
    agreed_total := agreed_total + (quote->>'special_agreement_interest')::numeric;
    satisfied_total := satisfied_total + (quote->>'interest_satisfied')::numeric;
  end loop;

  debt_total := principal_total + interest_total;
  net := (snapshot->>'net')::numeric + (snapshot->>'debts')::numeric - debt_total;
  transfer := case when (snapshot->>'completion_received')::numeric > 0 then net else round(net, 0) end;
  snapshot := snapshot || jsonb_build_object(
    'loan_quote_version', 'v12-dated-exit', 'principal_debt', principal_total,
    'loan_quote_blockers', blockers,
    'loan_interest_due', interest_total, 'loan_interest_due_at_cut', interest_total - agreed_total,
    'p013_first_month_interest', agreed_total, 'loan_interest_satisfied', satisfied_total,
    'debts', debt_total, 'debt_items', items, 'net', net,
    'transfer_amount', transfer, 'rounding_adjustment', transfer - net,
    'confirmation_inputs', jsonb_build_object('annual_admin_fee', coalesce(p_annual_admin_fee, 0),
      'penalty_amount', coalesce(p_penalty_amount, 0), 'other_discounts', coalesce(p_other_discounts, 0))
  );
  return snapshot || jsonb_build_object('preview_hash', md5(snapshot::text));
end
$$;
revoke all on function public.preview_member_settlement(uuid,date,numeric,numeric,numeric) from public, anon;
grant execute on function public.preview_member_settlement(uuid,date,numeric,numeric,numeric) to authenticated;

-- The existing public confirmation holds the cycle lock before entering this function.
-- Quote once, validate the hash, and post the amounts from that same snapshot.
CREATE OR REPLACE FUNCTION public.completion_confirm_base(p_cycle_member_id uuid, p_idempotency_key text, p_cut_date date, p_annual_admin_fee numeric, p_penalty_amount numeric, p_other_discounts numeric, p_preview_hash text)
 RETURNS member_settlements
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  actor uuid := auth.uid();
  cm public.cycle_members%rowtype;
  existing public.member_settlements%rowtype;
  created public.member_settlements%rowtype;
  op public.financial_operations%rowtype;
  preview jsonb;
  preview_hash text;
  entries jsonb;
  debt jsonb;
  prize jsonb;
  net numeric(18,2);
  transfer numeric(18,2);
  rounding numeric(18,2);
  loan_interest numeric(18,2);
  policy_pending numeric(18,2);
  prizes numeric(18,2);
begin
  if actor is null then raise exception 'Debe iniciar sesion.'; end if;
  select * into cm from public.cycle_members where id = p_cycle_member_id for update;
  if cm.id is null then raise exception 'Participacion no encontrada.'; end if;
  if not public.current_user_is_workspace_admin(cm.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  if length(trim(coalesce(p_idempotency_key, ''))) < 8 then raise exception 'Clave de idempotencia de liquidacion invalida.'; end if;
  if length(trim(coalesce(p_preview_hash, ''))) = 0 then raise exception 'La previsualizacion es obligatoria antes de confirmar.'; end if;

  select * into existing from public.member_settlements
  where workspace_id = cm.workspace_id and idempotency_key = trim(p_idempotency_key)
  for update;
  if existing.id is not null then
    if existing.cycle_member_id = cm.id and existing.cut_date = p_cut_date and existing.preview_hash is not distinct from trim(p_preview_hash)
       and (not (existing.snapshot ? 'confirmation_inputs') or existing.snapshot->'confirmation_inputs' = jsonb_build_object(
         'annual_admin_fee', coalesce(p_annual_admin_fee, 0), 'penalty_amount', coalesce(p_penalty_amount, 0),
         'other_discounts', coalesce(p_other_discounts, 0))) then
      return existing;
    end if;
    raise exception 'La clave de idempotencia de liquidacion ya existe con otro contenido.';
  end if;

  if cm.savings_status <> 'active' then raise exception 'La participacion de ahorro no esta activa.'; end if;
  if p_cut_date > public.fin_civil_today() then raise exception 'La fecha de corte futura solo se puede previsualizar.'; end if;

  preview := public.preview_member_settlement(p_cycle_member_id, p_cut_date, p_annual_admin_fee, p_penalty_amount, p_other_discounts);
  preview_hash := preview->>'preview_hash';
  if preview_hash is distinct from trim(p_preview_hash) then
    raise exception 'La previsualizacion esta obsoleta; calcule de nuevo antes de confirmar.';
  end if;
  if jsonb_array_length(preview->'loan_quote_blockers') > 0 then
    raise exception '%', preview->'loan_quote_blockers'->>0;
  end if;

  net := (preview->>'net')::numeric;
  if net < 0 then
    raise exception 'La liquidacion arroja deuda residual; falta politica para confirmar netos negativos.';
  end if;

  transfer := (preview->>'transfer_amount')::numeric;
  rounding := (preview->>'rounding_adjustment')::numeric;
  loan_interest := (preview->>'loan_interest_due')::numeric;
  prizes := (preview->>'pending_net_prizes')::numeric;
  policy_pending := round((preview->>'annual_admin_fee')::numeric + (preview->>'penalty')::numeric + (preview->>'other_discounts')::numeric, 2);

  insert into public.member_settlements (
    workspace_id, cycle_id, cycle_member_id, member_id, idempotency_key, cut_date,
    preview_hash, snapshot, net_amount, transfer_amount, rounding_adjustment, created_by
  ) values (
    cm.workspace_id, cm.cycle_id, cm.id, cm.member_id, trim(p_idempotency_key), p_cut_date,
    preview_hash, preview, net, transfer, rounding, actor
  ) returning * into created;

  entries := jsonb_build_array(
    jsonb_build_object('account','settlement_completion_liability','amount',coalesce((preview->>'completion_received')::numeric,0),'member_id',cm.member_id),
    jsonb_build_object('account', 'savings_liability', 'amount', (preview->>'capital')::numeric, 'member_id', cm.member_id),
    jsonb_build_object('account', 'savings_yield_expense', 'amount', (preview->>'recognized_yield')::numeric, 'member_id', cm.member_id),
    jsonb_build_object('account', 'settlements_payable', 'amount', -net, 'member_id', cm.member_id)
  );
  if prizes > 0 then
    entries := entries || jsonb_build_array(jsonb_build_object('account', 'prizes_payable', 'amount', prizes, 'member_id', cm.member_id));
  end if;
  for debt in select * from jsonb_array_elements(preview->'debt_items') loop
    entries := entries || jsonb_build_array(jsonb_build_object(
      'account', 'loans_receivable', 'amount', -(debt->>'principal_amount')::numeric,
      'member_id', cm.member_id, 'loan_id', debt->'loan_id'));
  end loop;
  if loan_interest > 0 then
    entries := entries || jsonb_build_array(
      jsonb_build_object('account', 'admin_payable', 'amount', -round(loan_interest * 0.10, 2), 'member_id', cm.member_id),
      jsonb_build_object('account', 'member_loan_profit_fund', 'amount', -round(loan_interest - round(loan_interest * 0.10, 2), 2), 'member_id', cm.member_id)
    );
  end if;
  if policy_pending > 0 then
    entries := entries || jsonb_build_array(jsonb_build_object('account', 'settlement_policy_pending', 'amount', -policy_pending, 'member_id', cm.member_id));
  end if;

  op := public.create_b_operation(
    cm.workspace_id, cm.cycle_id, p_idempotency_key, 'member_settlement_confirmed', p_cut_date,
    'member_settlements', created.id,
    jsonb_build_object('settlement_id', created.id, 'preview_hash', preview_hash, 'net', net, 'transfer', transfer,
      'loan_interest', loan_interest, 'loan_quote_version', preview->'loan_quote_version'),
    entries
  );

  update public.member_settlements set operation_id = op.id where id = created.id returning * into created;
  update public.cycle_members set savings_status = 'withdrawn', participates_in_savings = false where id = cm.id;

  for debt in select * from jsonb_array_elements(preview->'debt_items') loop
    insert into public.member_settlement_debt_applications (workspace_id, cycle_id, settlement_id, loan_id, principal_amount, interest_amount)
    values (cm.workspace_id, cm.cycle_id, created.id, (debt->>'loan_id')::uuid, (debt->>'principal_amount')::numeric, (debt->>'interest_amount')::numeric);
    -- The existing closure trigger applies the verified principal at the same effective cut.
    if not exists (
      select 1 from public.loan_contracts l where l.id = (debt->>'loan_id')::uuid and l.status = 'paid'
    ) then
      raise exception 'La compensacion no extingue el prestamo al corte.';
    end if;
  end loop;

  for prize in select * from jsonb_array_elements(preview->'prize_items') loop
    insert into public.member_settlement_prize_applications (workspace_id, cycle_id, settlement_id, prize_id, amount)
    values (cm.workspace_id, cm.cycle_id, created.id, (prize->>'prize_id')::uuid, (prize->>'net_amount')::numeric);
    update public.polla_prizes set status = 'settled' where id = (prize->>'prize_id')::uuid;
  end loop;

  insert into public.audit_events (workspace_id, actor_user_id, event_type, entity_table, entity_id, payload)
  values (cm.workspace_id, actor, 'member_settlement.confirmed', 'member_settlements', created.id, preview);

  return created;
end;
$function$;

-- Serialize changes to the loan set and agreement with both confirmation paths.
alter function public.confirm_loan_disbursement(uuid,text,date) rename to v12_confirm_loan_disbursement_base;
revoke all on function public.v12_confirm_loan_disbursement_base(uuid,text,date) from public, anon, authenticated;
create function public.confirm_loan_disbursement(p_loan_id uuid, p_idempotency_key text, p_disbursed_date date)
returns public.loan_contracts
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
begin
  select * into loan from public.loan_contracts where id = p_loan_id;
  if loan.id is null then raise exception 'Prestamo no encontrado.'; end if;
  if not public.current_user_is_workspace_admin(loan.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  perform 1 from public.cycles where id = loan.cycle_id for update;
  select * into loan from public.loan_contracts where id = p_loan_id for update;
  if loan.status = 'draft' and exists (
    select 1 from public.member_settlements s where s.cycle_id = loan.cycle_id
      and s.member_id = loan.borrower_member_id and s.status in ('confirmed','paid')
      and s.cut_date >= p_disbursed_date
  ) then
    raise exception 'El desembolso retroactivo se cruza con una cuenta final confirmada.';
  end if;
  return public.v12_confirm_loan_disbursement_base(p_loan_id, p_idempotency_key, p_disbursed_date);
end
$$;
revoke all on function public.confirm_loan_disbursement(uuid,text,date) from public, anon;
grant execute on function public.confirm_loan_disbursement(uuid,text,date) to authenticated;

alter function public.set_loan_settlement_agreement(uuid,text) rename to v12_set_loan_agreement_base;
revoke all on function public.v12_set_loan_agreement_base(uuid,text) from public, anon, authenticated;
create function public.set_loan_settlement_agreement(p_loan_id uuid, p_agreement_code text)
returns public.loan_contracts
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
begin
  select * into loan from public.loan_contracts where id = p_loan_id;
  if loan.id is null then raise exception 'Prestamo no encontrado.'; end if;
  if not public.current_user_is_workspace_admin(loan.workspace_id) then raise exception 'No tiene permiso sobre este workspace.'; end if;
  perform 1 from public.cycles where id = loan.cycle_id for update;
  return public.v12_set_loan_agreement_base(p_loan_id, p_agreement_code);
end
$$;
revoke all on function public.set_loan_settlement_agreement(uuid,text) from public, anon;
grant execute on function public.set_loan_settlement_agreement(uuid,text) to authenticated;

-- A provisional net with unresolved debt cannot authorize a supplementary receipt.
CREATE OR REPLACE FUNCTION public.record_settlement_completion(p_cycle_member_id uuid, p_idempotency_key text, p_received_date date, p_amount numeric, p_bank_account_id uuid, p_reference text, p_cut_date date, p_annual_admin_fee numeric, p_penalty_amount numeric, p_other_discounts numeric, p_preview_hash text)
 RETURNS financial_operations
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare cm public.cycle_members%rowtype;c public.cycles%rowtype;prior public.financial_operations%rowtype;payload jsonb;quote jsonb;
begin
  select * into c from public.cycles where id=(select cycle_id from public.cycle_members where id=p_cycle_member_id) for update;
  select * into cm from public.cycle_members where id=p_cycle_member_id for update;
  if cm.id is null or auth.uid()is null or not public.current_user_is_workspace_admin(cm.workspace_id)then raise exception 'No tiene permiso sobre este socio.';end if;
  payload:=jsonb_build_object('amount',p_amount,'reference',trim(p_reference),'bank_account_id',p_bank_account_id,'cycle_member_id',cm.id,'cut_date',p_cut_date,'annual_admin_fee',p_annual_admin_fee,'penalty',p_penalty_amount,'other_discounts',p_other_discounts,'preview_hash',p_preview_hash);
  select * into prior from public.financial_operations where workspace_id=cm.workspace_id and idempotency_key=trim(p_idempotency_key);
  if prior.id is not null then
    if prior.operation_type='member_settlement_completion'and prior.reference_id=cm.id and prior.effective_date=p_received_date and prior.payload=payload then return prior;end if;
    raise exception 'La clave del pago complementario tiene otro contenido.';
  end if;
  perform public.assert_money_2(p_amount,'pago complementario',true);
  if c.status<>'active' or cm.savings_status<>'active' or exists(select 1 from public.member_settlements where cycle_member_id=cm.id and status<>'reversed')then raise exception 'La cuenta final ya no admite pagos complementarios.';end if;
  if p_received_date is null or not isfinite(p_received_date)or p_received_date<c.starts_on or p_received_date>public.fin_civil_today()or p_received_date>p_cut_date or p_cut_date>public.fin_civil_today()then raise exception 'Fecha del pago complementario invalida; debe estar recibida al corte.';end if;
  if nullif(trim(p_reference),'')is null or length(trim(p_reference))>500 then raise exception 'Indique la referencia del dinero recibido.';end if;
  if p_bank_account_id is not null and not exists(select 1 from public.bank_accounts where id=p_bank_account_id and workspace_id=cm.workspace_id and status='active')then raise exception 'Cuenta bancaria no disponible.';end if;
  quote:=public.preview_member_settlement(cm.id,p_cut_date,p_annual_admin_fee,p_penalty_amount,p_other_discounts);
  if nullif(trim(p_preview_hash),'')is null or quote->>'preview_hash' is distinct from trim(p_preview_hash)then raise exception 'La previsualizacion esta obsoleta; calcule de nuevo antes de confirmar.';end if;
  if jsonb_array_length(quote->'loan_quote_blockers') > 0 then
    raise exception '%', quote->'loan_quote_blockers'->>0;
  end if;
  if (quote->>'net')::numeric>=0 then raise exception 'Esta cuenta final no tiene faltante; no registre un pago complementario.';end if;
  if exists(select 1 from public.financial_operations o where o.workspace_id=cm.workspace_id and o.operation_type='member_settlement_completion'and o.payload->>'reference'=trim(p_reference)and(o.payload->>'bank_account_id')::uuid is not distinct from p_bank_account_id and not exists(select 1 from public.financial_operations r where r.reverses_operation_id=o.id))then raise exception 'La referencia bancaria ya fue registrada.';end if;
  return public.create_b_operation(cm.workspace_id,cm.cycle_id,p_idempotency_key,'member_settlement_completion',p_received_date,'cycle_members',cm.id,payload,
    jsonb_build_array(jsonb_build_object('account','cash','amount',p_amount,'member_id',cm.member_id,'liquidity_location',case when p_bank_account_id is null then 'cash' else 'bank' end,'bank_account_id',p_bank_account_id),
      jsonb_build_object('account','settlement_completion_liability','amount',-p_amount,'member_id',cm.member_id)));
end $function$;

-- Netlify checks this capability after the entire migration commits.
-- The endpoint reports only a release version and has no access to account data.
create function public.natillera_release_schema() returns text
language sql immutable set search_path = pg_catalog as $$
  select '20261203000100'::text
$$;
revoke all on function public.natillera_release_schema() from public;
grant execute on function public.natillera_release_schema() to anon, authenticated;

notify pgrst, 'reload schema';
