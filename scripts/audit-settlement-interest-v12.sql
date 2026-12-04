-- psql -X -v ON_ERROR_STOP=1 -v cycle_id=<uuid> -v cut_date=2026-12-05 -f <this-file>
-- Use a read-only role on a verified snapshot. Output contains private financial data.
begin transaction isolation level repeatable read read only;

-- Active inventory and loans associated with every confirmed or paid final account.
-- An historical candidate is a review signal. The historical agreement and amendments
-- must be verified independently. No calculation here changes the settlement.
with scope as (
  select :'cycle_id'::uuid cycle_id, :'cut_date'::date cut_date
), targets as (
  select l.id loan_id, null::uuid settlement_id, t.cut_date
  from scope t join public.loan_contracts l on l.cycle_id = t.cycle_id and l.status = 'active'
  union all
  select l.id, s.id, s.cut_date
  from scope t join public.member_settlements s on s.cycle_id = t.cycle_id and s.status in ('confirmed', 'paid')
  join public.loan_contracts l on l.cycle_id = s.cycle_id and l.borrower_member_id = s.member_id
  where l.start_date <= s.cut_date
    and exists (
      select 1 from public.financial_operations o
      where (o.id = l.disbursed_operation_id or
        (o.cycle_id = l.cycle_id and o.reference_table = 'loan_contracts' and o.reference_id = l.id and o.operation_type = 'legacy_opening'))
        and o.effective_date <= s.cut_date
        and not exists (select 1 from public.financial_operations r where r.reverses_operation_id = o.id and r.effective_date <= s.cut_date)
    )
), facts as (
  select t.*, m.display_name, l.external_borrower_name, l.legacy_id, l.status, l.method, l.rate_unit, l.rate_value,
    l.start_date, l.term_months, l.settlement_agreement_code, l.prepayment_first_month_interest,
    l.principal, l.legacy_paid_capital_amount, l.legacy_paid_interest_amount,
    p.capital, p.interest, p.reversed_interest, p.later_interest, p.operations,
    offsets.principal_before, offsets.interest_before, offsets.interest_in_account, offsets.applications,
    sch.matured_pending, sch.future_interest, sch.total, sch.legacy_unverified
  from targets t join public.loan_contracts l on l.id = t.loan_id
  left join public.members m on m.id = l.borrower_member_id
  left join lateral (
    select coalesce(sum(lp.capital_amount) filter (where o.effective_date <= t.cut_date
          and (r.effective_date > t.cut_date or (r.id is null and lp.status = 'posted'))), 0) capital,
      coalesce(sum(lp.interest_amount) filter (where o.effective_date <= t.cut_date
          and (r.effective_date > t.cut_date or (r.id is null and lp.status = 'posted'))), 0) interest,
      coalesce(sum(lp.interest_amount) filter (where r.effective_date <= t.cut_date), 0) reversed_interest,
      coalesce(sum(lp.interest_amount) filter (where o.effective_date > t.cut_date and r.id is null and lp.status = 'posted'), 0) later_interest,
      jsonb_agg(jsonb_build_object('id', o.id, 'date', o.effective_date, 'reversed_at', r.effective_date,
        'interest', lp.interest_amount, 'capital', lp.capital_amount) order by o.effective_date, o.id) operations
    from public.loan_payments lp join public.financial_operations o on o.id = lp.operation_id
    left join public.financial_operations r on r.reverses_operation_id = o.id
    where lp.loan_id = t.loan_id
  ) p on true
  left join lateral (
    select coalesce(sum(e.principal_amount) filter (where e.settlement_id is distinct from t.settlement_id
        and e.effective_date <= t.cut_date and (e.reversal_date is null or e.reversal_date > t.cut_date)), 0) principal_before,
      coalesce(sum(e.interest_amount) filter (where e.settlement_id is distinct from t.settlement_id
        and e.effective_date <= t.cut_date and (e.reversal_date is null or e.reversal_date > t.cut_date)), 0) interest_before,
      coalesce(sum(e.interest_amount) filter (where e.settlement_id = t.settlement_id), 0) interest_in_account,
      jsonb_agg(to_jsonb(e) order by e.effective_date, e.id) applications
    from public.loan_settlement_effects e where e.loan_id = t.loan_id
  ) offsets on true
  left join lateral (
    select coalesce(sum(greatest(s.interest_due - a.applied, 0)) filter (
        where s.due_date <= t.cut_date and not s.legacy_declared_paid), 0) matured_pending,
      coalesce(sum(greatest(s.interest_due - a.applied, 0)) filter (
        where s.due_date > t.cut_date and not s.legacy_declared_paid), 0) future_interest,
      count(*) total, count(*) filter (where s.legacy_declared_paid) legacy_unverified
    from public.loan_schedules s
    cross join lateral (
      select coalesce(sum(pa.interest_amount), 0) applied
      from public.loan_payment_applications pa join public.loan_payments lp on lp.id = pa.payment_id
      join public.financial_operations o on o.id = lp.operation_id
      left join public.financial_operations r on r.reverses_operation_id = o.id
      where pa.schedule_id = s.id and o.effective_date <= t.cut_date
        and (r.effective_date > t.cut_date or (r.id is null and lp.status = 'posted'))
    ) a
    where s.loan_id = t.loan_id
      and (s.status <> 'cancelled' or l.cancelled_at > t.cut_date)
  ) sch on true
)
select loan_id, settlement_id, cut_date, coalesce(display_name, external_borrower_name) borrower, legacy_id,
  status, method, rate_unit, rate_value, start_date, term_months, settlement_agreement_code,
  principal - legacy_paid_capital_amount - capital - principal_before capital_al_corte_antes_de_compensar,
  prepayment_first_month_interest primer_interes, interest cobrado_al_corte, legacy_paid_interest_amount informado_legacy,
  reversed_interest revertido_al_corte, later_interest cobrado_despues, interest_before compensado_previamente,
  interest_in_account compensado_en_cuenta, matured_pending vencido_pendiente_segun_aplicaciones,
  future_interest programado_futuro, total cuotas_evaluadas, legacy_unverified cuotas_legacy_sin_cobro_fechado,
  case when prepayment_first_month_interest is not null
    and (method <> 'amortized' or rate_unit <> 'EA' or settlement_agreement_code = 'P013_FIRST_MONTH')
    and (principal - legacy_paid_capital_amount - capital - principal_before > 0)
    then greatest(prepayment_first_month_interest - interest - legacy_paid_interest_amount
      - interest_before - interest_in_account, 0) end diferencia_indiciaria_primer_interes,
  operations, applications
