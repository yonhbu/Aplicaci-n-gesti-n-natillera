import { cleanup, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, expect, it } from 'vitest';
import type { SettlementPreview } from '../data/blockC';
import type { MemberCapitalCredit } from '../lib/types';
import { SettlementDetails } from './SettlementDetails';

afterEach(cleanup);

it('separates verified prize credits from bank credits and shows the underlying operation', () => {
  const prize = { credit_id: 'credit-one', source_type: 'polla_prize', amount: 45000, effective_date: '2026-12-02' };
  const bank = { credit_id: 'credit-two', source_type: 'bank_yield', amount: 1000, effective_date: '2026-12-04' };
  const snapshot: SettlementPreview = {
    preview_hash: 'synthetic', capital: 1146000, capital_credits: 46000, recognized_yield: 28188.73,
    recognized_yield_unrounded: 28188.73, yield_policy: 'bank_yield_equal_share', credit_items: [prize, bank],
    pending_net_prizes: 0, principal_debt: 300000, p013_first_month_interest: 0,
    debts: 315000, annual_admin_fee: 20000, penalty: 0, other_discounts: 0,
    net: 839188.73, transfer_amount: 839189, rounding_adjustment: .27
  };
  const credits = [
    { id: prize.credit_id, cycle_member_id: 'member', operation_id: 'synthetic-prize-operation', source_type: 'polla_prize' },
    { id: bank.credit_id, cycle_member_id: 'member', operation_id: 'synthetic-bank-operation', source_type: 'bank_yield' }
  ] as MemberCapitalCredit[];
  render(<SettlementDetails snapshot={snapshot} loans={[]} prizes={[]} activities={[]} credits={credits} memberId="member" cutDate="2026-12-05" />);
  expect(screen.getByText('Premios acreditados al ahorro').parentElement).toHaveTextContent('45.000,00');
  expect(screen.getByText('Rendimiento bancario acreditado al ahorro').parentElement).toHaveTextContent('1.000,00');
  expect(screen.getByText('Rendimiento Pibank hasta el corte').parentElement).toHaveTextContent('28.188,73');
  fireEvent.click(screen.getByText('Operaciones que respaldan los créditos'));
  expect(screen.getByText('synthetic-prize-operation')).toBeVisible();
  expect(screen.getByText('synthetic-bank-operation')).toBeVisible();
});
