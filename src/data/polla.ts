import { supabase } from '../lib/supabase';
import type { MemberCapitalCredit, PollaActivity, PollaContribution, PollaPrize } from '../lib/types';
import { fetchAllPages } from './pagination';

export class PollaReversalError extends Error {
  constructor(message: string, readonly code: string, readonly uncertain: boolean, readonly evidence?: { operation_id?: string; cut_date?: string }) {
    super(message);
  }
}

function reversalError(error: { message: string; code: string; details: string | null }, status: number) {
  let evidence;
  if (error.details && ['P1221', 'P1222'].includes(error.code)) {
    try { evidence = JSON.parse(error.details); } catch { /* Only structured dependency evidence is shown. */ }
  }
  const uncertain = !status || [408, 429, 500, 502, 503, 504].includes(status) || error.code.startsWith('08');
  return new PollaReversalError(error.message, error.code || (status ? `HTTP_${status}` : 'NO_RESPONSE'), uncertain, evidence);
}

export async function reversePollaPrize(input: {prizeId:string;idempotencyKey:string;effectiveDate:string;reason:string}) {
  const { data, error, status } = await supabase.rpc('reverse_polla_prize', {
    p_prize_id: input.prizeId, p_idempotency_key: input.idempotencyKey,
    p_effective_date: input.effectiveDate, p_reason: input.reason
  }).abortSignal(AbortSignal.timeout(12000));
  if (error) throw reversalError(error, status);
  if (!data?.id) throw new PollaReversalError('Respuesta incompleta del reverso.', 'NO_RESPONSE', true);
}

export async function lookupPollaPrizeReversal(prizeId: string, key: string): Promise<'posted' | 'already_reversed' | 'conflict' | 'absent'> {
  const { data, error, status } = await supabase.rpc('polla_prize_reversal_status', {
    p_prize_id: prizeId, p_idempotency_key: key
  }).abortSignal(AbortSignal.timeout(12000));
  if (error) throw reversalError(error, status);
  if (!['posted', 'already_reversed', 'conflict', 'absent'].includes(data)) throw new PollaReversalError('Respuesta incompleta de la consulta.', 'NO_RESPONSE', true);
  return data;
}
export async function cancelPollaActivity(input: {activityId:string;idempotencyKey:string;reason:string}) {
  const {error}=await supabase.rpc('cancel_polla_activity',{p_activity_id:input.activityId,p_idempotency_key:input.idempotencyKey,p_reason:input.reason});
  if(error)throw new Error(error.message);
}

export async function listPollaActivities(cycleId: string): Promise<PollaActivity[]> {
  return fetchAllPages(async (from, to) => {
    const { data, error } = await supabase
      .from('polla_activities')
      .select('*')
      .eq('cycle_id', cycleId)
      .order('period_month', { ascending: true })
      .order('id', { ascending: true })
      .range(from, to);
    if (error) throw new Error(error.message);
    return (data ?? []) as PollaActivity[];
  });
}

export async function listPollaPrizes(cycleId: string): Promise<PollaPrize[]> {
  return fetchAllPages(async (from, to) => {
    const { data, error } = await supabase
      .from('polla_prizes')
      .select('*,game:polla_games(game_type,played_on)')
      .eq('cycle_id', cycleId)
      .order('created_at', { ascending: false })
      .order('id', { ascending: false })
      .range(from, to);
    if (error) throw new Error(error.message);
    return (data ?? []) as PollaPrize[];
  });
}

export async function listPollaContributions(cycleId: string): Promise<PollaContribution[]> {
  return fetchAllPages(async (from, to) => {
    const { data, error } = await supabase
      .from('polla_contributions')
      .select('*')
      .eq('cycle_id', cycleId)
      .order('created_at', { ascending: false })
      .order('id', { ascending: false })
      .range(from, to);
    if (error) throw new Error(error.message);
    return (data ?? []) as PollaContribution[];
  });
}

export async function createPollaActivity(input: {
  cycleId: string;
  year: number;
  month: number;
  name: string;
}) {
  const { data, error } = await supabase.rpc('create_polla_activity', {
    p_cycle_id: input.cycleId,
    p_period_year: input.year,
    p_period_month: input.month,
    p_name: input.name
  });
  if (error) throw new Error(error.message);
  return data as PollaActivity;
}

export async function registerPollaContribution(input: {
  activityId: string;
  cycleMemberId: string;
  amount: string;
  paidDate: string;
  idempotencyKey: string;
}) {
  const { error } = await supabase.rpc('register_polla_contribution', {
    p_activity_id: input.activityId,
    p_cycle_member_id: input.cycleMemberId,
    p_idempotency_key: input.idempotencyKey,
    p_amount: input.amount,
    p_paid_date: input.paidDate
  });
  if (error) throw new Error(error.message);
}

