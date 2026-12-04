# Cuentas finales V12

Estado **READY_FOR_REVIEW**. Rama `codex/natillera-v12-intereses`. Fecha de referencia 3 de diciembre de 2026, America/Bogota.

## Caso reportado y criterio

El préstamo de referencia es fijo mensual, desembolsado el 18 de noviembre de 2026, con capital de $300.000, tasa de 5 %, primer vencimiento el 18 de diciembre, plazo de un mes e interés sin satisfacer. El ensayo sintético usó los $1.100.000 de aportes, $28.188,73 de rendimiento bancario y $20.000 de cuota informados.

| Corte 05/12/2026 | Cuenta final anterior | Cancelación de préstamo anterior | Cuenta final V12 |
| --- | ---: | ---: | ---: |
| Capital pendiente | $300.000 | $300.000 | $300.000 |
| Interés vencido | $0 | $0 | $0 |
| Interés para cancelar | $0 | $15.000 | $15.000 |
| Compensación o recaudo | $300.000 | $315.000 | $315.000 |
| Neto de la cuenta | $808.188,73 | | $793.188,73 |
| Transferencia redondeada según la regla existente | $808.189 | | $793.189 |

El contrato registrado fija un primer interés de $15.000. La política vigente `contract-fixed-policy` lo exige para extinguir el préstamo antes del vencimiento si sigue pendiente. En el cronograma sigue siendo una cuota futura al 5 de diciembre. Llegado el 18 de diciembre vence el mismo importe. Al 19 de diciembre se mantiene sin añadir otro mes ni mora. La evidencia de la política proviene de `loan_schedule_preview`, el importe congelado `prepayment_first_month_interest`, `quote_loan_prepayment` y las reglas vigentes. El adjunto no contiene contratos firmados ni modificaciones particulares.

El neto de $793.188,73 corresponde a la simulación con el rendimiento informado. Si el 5 de diciembre es el cierre oficial del ciclo, el orden vigente exige publicar el reparto Pibank aplicable y recalcular la cuenta.

## Matriz de riesgo y tratamiento

| Contrato | Evidencia y importe al cancelar | Riesgo y tratamiento |
| --- | --- | --- |
| `fixed_interest` · `MONTHLY_FIXED` | Primer interés contractual menos lo satisfecho. El vencimiento se muestra aparte. | Alto cuando el motor anterior omitía el primer interés o cuando hay más de un período vencido. Si el vencido pendiente supera el importe de cancelación, ambos flujos requieren conciliación. |
| `interest_only` · `MONTHLY_FIXED` | Misma política, con aplicaciones por cuota como evidencia adicional. | Alto cuando el primer interés está cubierto y quedan cuotas vencidas. Las cuotas futuras distintas del primer interés quedan fuera de la cotización. |
| `fixed_interest` · `EA` | Primer interés calculado y guardado en el cronograma al contratar. | Medio. Aplicar ACT/365F por días al cancelarlo cambiaría la regla de esta modalidad. |
| `interest_only` · `EA` | Primer interés contractual guardado, menos lo satisfecho. | Alto si la cobertura viene de marcas históricas o diverge del cronograma vencido. |
| `amortized` · `MONTHLY_FIXED` | Política de primer interés usada por la cotización anterior. La tasa positiva viene de contratos legacy. A tasa cero con evidencia coherente se compensa capital. | Alto si hay cuotas vencidas adicionales, coberturas legacy sin fecha o convenios de consolidación sin evidencia. Se bloquea el cierre cuando el vencido supera lo cotizado. |
| `amortized` · `EA` | ACT/365F desde el último período cubierto, sobre el capital por tramo, y descuento de interés aplicado al período abierto. | Alto si el histórico no permite verificar el período, hay intereses sin aplicación conciliada o el resultado difiere del vencido documentado. |
| `P013_FIRST_MONTH` | Acuerdo registrado y explícito. Interés del primer mes menos cobros, compensaciones y cobertura legacy. | Alto si se confunde el importe con la cuota administrativa o se cobra otra vez. El interés especial queda identificado por separado. |
| Cualquier modalidad con movimientos posteriores al corte | La simulación conserva el saldo efectivo al día e identifica la diferencia temporal. | Alto. El servidor bloquea la confirmación y el pago complementario mientras haya conflicto. |

La discrepancia entre vencido y primera cuota se trata como un conflicto de cobertura o de política. Su importe pendiente se muestra en la evidencia. Queda pendiente que el administrador aporte el contrato, modificaciones o comprobantes de los casos bloqueados antes de resolver el importe individual.

## Inventario y cuentas anteriores

El adjunto reporta nueve préstamos activos, ocho con identificadores que coinciden con DEV. DEV tiene nueve activos y dos cuentas pagadas. Su último contrato empieza el 8 de septiembre y no contiene el caso de referencia de noviembre. El noveno activo de DEV tampoco figura en el adjunto. Los importes de ciertas filas coincidentes difieren entre fuentes. Los valores de la tabla siguiente son señales de revisión de DEV al 5 de diciembre, sin asumir que representan producción.

| Grupo | Revisión de los activos de DEV |
| --- | --- |
| Interés fijo o solo interés | P011 y P004 tienen primer interés cubierto en el registro y $50.000 / $75.000 respectivamente en vencidos pendientes según aplicaciones. P011 es externo y se evalúa por cancelación de préstamo. |
| Amortizados legacy con interés | P012, P001, P002 y P003 tienen primer interés cubierto en el registro. Pendientes de cronograma por $106.353, $13.868, $3.450 y $11.972 respectivamente. Requieren conciliar extracto, aplicación del pago y condiciones de cancelación. |
| Tasa cero | P007, P008 y P009 no tienen pendiente de interés en este extracto. |
| Solo en el adjunto | El préstamo del caso reportado arroja una diferencia demostrable de $15.000 bajo la política vigente. |

