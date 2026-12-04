-- Settle the last imported fixed-amount amortized installment against the
-- verified contract total. Keep the original schedule and prior receipts.
alter table public.loan_payment_applications add column final_installment_evidence jsonb
  check (final_installment_evidence is null or (schedule_id is not null and source='regular'));

create function public.quote_legacy_final_loan_installment(p_loan_id uuid, p_payment_date date)
returns jsonb language plpgsql stable security definer set search_path=public,pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
  installment record;
  outstanding numeric;
  open_count bigint;
  scheduled_capital numeric;
  scheduled_interest numeric;
  schedule_rows bigint;
  declared_capital numeric;
  declared_interest numeric;
  source_contract jsonb;
  source_count bigint;
  contract_installment numeric;
  total_collected numeric;
  final_collected numeric;
  outstanding_total numeric;
  contract_total numeric;
  receivable numeric;
  zero_interest boolean:=false;
  verified boolean:=false;
begin
  select * into loan from public.loan_contracts where id=p_loan_id;
  if loan.id is null or not public.current_user_is_workspace_admin(loan.workspace_id) then
    raise exception using errcode='42501', message='No tiene permiso sobre este prestamo.';
  end if;
  if loan.status<>'active' or loan.legacy_id is null or loan.method<>'amortized'
      or loan.rate_unit<>'MONTHLY_FIXED' or loan.settlement_agreement_code is not null then
    return null;
  end if;
  if p_payment_date is null or not isfinite(p_payment_date) or p_payment_date<loan.start_date then
    raise exception using errcode='22023', message='Fecha de cobro invalida.';
  end if;
  select count(*) into open_count from public.loan_schedule_progress
  where loan_id=loan.id and status not in ('paid','cancelled');
  if open_count<>1 then return null; end if;
  select * into installment from public.loan_schedule_progress
  where loan_id=loan.id and status not in ('paid','cancelled');
  if installment.installment_number<>loan.term_months then return null; end if;

  outstanding:=public.loan_remaining_principal_at(loan.id,p_payment_date);
  scheduled_capital:=greatest(installment.principal_due-installment.principal_paid,0);
  scheduled_interest:=greatest(installment.interest_due-installment.interest_paid,0);
  if outstanding=scheduled_capital then return null; end if;

  select count(*),coalesce(sum(principal_due)filter(where legacy_declared_paid),0),
         coalesce(sum(interest_due)filter(where legacy_declared_paid),0)
  into schedule_rows,declared_capital,declared_interest
  from public.loan_schedules where loan_id=loan.id;
  select count(*),(jsonb_agg(m.payload)->0) into source_count,source_contract
  from public.legacy_operational_import_mappings m
  where m.workspace_id=loan.workspace_id and m.cycle_id=loan.cycle_id
    and m.target_id=loan.id and m.target_table='loan_contracts' and m.source_type='loan' and m.source_id=loan.legacy_id;
  if source_count=1 and source_contract->>'scheduledPayment' ~ '^[0-9]{1,16}(\.[0-9]{1,2})?$'
     and source_contract->>'principal'=loan.principal::text
     and source_contract->>'termMonths'=loan.term_months::text then
    contract_installment:=(source_contract->>'scheduledPayment')::numeric;
  end if;
  select loan.legacy_paid_capital_amount+loan.legacy_paid_interest_amount+coalesce(sum(amount),0)
  into total_collected from public.loan_payments
  where loan_id=loan.id and status='posted' and payment_date<=p_payment_date;
  final_collected:=installment.principal_paid+installment.interest_paid;
  -- The original zero-rate calculator rounded principal / term to pesos.
  -- Here full capital and zero interest are both evidenced by the source.
  zero_interest:=coalesce(loan.rate_value=0 and source_contract->>'monthlyRate' ~ '^0(\.0+)?$'
    and contract_installment=round(loan.principal/loan.term_months,0)
    and loan.legacy_paid_interest_amount=0 and not exists(
      select 1 from public.loan_schedules s where s.loan_id=loan.id and s.interest_due<>0
    ) and not exists(
      select 1 from public.loan_payments p where p.loan_id=loan.id and p.status='posted' and p.interest_amount<>0
    ),false);
  contract_total:=case when zero_interest then loan.principal else contract_installment*loan.term_months end;
  outstanding_total:=contract_total-total_collected;
  select coalesce(sum(e.amount),0) into receivable
  from public.ledger_entries e join public.financial_operations o on o.id=e.operation_id
  where e.loan_id=loan.id and e.account='loans_receivable' and o.effective_date<=p_payment_date;

  verified:=coalesce(
    contract_installment>0 and contract_total>=loan.principal
    and schedule_rows=loan.term_months
    and declared_capital=loan.legacy_paid_capital_amount and declared_interest=loan.legacy_paid_interest_amount
    and not exists(select 1 from public.loan_schedules s where s.loan_id=loan.id
      and (s.status='cancelled' or s.principal_due+s.interest_due<>contract_installment))
    and total_collected-final_collected=contract_installment*(loan.term_months-1)
    and receivable=outstanding and outstanding>=0 and outstanding_total>0 and outstanding_total>=outstanding
    and (not zero_interest or outstanding_total=outstanding)
    and not exists(select 1 from public.loan_settlement_effects e where e.loan_id=loan.id and e.reversal_date is null)
    and not exists(select 1 from public.loan_payments p where p.loan_id=loan.id
      and ((p.status='posted' and p.payment_date>p_payment_date)
        or exists(select 1 from public.financial_operations r
          where r.reverses_operation_id=p.operation_id and r.effective_date>p_payment_date))),false);

  return jsonb_build_object(
    'rule',case when zero_interest then 'legacy-zero-interest-principal-final-v1' else 'legacy-fixed-installment-final-v1' end,
    'verified',verified,'schedule_id',installment.id,
    'due_date',installment.due_date,'pending_capital',outstanding::text,
    'scheduled_capital',scheduled_capital::text,'scheduled_interest',scheduled_interest::text,
    'difference',(outstanding-scheduled_capital)::text,
    'scheduled_total',(scheduled_capital+scheduled_interest)::text,
    'contract_installment',contract_installment::text,
    'paid_total',total_collected::text,'contract_total',contract_total::text,
    'amount',case when verified then outstanding_total::text end,
    'interest',case when verified then (outstanding_total-outstanding)::text end
  );