export async function awardPollaPrize(input: {
  activityId: string;
  winnerCycleMemberId: string;
  grossAmount: string;
  awardedAt: string;
  idempotencyKey: string;
}) {
  const { data, error } = await supabase.rpc('award_polla_prize', {
    p_activity_id: input.activityId,
    p_winner_cycle_member_id: input.winnerCycleMemberId,
    p_idempotency_key: input.idempotencyKey,
    p_gross_amount: input.grossAmount,
    p_awarded_at: input.awardedAt
  });
  if (error) throw new Error(error.message);
  return data as PollaPrize;
}

export async function payPollaPrize(prizeId: string, paidDate: string, idempotencyKey: string, liquidityLocation: 'bank' | 'cash', bankAccountId: string | null) {
  const { error } = await supabase.rpc('pay_polla_prize', {
    p_prize_id: prizeId,
    p_idempotency_key: idempotencyKey,
    p_paid_date: paidDate,
    p_liquidity_location: liquidityLocation,
    p_bank_account_id: bankAccountId
  });
  if (error) throw new Error(error.message);
}

export async function confirmLegacyPollaPrizeUnpaid(prizeId: string, note: string) {
  const { error } = await supabase.rpc('confirm_legacy_polla_prize_unpaid', {
    p_prize_id: prizeId,
    p_note: note
  });
  if (error) throw new Error(error.message);
}

// FIN-02: el premio neto se acredita al capital del ganador; no se paga en efectivo.
export async function awardPollaPrizeToCapital(input: { activityId: string; winnerCycleMemberId: string; grossAmount: string; awardedAt: string; idempotencyKey: string }) {
  const { data, error } = await supabase.rpc('award_polla_prize_to_capital', {
    p_activity_id: input.activityId,
    p_winner_cycle_member_id: input.winnerCycleMemberId,
    p_idempotency_key: input.idempotencyKey,
    p_gross_amount: input.grossAmount,
    p_awarded_at: input.awardedAt
  });
  if (error) throw new Error(error.message);
  return data as PollaPrize;
}

export async function creditPollaPrizeToCapital(prizeId: string, creditedDate: string, idempotencyKey: string) {
  const { error } = await supabase.rpc('credit_polla_prize_to_capital', {
    p_prize_id: prizeId,
    p_idempotency_key: idempotencyKey,
    p_credited_date: creditedDate
  });
  if (error) throw new Error(error.message);
}

export async function listMemberCapitalCredits(cycleId: string): Promise<MemberCapitalCredit[]> {
  return fetchAllPages(async (from, to) => {
    const { data, error } = await supabase
      .from('member_capital_credits')
      .select('*')
      .eq('cycle_id', cycleId)
      .is('reversed_at', null)
      .order('effective_date', { ascending: false })
      .order('id', { ascending: false })
      .range(from, to);
    if (error) throw new Error(error.message);
    return (data ?? []) as MemberCapitalCredit[];
  });
}

export interface PollaMonthBudget {
  period_year: number;
  period_month: number;
  collected: string;
  consumed: string;
  available: string;
  discrepancy: string;
  issue: boolean;
}

export interface PollaMonthlyReconciliation {
  months: PollaMonthBudget[];
  global_pool: string;
  assigned_pool: string;
  other_period_pool: string;
  unassigned_pool: string;
}

export async function getPollaMonthlyReconciliation(cycleId: string): Promise<PollaMonthlyReconciliation> {
  const { data, error } = await supabase.rpc('polla_monthly_reconciliation', { p_cycle_id: cycleId });
  if (error) throw new Error(error.message);
  return data;
}

export interface PollaGameOptions {
  spendable: string;
  commission: string;
  winner_ids: string[];
}

export async function getPollaGameOptions(cycleId: string, month: number, playedOn: string): Promise<PollaGameOptions> {
  const { data, error } = await supabase.rpc('polla_game_options', { p_cycle_id: cycleId, p_month: month, p_played_on: playedOn });
  if (error) throw new Error(error.message);
  return data;
}

export interface PollaGameDraft {
  activityId: string;
  winnerCycleMemberId: string;
  grossAmount: string;
  playedOn: string;
  gameType: string;
}

export async function registerPollaGame(input: PollaGameDraft, idempotencyKey: string) {
  const { error } = await supabase.rpc('register_polla_game', {
    p_activity_id: input.activityId,
    p_winner_cycle_member_id: input.winnerCycleMemberId,
    p_idempotency_key: idempotencyKey,
    p_gross_amount: input.grossAmount,
    p_played_on: input.playedOn,
    p_game_type: input.gameType
  });
  if (error) throw new Error(error.message);
}