En la cuenta con P005 y P013, pagada el 21 de octubre según DEV, se compensaron $1.049.506 de capital. P013 reconoció $25.000 de interés y el ledger registró $2.500 en administración y $22.500 en el fondo. P005 no tuvo interés compensado. DEV conserva $231.610 declarados en cuotas históricas de P005, con $75.000 de primer interés y ningún vencido pendiente según el registro local. El adjunto informa cero cobrado en P005. Las declaraciones legacy y los pagos fechados son fuentes distintas. Con la evidencia disponible queda abierta la verificación de comprobantes y de las condiciones de la consolidación.

La otra cuenta pagada al 21 de octubre en DEV no tiene préstamo desembolsado asociado al corte ni capital o interés compensados. En las dos cuentas los asientos de confirmación y pago suman cero, el pago coincide con la transferencia registrada y la confirmación no registra caja. El extracto detallado leído en DEV queda en `incoming/settlement-interest-v12/dev-read-only.csv`. Producción requiere repetir la conciliación de todas las cuentas y activos con el extracto actual.

También se conciliaron 38 reclasificaciones de interés legacy, seis recibos, cuatro reversos y las dos confirmaciones de cuenta. Las 50 operaciones respetan el reparto al centavo. Las reclasificaciones reconocen evidencia legacy en el ledger según su política y se distinguen de un cobro fechado.

## Implementación y contabilidad

- El contrato, la apertura, los pagos con fecha efectiva, sus aplicaciones a cuotas, los reversos y las compensaciones son las fuentes de la cotización. Interés legacy declarado, interés recaudado, compensación previa y cuotas vencidas conservan campos propios en el snapshot. Se usa saldo por tramo ante cambios de capital en EA. Un pago exclusivo de interés no inicia otro tramo de capital.
- Vista previa y prepago producen el mismo objeto de cotización por préstamo y su hash. La cuenta final agrega esas cotizaciones a su propio hash. En confirmación, el ciclo serializa cobros, modificaciones de acuerdo, desembolsos y reversos. Se verifica el hash y se usa el mismo snapshot para la obligación, partidas, aplicaciones y auditoría. El reintento exacto devuelve la obligación previa.
- Por cada préstamo se acredita cartera por el principal aplicado. Sobre el interés total efectivamente compensado se acredita administración por `round(interés × 0,10, 2)` y el remanente al fondo. Esta convención conserva el redondeo de la cuenta final y separa los cargos anuales o por retiro. El fondo entra al motor existente de reserva EA y utilidad.
- En el caso de referencia, el asiento de confirmación debita $1.100.000 de ahorro y $28.188,73 de gasto por rendimiento. Acredita $300.000 de cartera, $1.500 de administración sobre interés, $13.500 del fondo, $20.000 de descuentos por canal de política y $793.188,73 de obligación. La clasificación de la administración anual se registra en su operación separada. El desembolso de la cuenta ocurre en el paso de pago.
- El cronograma contractual se preserva y la proyección de cuotas liquidadas las marca como canceladas. La aplicación de compensación demuestra qué monto fue satisfecho. Anular el pago de la cuenta reabre la obligación de pago y mantiene los préstamos compensados cerrados. La anulación directa de la confirmación sigue protegida por las dependencias existentes.

## Verificación y despliegue

En TEST pasaron 780 aserciones SQL en 29 archivos, 171 pruebas unitarias, seis recorridos de navegador, los ensayos de concurrencia, la actualización V11 → V12 y la compilación. El ensayo de actualización dejó sus comprobaciones en `incoming/settlement-interest-v12/upgrade.json`.

1. Pruebas SQL en TEST con `node scripts/run-sql-tests-local.mjs`. La regresión V12 cubre antes, en y después del vencimiento, igualdad de cotizaciones, las seis combinaciones, pagos parciales, cobro anterior, reversos, bloqueo por vencidos, idempotencia y el asiento 10/90.
2. Concurrencia con `node scripts/test-settlement-loans-concurrency.mjs`. Comprueba duplicados, confirmación contra prepago y saldo de cartera después del cierre.
3. Navegador con `node scripts/start-local-safe.mjs --test`, `node scripts/seed-settlement-loans-test.mjs` y `node node_modules/@playwright/test/cli.js test --config playwright.settlement-loans.config.ts`. Incluye simulación futura, confirmación de dos deudas, pago, anulación del pago y consulta histórica en móvil.
4. Antes de aprobar un despliegue, ejecutar [la auditoría de solo lectura](../../scripts/audit-settlement-interest-v12.sql) en una copia productiva validada. Conciliar cada vencido positivo y las diferencias de cobertura de P005. Comparar los balances y aplicaciones del último corte y guardar el extracto fuera de Git.
5. Repetir sobre una copia validada el ensayo que pasó en TEST con `node scripts/test-settlement-interest-v12-upgrade.mjs`. Para reproducirlo localmente, preparar TEST y reconstruirlo hasta V11 con `node node_modules/supabase/dist/supabase.js db reset --local --workdir .supabase-test --version 20261130000200`. El ensayo compara huellas completas de diez tablas, incluida una cuenta histórica pagada, y verifica el reintento de su confirmación. Con respaldo recuperable y revisión de Juan, aplicar primero SQL y después frontend. Las cotizaciones pendientes deben recalcularse con el nuevo hash. Las claves confirmadas mantienen la ruta de reintento.
6. Verificar en destino con RPC de lectura el detalle de deuda, las cuentas anteriores y la consistencia del ledger. Si aparece una divergencia, pausar confirmaciones y corregir con una migración hacia adelante. Conservar toda operación emitida después del cambio para conciliación.
