import Decimal from 'decimal.js';
import type {SettlementPreview} from '../data/blockC';
import type {FinancialOperation,LoanContract,MemberCapitalCredit,PollaActivity,PollaPrize,SavingsContribution} from '../lib/types';
import {formatCop} from '../domain/money';
import {pollaLabel} from './pollaLabel';

const dateLabel=(value:string)=>new Intl.DateTimeFormat('es-CO',{day:'numeric',month:'short',year:'numeric',timeZone:'UTC'}).format(new Date(value+'T12:00:00Z'));

const loanPolicies: Record<string, string> = {
  'contract-fixed-policy': 'Primer interés contractual pendiente',
  'fin-qa008-ea-act365f-v1': 'Interés EA por días (ACT/365F)',
  P013_FIRST_MONTH: 'Acuerdo P013 · primer mes',
};

/** Amounts in the calculation always come from the server snapshot; metadata only explains them. */
export function SettlementDetails({snapshot,loans,prizes,activities,credits,memberId,cutDate,operations=[],contributions=[]}:{
  snapshot:SettlementPreview;loans:LoanContract[];prizes:PollaPrize[];activities:PollaActivity[];
  credits:MemberCapitalCredit[];memberId:string;cutDate:string;operations?:FinancialOperation[];contributions?:SavingsContribution[];
}){
  const debts=snapshot.debt_items??[];
  const creditItems=snapshot.credit_items??[];
  const sumCredits=(source:string)=>creditItems.filter(item=>item.source_type===source)
    .reduce((sum,item)=>sum.plus(item.amount),new Decimal(0));
  const prizeCredits=sumCredits('polla_prize'), bankCredits=sumCredits('bank_yield');
  const unknownCredits=new Decimal(snapshot.capital_credits??0).minus(prizeCredits).minus(bankCredits);
  const matchingCredit=(creditId:string)=>credits.find(c=>c.id===creditId&&c.cycle_member_id===memberId);
  const bankSources=operations.filter(o=>o.operation_type==='bank_interest_received'&&o.effective_date<=cutDate
    && !operations.some(r=>r.reverses_operation_id===o.id&&r.effective_date<=cutDate));
  const rows=[
    ['Aportes',formatCop(new Decimal(snapshot.capital).minus(snapshot.capital_credits??0),2),''],
    ['Premios acreditados al ahorro','+'+formatCop(prizeCredits,2),'tone-in'],
    ['Rendimiento bancario acreditado al ahorro','+'+formatCop(bankCredits,2),'tone-in'],
    ...(!unknownCredits.isZero()?[['Créditos sin desglose en esta liquidación','+'+formatCop(unknownCredits,2),'tone-in']]:[]),
    [snapshot.yield_policy==='bank_yield_equal_share'?'Rendimiento Pibank hasta el corte':'Rendimiento 12 % EA','+'+formatCop(snapshot.recognized_yield,2),'tone-in'],
    ['Premios pendientes por acreditar','+'+formatCop(snapshot.pending_net_prizes,2),'tone-in'],
    ['Préstamos pendientes','−'+formatCop(snapshot.debts,2),'tone-late'],
    ['Cuota de administración','−'+formatCop(snapshot.annual_admin_fee,2),'tone-late'],
    ['Multa por retiro','−'+formatCop(snapshot.penalty,2),'tone-late'],
    ['Otros descuentos','−'+formatCop(snapshot.other_discounts,2),'tone-late'],
    ...(new Decimal(snapshot.completion_received??0).gt(0)?[['Consignaciones para completar la cuenta final','+'+formatCop(snapshot.completion_received??0,2),'tone-in']]:[]),
  ];
  const prizeHistory=prizes.filter(p=>p.winner_cycle_member_id===memberId);
  return <>
    <div className="breakdown" aria-label="Desglose de la cuenta final">
      {rows.map(([label,value,tone])=><div key={label} className="value-row"><span>{label}</span><strong className={tone}>{value}</strong></div>)}
    </div>
    {creditItems.length>0?<details className="settlement-detail-list"><summary>Operaciones que respaldan los créditos</summary>
      {creditItems.map(item=>{
        const credit=matchingCredit(item.credit_id);
        return <div className="settlement-detail-item" key={item.credit_id}>
          <strong>{item.source_type==='polla_prize'?'Premio acreditado':item.source_type==='bank_yield'?'Rendimiento bancario acreditado':'Otro crédito'}</strong>
          <span>{dateLabel(item.effective_date)} · {formatCop(item.amount,2)}</span>
          <span>{credit?.operation_id?'Operación':'Referencia del crédito'} <code>{credit?.operation_id??item.credit_id}</code></span>
        </div>;
      })}
    </details>:null}
    {(snapshot.savings_sources?.length??0)>0?<details className="settlement-detail-list"><summary>Soportes de los aportes</summary>
      {snapshot.savings_sources?.map(item=>{
        const receipt=contributions.find(c=>c.id===item.contribution_id);
        const operation=receipt?.receipt_operation_id??operations.find(o=>o.reference_id===item.contribution_id&&o.operation_type==='savings_contribution_linked')?.id;
        return <div className="settlement-detail-item" key={item.contribution_id}>
          <span>{dateLabel(item.effective_date)} · {formatCop(item.amount,2)} · período {item.applied_month}/{item.applied_year}</span>
          <span>{operation?'Operación':'Referencia del aporte'} <code>{operation??item.contribution_id}</code></span>
        </div>;
      })}
    </details>:null}
    {snapshot.yield_policy==='bank_yield_equal_share'&&bankSources.length>0?<details className="settlement-detail-list"><summary>Ingresos bancarios registrados hasta el corte</summary>
      {bankSources.map(o=><div className="settlement-detail-item" key={o.id}><span>{dateLabel(o.effective_date)}</span><code>{o.id}</code></div>)}
    </details>:null}
    {debts.length>0?<section className="settlement-detail-list" aria-label="Préstamos incluidos en la cuenta final">
      <h3>Préstamos incluidos</h3>
      {debts.map(item=>{const loan=loans.find(l=>l.id===item.loan_id);const quote=item.quote;return <div className="settlement-detail-item" key={item.loan_id}>
        <strong>{loan?.legacy_id??`Préstamo ${item.loan_id.slice(0,8)}`}</strong>
        {loan?.legacy_note?<span className="muted">{loan.legacy_note}</span>:null}
        <div className="value-row"><span>Capital pendiente</span><strong>{formatCop(item.principal_amount,2)}</strong></div>
        {quote ? <>
          <div className="value-row"><span>Interés exigible al cancelar</span><strong>{formatCop(quote.interest_due_at_cut,2)}</strong></div>
          {quote.rule_version==='P013_FIRST_MONTH' ? <div className="value-row"><span>Interés por acuerdo P013</span><strong>{formatCop(quote.special_agreement_interest,2)}</strong></div> : null}
          <div className="value-row"><span>Interés ya satisfecho</span><strong>{formatCop(quote.interest_satisfied,2)}</strong></div>
          <details>
            <summary>Política y evidencia</summary>
            <p>{loanPolicies[quote.rule_version] ?? quote.rule_version}</p>
            {quote.evidence.first_quota ? <p>Primer vencimiento {dateLabel(quote.evidence.first_quota.due_date)} · interés programado {formatCop(quote.evidence.first_quota.interest,2)}</p> : null}
            <p>Interés vencido pendiente según cronograma {formatCop(quote.scheduled_interest_pending,2)}</p>
            {quote.interest_covered_until ? <p>Cobertura EA hasta {dateLabel(quote.interest_covered_until)} · interés calculado {formatCop(quote.evidence.ea_accrual ?? 0,2)}</p> : null}
            <p>Cobros {formatCop(quote.evidence.cash_interest,2)} · compensaciones previas {formatCop(quote.evidence.compensated_interest,2)} · interés histórico informado {formatCop(quote.evidence.legacy_interest,2)}</p>
          </details>
        </> : <div className="value-row"><span>Interés compensado</span><strong>{formatCop(item.interest_amount,2)}</strong></div>}
        <div className="value-row"><span>Total a compensar</span><strong>{formatCop(quote?.total_due ?? new Decimal(item.principal_amount).plus(item.interest_amount),2)}</strong></div>
      </div>;})}
    </section>:null}
    {prizeHistory.length>0?<section className="settlement-detail-list" aria-label="Premios y fecha de corte">
      <h3>Premios y fecha de corte</h3>
      <p className="muted">El corte incluye derechos con fecha efectiva hasta {dateLabel(cutDate)}. Los premios posteriores se muestran para explicar la diferencia y no se suman al neto.</p>
      {prizeHistory.map(prize=>{
        const credit=creditItems.map(item=>matchingCredit(item.credit_id)).find(c=>c?.prize_id===prize.id)
          ?? credits.find(c=>c.prize_id===prize.id&&!c.reversed_at)??credits.find(c=>c.prize_id===prize.id);
        const includedCredit=credit&&creditItems.some(c=>c.credit_id===credit.id);
        const includedPending=snapshot.prize_items?.some(p=>p.prize_id===prize.id);
        const effective=credit?.effective_date??prize.awarded_at;
        const status=includedCredit?'Incluido como capital':includedPending?'Incluido como premio pendiente':prize.status==='reversed'?'Revertido':credit?.reversed_at?'Acreditación revertida':effective&&effective>cutDate?'Después del corte · no incluido':prize.legacy_payment_status==='historical_payment_unverified'?'Registrado al corte inicial':prize.status==='paid'?'Ya pagado · no se entrega de nuevo':prize.status==='settled'?'Compensado en cuenta final': 'No incluido en este corte';
        return <div className="settlement-detail-item" key={prize.id}>
          <strong>{(()=>{const activity=activities.find(a=>a.id===prize.activity_id);return activity?pollaLabel(activity.name,activity.period_month):`Premio ${prize.id.slice(0,8)}`;})()}</strong>
          <div className="value-row"><span>Neto del premio</span><strong>{formatCop(prize.net_amount,2)}</strong></div>
          <span>{prize.game?.played_on?`Juego registrado el ${dateLabel(prize.game.played_on)}`:'Fecha de juego sin verificar'}</span>
          <span>{prize.awarded_at?`Premio reconocido el ${dateLabel(prize.awarded_at)}`:'Reconocimiento sin fecha verificada'}</span>
          {credit?<span>Acreditado al ahorro el {dateLabel(credit.effective_date)}</span>:null}
          {prize.award_operation_id?<span>Operación de reconocimiento <code>{prize.award_operation_id}</code></span>:null}
          <span className="settlement-item-status">{status}</span>
        </div>;
      })}
    </section>:null}
  </>;
}