end $$;
revoke all on function public.quote_legacy_final_loan_installment(uuid,date) from public,anon;
grant execute on function public.quote_legacy_final_loan_installment(uuid,date) to authenticated;

-- The status check is scoped and serialized with the original write. Reposts
-- still use the same key after an absent result, including delayed delivery.
create function public.loan_payment_attempt_status(p_loan_id uuid, p_idempotency_key text)
returns text language plpgsql security definer set search_path=public,pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
  receipt public.loan_payments%rowtype;
begin
  select * into loan from public.loan_contracts where id=p_loan_id;
  if loan.id is null or not public.current_user_is_workspace_admin(loan.workspace_id) then
    raise exception using errcode='42501', message='No tiene permiso sobre este prestamo.';
  end if;
  perform 1 from public.cycles where id=loan.cycle_id for key share;
  select * into receipt from public.loan_payments
  where workspace_id=loan.workspace_id and idempotency_key=btrim(p_idempotency_key);
  if receipt.id is null then return 'absent'; end if;
  if receipt.loan_id<>loan.id then return 'conflict'; end if;
  return receipt.status;
end $$;
revoke all on function public.loan_payment_attempt_status(uuid,text) from public,anon;
grant execute on function public.loan_payment_attempt_status(uuid,text) to authenticated;

-- Keep the original public boundary and all internal callers, including prepays.
alter function public.record_loan_payment(uuid,text,date,numeric,numeric,numeric,text)
  rename to v121_record_loan_payment_base;
revoke all on function public.v121_record_loan_payment_base(uuid,text,date,numeric,numeric,numeric,text) from public,anon,authenticated;

create function public.record_loan_payment(
  p_loan_id uuid,p_idempotency_key text,p_payment_date date,p_amount numeric,
  p_capital_amount numeric,p_interest_amount numeric,p_kind text default 'regular'
)
returns public.loan_payments language plpgsql security definer set search_path=public,pg_temp as $$
declare
  loan public.loan_contracts%rowtype;
  quote jsonb;
  outstanding numeric;
  interest numeric;
  payment public.loan_payments%rowtype;
  installment_id uuid;
  closes_installment boolean:=false;
  verified boolean:=false;
