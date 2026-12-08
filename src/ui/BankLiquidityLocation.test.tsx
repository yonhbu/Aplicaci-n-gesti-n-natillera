import { act, cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { BankAccount, Cycle, FinancialOperation, LedgerEntry } from '../lib/types';

const mocks = vi.hoisted(() => ({ locate: vi.fn() }));
vi.mock('../lib/supabase', () => ({ supabase: {} }));
vi.mock('../data/blockC', async original => ({
  ...await original<object>(),
  getServerCivilToday: vi.fn().mockResolvedValue('2026-12-08'),
  locateUnknownLiquidity: mocks.locate
}));

import { BankPanel } from './App';
import { FinancialCut } from './FinancialCut';

const cycle: Cycle = { id: 'cash-cycle', workspace_id: 'workspace', year: 2026, name: 'Ciclo TEST', starts_on: '2026-01-01', closes_on: '2026-12-05', status: 'active' };
const bank = { id: 'bank', display_name: 'Banco TEST', institution_name: 'Banco TEST', masked_identifier: '' } as BankAccount;
const scope = { cycle_id: cycle.id, workspace_id: cycle.workspace_id };
const operationDefaults = { ...scope, reference_table: null, reference_id: null, reverses_operation_id: null, created_at: '2026-12-08T15:00:00Z', payload: {} };
const operations: FinancialOperation[] = [
  { ...operationDefaults, id: 'old-receipt', idempotency_key: 'test-old-receipt', effective_date: '2026-12-05', operation_type: 'savings_contribution_linked' },
  { ...operationDefaults, id: 'located', idempotency_key: 'test-located', effective_date: '2026-12-07', operation_type: 'liquidity_transfer', payload: { from_location: 'unknown' } },
  { ...operationDefaults, id: 'new-receipt', idempotency_key: 'test-new-receipt', effective_date: '2026-12-07', operation_type: 'polla_contribution' }
];
const entryDefaults = { ...scope, account: 'cash', bank_account_id: null };
const entries: LedgerEntry[] = [
  { ...entryDefaults, id: 'entry1', operation_id: 'old-receipt', liquidity_location: 'unknown', amount: '100000' },
  { ...entryDefaults, id: 'entry2', operation_id: 'located', liquidity_location: 'unknown', amount: '-100000' },
  { ...entryDefaults, id: 'entry3', operation_id: 'located', liquidity_location: 'bank', bank_account_id: bank.id, amount: '100000' },
  { ...entryDefaults, id: 'entry4', operation_id: 'new-receipt', liquidity_location: 'unknown', amount: '70000' }
];

beforeEach(() => {
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date('2026-12-08T15:00:00Z'));
  localStorage.clear();
  sessionStorage.clear();
  mocks.locate.mockReset().mockResolvedValue(undefined);
});
afterEach(() => { cleanup(); vi.useRealTimers(); });

async function openLocation() {
  await act(async () => render(
    <FinancialCut cycle={cycle} today="2026-12-08">
      <BankPanel cycle={cycle} bankAccounts={[bank]} reconciliations={[]} ledgerEntries={entries}
        operations={operations} onSaved={vi.fn().mockResolvedValue(undefined)} onError={vi.fn()} />
    </FinancialCut>
  ));
  expect(screen.getByText(/Sin asignar al 05\/12\/2026.*100\.000/)).toBeVisible();
  expect(screen.getByText(/70\.000,00 sin asignar a banco o efectivo/)).toBeVisible();
  fireEvent.click(screen.getByRole('button', { name: /^Ubicar dinero$/ }));
  return within(screen.getByRole('dialog'));
}

describe('ubicar liquidez desde un informe histórico', () => {
  it('propone el monto de hoy, limita la fecha anterior y evita enviar los 100.000 históricos', async () => {
    const form = await openLocation();
    const amount = form.getByLabelText('Monto');
    const date = form.getByLabelText('Fecha', { exact: true });
    const submit = form.getByRole('button', { name: 'Registrar ubicación' });
    expect(date).toHaveValue('2026-12-08');
    expect(amount).toHaveValue('70.000');

    fireEvent.change(amount, { target: { value: '100.000' } });
    expect(submit).toBeDisabled();
    expect(form.getByText(/el monto supera el saldo disponible/i)).toBeVisible();
    fireEvent.change(date, { target: { value: '2026-12-05' } });
    expect(submit).toBeDisabled();
    expect(mocks.locate).not.toHaveBeenCalled();

    fireEvent.change(date, { target: { value: '2026-12-08' } });
    fireEvent.change(amount, { target: { value: '70.000' } });
    fireEvent.click(submit);
    await waitFor(() => expect(mocks.locate).toHaveBeenCalledWith(expect.objectContaining({
      amount: '70000.00', effectiveDate: '2026-12-08', toBankAccountId: bank.id
    })));
  });

  it('explica cuando el servidor encuentra menos dinero en la fecha elegida', async () => {
    const form = await openLocation();
    mocks.locate.mockRejectedValueOnce(new Error('El monto supera el dinero sin ubicar a esa fecha.'));
    fireEvent.change(form.getByLabelText('Monto'), { target: { value: '70.000' } });
    fireEvent.click(form.getByRole('button', { name: 'Registrar ubicación' }));
    await waitFor(() => expect(form.getByRole('alert')).toHaveTextContent(/el saldo sin ubicar cambió/i));
  });
});
