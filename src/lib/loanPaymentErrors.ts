import { PAYMENT_NOTES_SCHEMA_REQUIRED } from './userMessages';

type Failure = 'validation' | 'state' | 'concurrency' | 'permission' | 'uncertain' | 'service';
type RpcError = { code?: string; message: string };

export class LoanPaymentError extends Error {
  constructor(readonly operation: string, readonly code: string, readonly failure: Failure, message: string) {
    super(message);
  }
}

export function loanPaymentError(operation: string, error: RpcError | undefined, status?: number, withNotes = false) {
  const code = error?.code || (status ? `HTTP_${status}` : 'NO_RESPONSE');
  const message = error?.message ?? '';
  if (message === 'Solo se cobran prestamos activos desembolsados.') {
    return new LoanPaymentError(operation, code, 'state', 'El préstamo ya no admite cobros. Revisa su estado y sus recibos.');
  }
  if (code === 'PGRST202' && withNotes) return new LoanPaymentError(operation, code, 'service', PAYMENT_NOTES_SCHEMA_REQUIRED);
  if (code === '42501' || status === 401 || status === 403 || /^No tiene permiso/.test(message)) {
    return new LoanPaymentError(operation, code, 'permission', 'Tu sesión no tiene permiso para esta operación. Revisa el acceso al préstamo.');
  }
  if (['40001', '40P01', '55P03', '23505'].includes(code) || /idempotencia|cotizacion cambio|no coincide con el intento original/i.test(message)) {
    return new LoanPaymentError(operation, code, 'concurrency', 'El intento o los saldos cambiaron. Revisa el estado del cobro y vuelve a calcular.');
  }
  if (code === 'P1201') return new LoanPaymentError(operation, code, 'validation', 'El capital de la última cuota difiere del saldo registrado. Concilia la diferencia antes de cerrar el préstamo.');
  if (code === 'P1202') return new LoanPaymentError(operation, code, 'validation', 'El importe o el desglose cambiaron. Consulta la última cuota antes de registrar el cobro.');
  if (message === 'El capital cobrado supera el saldo pendiente.') {
    return new LoanPaymentError(operation, code, 'validation', 'El capital del pago supera el saldo pendiente. Revisa el saldo y el desglose.');
  }
  if (message === 'Cuenta bancaria no disponible.') {
    return new LoanPaymentError(operation, code, 'validation', 'La cuenta seleccionada ya no está disponible. Revisa el destino del pago.');
  }
  if ((!status && !error?.code) || code.startsWith('08') || (status && [408, 429, 500, 502, 503, 504].includes(status) && (!error?.code || code.startsWith('PGRST')))) {
    return new LoanPaymentError(operation, code, 'uncertain', 'Se interrumpió la comunicación. El resultado del cobro está pendiente de verificación.');
  }
  if (code.startsWith('22') || code.startsWith('23') || code === 'P0001') {
    return new LoanPaymentError(operation, code, 'validation', 'El servidor rechazó el cobro. Revisa la fecha, el importe y el estado del préstamo.');
  }
  return new LoanPaymentError(operation, code, 'service', 'El servicio de préstamos rechazó la solicitud. Usa la referencia para reportarla.');
}

export function reportLoanPaymentFailure(error: LoanPaymentError, reference: string) {
  // Correlation metadata only. Never send the amount, bank, note, or raw RPC body.
  console.warn('natillera.loan-payment', { operation: error.operation, code: error.code, reference });
  return `${error.message} Referencia ${reference}.`;
}