begin
  select * into loan from public.loan_contracts where id=p_loan_id;
  if loan.id is not null and public.current_user_is_workspace_admin(loan.workspace_id)
      and coalesce(p_kind,'regular')='regular' and loan.legacy_id is not null and loan.method='amortized'
      and loan.rate_unit='MONTHLY_FIXED' and loan.settlement_agreement_code is null then
    perform 1 from public.cycles where id=loan.cycle_id for update;
    if not exists(select 1 from public.loan_payments
      where workspace_id=loan.workspace_id and idempotency_key=btrim(p_idempotency_key)) then
      quote:=public.quote_legacy_final_loan_installment(p_loan_id,p_payment_date);
      if quote is not null then
        outstanding:=(quote->>'pending_capital')::numeric;
        interest:=(quote->>'interest')::numeric;
        verified:=(quote->>'verified')::boolean;
        closes_installment:=p_capital_amount>=outstanding;
        if closes_installment then
          if not verified then
            raise exception using errcode='P1201', message='La ultima cuota importada requiere conciliacion de capital.';
          end if;
          if p_amount is distinct from (quote->>'amount')::numeric or p_capital_amount is distinct from outstanding
             or p_interest_amount is distinct from interest then
            raise exception using errcode='P1202', message='El cobro no coincide con la ultima cuota cotizada.';
          end if;
        elsif p_interest_amount>coalesce(interest,(quote->>'scheduled_interest')::numeric)
          or (not verified and p_capital_amount>=(quote->>'scheduled_capital')::numeric
            and p_interest_amount>=(quote->>'scheduled_interest')::numeric) then
          raise exception using errcode='P1202', message='El cobro parcial supera los componentes pendientes.';
        end if;
      end if;
    end if;
  end if;
  payment:=public.v121_record_loan_payment_base(
    p_loan_id,p_idempotency_key,p_payment_date,p_amount,p_capital_amount,p_interest_amount,p_kind
  );
  if verified then
    -- The existing writer applies up to the original projection. Attribute its
    -- residual to this same last installment with the verified source totals.
    installment_id:=(quote->>'schedule_id')::uuid;
    if exists(select 1 from public.loan_payment_applications a where a.payment_id=payment.id and a.schedule_id<>installment_id) then
      raise exception using errcode='P1201', message='El cobro tiene aplicaciones fuera de la ultima cuota.';
    end if;
    delete from public.loan_payment_applications a where a.payment_id=payment.id and a.schedule_id is null;
    insert into public.loan_payment_applications(
      workspace_id,cycle_id,loan_id,payment_id,schedule_id,capital_amount,interest_amount,source,rule_version,final_installment_evidence
    ) values (
      payment.workspace_id,payment.cycle_id,payment.loan_id,payment.id,installment_id,payment.capital_amount,
      payment.interest_amount,'regular',quote->>'rule',quote||jsonb_build_object('closes_installment',closes_installment)
    )
    on conflict(payment_id,schedule_id) do update
      set capital_amount=excluded.capital_amount,interest_amount=excluded.interest_amount,
          rule_version=excluded.rule_version,final_installment_evidence=excluded.final_installment_evidence;
  end if;
  return payment;
exception when others then
  -- Correlate the financial attempt without logging its amounts, note or destination.
  if p_idempotency_key ~ '^ui-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise log 'natillera operation=loan_payment reference=% sqlstate=%',p_idempotency_key,sqlstate;
  end if;
  raise;
end $$;
revoke all on function public.record_loan_payment(uuid,text,date,numeric,numeric,numeric,text) from public,anon;
grant execute on function public.record_loan_payment(uuid,text,date,numeric,numeric,numeric,text) to authenticated;

create or replace view public.loan_schedule_progress with(security_invoker=true) as
select s.id,s.workspace_id,s.cycle_id,s.loan_id,s.installment_number,s.due_date,s.principal_due,s.interest_due,
 case when s.legacy_declared_paid or paid.complete then 'paid'
      when c.closed then 'cancelled' else s.status end status,
 s.legacy_source_key,s.legacy_declared_paid,coalesce(a.capital,0) principal_paid,coalesce(a.interest,0) interest_paid,s.status source_status,
 coalesce(c.closed,false) and not s.legacy_declared_paid and not paid.complete closed_by_settlement
from public.loan_schedules s
left join lateral(
 select sum(pa.capital_amount) capital,sum(pa.interest_amount) interest,
   bool_or((pa.final_installment_evidence->>'closes_installment')::boolean) verified_close,
   bool_or(pa.final_installment_evidence is not null) verified_application
 from public.loan_payment_applications pa join public.loan_payments p on p.id=pa.payment_id
 where pa.schedule_id=s.id and p.status='posted'
) a on true
cross join lateral(select coalesce(a.verified_close,false) or (not coalesce(a.verified_application,false)
 and coalesce(a.capital,0)>=s.principal_due and coalesce(a.interest,0)>=s.interest_due and coalesce(a.capital,0)+coalesce(a.interest,0)>0) complete) paid
left join lateral(select l.status='paid' and exists(select 1 from public.loan_settlement_effects e
 where e.loan_id=l.id and e.principal_amount>0 and e.reversal_date is null) closed
 from public.loan_contracts l where l.id=s.loan_id)c on true;

create or replace function public.natillera_release_schema() returns text
language sql immutable set search_path = pg_catalog as $$
  select '20261204000100'::text
$$;

notify pgrst,'reload schema';
