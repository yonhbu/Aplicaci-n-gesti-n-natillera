import { supabase } from '../lib/supabase';
import type { SavingsContribution } from '../lib/types';
import { fetchAllPages } from './pagination';

export interface RegisterContributionInput {
  cycleMemberId: string;
  amount: string;
  effectiveDate: string;
  appliedYear: number;
  appliedMonth: number;
  method: string;
  idempotencyKey: string;
}

export async function listSavingsContributions(cycleId: string): Promise<SavingsContribution[]> {
  return fetchAllPages(async (from, to) => {
    const { data, error } = await supabase
      .from('savings_contributions')
      .select('*')
      .eq('cycle_id', cycleId)
      .neq('status', 'reversed')
      .order('effective_date', { ascending: false })
      .order('created_at', { ascending: false })
      .order('id', { ascending: false })
      .range(from, to);

    if (error) {
      throw new Error(error.message);
    }

    return (data ?? []) as SavingsContribution[];
  });
}

export async function registerContribution(input: RegisterContributionInput): Promise<SavingsContribution> {
  const { data, error } = await supabase.rpc('register_savings_contribution', {
    p_cycle_member_id: input.cycleMemberId,
    p_idempotency_key: input.idempotencyKey,
    p_amount: input.amount,
    p_effective_date: input.effectiveDate,
    p_applied_year: input.appliedYear,
    p_applied_month: input.appliedMonth,
    p_method: input.method,
    p_source: 'manual'
  });

  if (error) {
    throw new Error(error.message);
  }

  return data as SavingsContribution;
}

export type ReceiptAllocation = 'automatic' | 'savings' | 'polla';
export interface MonthlyReceiptInput {
  cycleMemberId: string;
  month: number;
  receivedOn: string;
  total: string;
  allocation: ReceiptAllocation;
}
export interface MonthlyReceiptPreview {
  savings_due: string;
  polla_due: string;
  savings_amount: string;
  polla_amount: string;
  unallocated: string;
}
export interface MonthlyReceiptDraft extends MonthlyReceiptInput {
  method: 'cash' | 'bank_transfer' | 'bank_deposit';
  bankAccountId: string | null;
  savings: string;
  polla: string;
}

function receiptArgs(input: MonthlyReceiptInput) {
  return {
    p_cycle_member_id: input.cycleMemberId,
    p_month: input.month,
    p_received_on: input.receivedOn,
    p_total: input.total,
    p_allocation: input.allocation
  };
}

export async function previewMonthlyReceipt(input: MonthlyReceiptInput): Promise<MonthlyReceiptPreview> {
  const { data, error } = await supabase.rpc('preview_monthly_member_receipt', receiptArgs(input));
  if (error) throw new Error(error.message);
  return data;
}

export async function registerMonthlyReceipt(input: MonthlyReceiptDraft, idempotencyKey: string) {
  const { error } = await supabase.rpc('register_monthly_member_receipt', {
    ...receiptArgs(input),
    p_method: input.method,
    p_bank_account_id: input.bankAccountId,
    p_expected_savings: input.savings,
    p_expected_polla: input.polla,
    p_idempotency_key: idempotencyKey
  });
  if (error) throw new Error(error.message);
}