from facts
order by settlement_id nulls first, borrower, loan_id;

-- All confirmed/paid accounts, including accounts without loans.
with settlements as (
  select * from public.member_settlements where cycle_id = :'cycle_id'::uuid and status in ('confirmed', 'paid')
)
select s.id, m.display_name, s.status, s.cut_date, s.net_amount, s.transfer_amount, s.operation_id, s.paid_operation_id,
  s.snapshot->'debt_items' quote_items, e.interest applied_interest,
  j.principal ledger_principal, j.admin ledger_interest_admin, j.fund ledger_interest_fund, j.cash confirmation_cash,
  j.balance confirmation_balance, j.admin = round(e.interest * 0.10, 2)
    and j.fund = e.interest - round(e.interest * 0.10, 2) interest_split_matches,
  p.cash paid_cash, p.balance payment_balance, coalesce(p.cash, 0) + coalesce(s.transfer_amount, 0) payout_difference
from settlements s
join public.members m on m.id = s.member_id
cross join lateral (
  select coalesce(sum(interest_amount), 0) interest
  from public.member_settlement_debt_applications where settlement_id = s.id
) e
cross join lateral (
  select -coalesce(sum(amount) filter (where account = 'loans_receivable'), 0) principal,
    -coalesce(sum(amount) filter (where account = 'admin_payable'), 0) admin,
    -coalesce(sum(amount) filter (where account = 'member_loan_profit_fund'), 0) fund,
    coalesce(sum(amount) filter (where account = 'cash'), 0) cash, sum(amount) balance
  from public.ledger_entries where operation_id = s.operation_id
) j
cross join lateral (
  select sum(amount) filter (where account = 'cash') cash, sum(amount) balance
  from public.ledger_entries where operation_id = s.paid_operation_id
) p
order by s.cut_date, s.id;

-- Compare actual recognition (including historical classification) and all dated reversals of it.
with interest_ops as (
  select o.id, o.operation_type, coalesce(p.interest_amount,
    (o.payload->>'interest')::numeric,
    (select sum(a.interest_amount) from public.member_settlement_debt_applications a where a.settlement_id = s.id), 0) interest
  from public.financial_operations o
  left join public.loan_payments p on p.operation_id = o.id
  left join public.member_settlements s on s.operation_id = o.id
  where o.cycle_id = :'cycle_id'::uuid and o.effective_date <= :'cut_date'::date
    and o.operation_type in ('loan_payment', 'loan_prepayment', 'legacy_loan_interest_correction', 'member_settlement_confirmed')
), events as (
  select id, operation_type, interest, 1 direction from interest_ops
  union all
  select r.id, o.operation_type, o.interest, -1
  from interest_ops o join public.financial_operations r on r.reverses_operation_id = o.id
    and r.effective_date <= :'cut_date'::date
), reconciled as (
  select ev.operation_type, ev.direction, ev.interest,
    ev.direction * -coalesce(sum(e.amount) filter (where e.account = 'admin_payable'), 0) admin,
    ev.direction * -coalesce(sum(e.amount) filter (where e.account = 'member_loan_profit_fund'), 0) fund
  from events ev left join public.ledger_entries e on e.operation_id = ev.id
  group by ev.id, ev.operation_type, ev.direction, ev.interest
)
select operation_type, direction, count(*) operations,
  round(sum(direction * interest), 2) signed_recognized_interest,
  round(sum(direction * admin), 2) signed_admin, round(sum(direction * fund), 2) signed_fund,
  count(*) filter (where admin <> round(interest * 0.10, 2) or fund <> interest - round(interest * 0.10, 2))
    interest_split_discrepancies
from reconciled group by operation_type, direction order by operation_type, direction;

rollback;
