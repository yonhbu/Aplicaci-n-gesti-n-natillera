# Polla V11 — Informe de impacto y conciliación

Estado `READY_FOR_REVIEW`. Alcance de verificación en Supabase TEST `55421/55422` con datos sintéticos.

## Diseño y cambios de datos

| Entidad | Función en V11 |
| --- | --- |
| `polla_activities` | Conserva los identificadores y fuentes históricas. `cycle_id`, `period_year` y `period_month` ubican cada fuente en el presupuesto mensual. |
| `polla_contributions` | Conserva los recaudos identificados y colectivos. Desde 2027, la asignación de Polla comparte `operation_id` con el recibo mensual. |
| `polla_historical_rights` | Conserva atribuciones V10, evidencia, fecha efectiva, actor, hash y protección del recaudo original. La atribución sigue sin generar dinero. |
| `polla_participants` | Conserva la relación histórica y permite identificar al socio que completó su cuota. La RPC verifica el importe y la fecha contra las fuentes del derecho. |
| `polla_games` y `polla_prizes` | Cada premio existente recibe un juego con vínculo determinista. Se conserva la fecha conocida, el tipo disponible, el premio, el ganador, la acreditación y los reversos. La fecha sin evidencia queda vacía. Un índice parcial permite un solo premio vigente por juego. |
| `financial_operations` y `ledger_entries` | La asignación debita el bruto de `polla_pool`. La acreditación mueve el neto de `prizes_payable` a `savings_liability`. El reverso usa contrapartidas y conserva el registro del juego. |

Las migraciones `20261130000100` y `20261130000200` agregan vínculos y funciones. Su instalación crea una fila de juego por premio existente. Las contribuciones, partidas, operaciones y valores históricos se conservan. El saldo se deriva del ledger y se coteja con los aportes `posted` menos los premios brutos vigentes. El corte contable usa la fecha efectiva de la operación y el presupuesto usa el mes al que pertenece la actividad.

La RPC adquiere un bloqueo de ciclo antes de leer el saldo y mantiene el bloqueo hasta confirmar juego, premio y crédito. Las contribuciones, confirmaciones de derechos históricos, reversos y liquidaciones relevantes comparten ese orden. Dos confirmaciones de meses distintos del mismo ciclo pueden esperar entre sí porque ambas comprueban la bolsa global. Cualquier premio debe caber en el saldo mensual y global desde la fecha efectiva seleccionada, incluidos cortes posteriores ya registrados. Para proteger dependencias se exige revertir los premios vigentes del mes antes de revertir sus aportes. Las liquidaciones, entregas y comisiones utilizadas mantienen sus controles previos.

Para ganar se requieren $10.000 de aportes contabilizados o derechos V10 respaldados para el mes y a la fecha real del juego. Un retiro posterior conserva el derecho. Con liquidación vigente, el premio queda para entrega separada. Las fuentes de meses distintos se mantienen separadas. Un saldo sin período se identifica en la conciliación y queda fuera de la capacidad de gasto de cada mes.

## Pago mensual desde 2027

La previsualización aplica las cuotas y la participación vigentes del socio al mes elegido. El modo automático cubre primero el ahorro pendiente y luego Polla. Los modos solo ahorro y solo Polla admiten pagos separados. El excedente bloquea la confirmación hasta que se ajuste la distribución. Cada recibo aplica a un mes, aunque pueda recibirse anticipadamente dentro de las fechas habilitadas del ciclo. Un socio retirado o liquidado conserva sus derechos adquiridos y no puede registrar pagos nuevos.

La RPC vuelve a calcular la distribución bajo bloqueo y comprueba los importes previsualizados. Un recibo por $160.000 genera una fila de caja de $160.000 y dos partidas de asignación de $150.000 y $10.000. Ahorro y Polla conservan sus filas operativas para consultas y liquidaciones con el mismo identificador de operación. Se reutiliza la clave ante respuesta incierta. Un reverso invierte ambas asignaciones y valida sus dependencias. Los aportes históricos de 2026 conservan su ruta administrativa.

## Matriz contra el ledger

La matriz usa exclusivamente datos sintéticos de TEST. Incluye $570.000 sin vínculo de período para verificar que la bolsa global pueda cuadrar sin atribuir dinero a un mes sin evidencia.

| Mes | Juegos en el escenario | Recaudo TEST | Bruto vigente TEST | Disponible por ledger TEST | Diferencia TEST |
| --- | --- | ---: | ---: | ---: | ---: |
| Enero | Dos premios de $50.000 y $40.000 | $100.000 | $90.000 | $10.000 | $0 |
| Marzo | Dos premios de $50.000 | $100.000 | $100.000 | $0 | $0 |
| Junio | Un premio de $50.000 | $100.000 | $50.000 | $50.000 | $0 |
| Total asignado | | $300.000 | $240.000 | $60.000 | $0 |
| Sin período | | | | $570.000 | |
| Bolsa global | | | | $630.000 | |

El segundo juego sintético de junio aplica $50.000 brutos, $5.000 de comisión y $45.000 netos. El saldo de junio queda en $0. El tercer premio se rechaza en la RPC. Al revertir el segundo, el saldo retorna a $50.000 y el juego queda consultable.

## Puerta de revisión para datos reales

En una copia restaurada del origen, conservar una exportación financiera antes de migrar, aplicar las dos migraciones y comparar premios, derechos, aportes, operaciones y ledger. Usar `polla_monthly_reconciliation` para obtener totales por mes y desglosar lo asignado, lo vinculado a otro año y lo que carece de vínculo. Usar `polla_reconciliation_matrix` para seguir el detalle V10 por fuente de 2026. Comparar enero, marzo y junio con sus identificadores, acreditar el origen de cualquier diferencia y confirmar que el total del ledger coincida antes y después de la migración. El despliegue del frontend requiere las migraciones y RPC V11 en el destino aprobado.

El inventario del respaldo `natillera-manager.workspace.v3` pasa a 46 colecciones. El restaurador conserva la comprobación estricta de versión. Un respaldo V10 se restaura primero en un destino V10 vacío y luego se migra. Cada discrepancia real y la decisión de aplicar a producción siguen pendientes de revisión de Juan.

En TEST, el ensayo de actualización comparó nueve colecciones con datos V10 ya registrados. Los cinco premios históricos, las diez atribuciones de junio, sus fuentes y el ledger coincidieron antes y después. La restauración de una exportación V11 con recibo combinado comparó 46 colecciones y devolvió cero diferencias y cero operaciones desbalanceadas.

## Reproducción en TEST

La verificación ejecutada aprobó 724 aserciones SQL y RLS en 28 archivos, 171 pruebas unitarias y 14 recorridos seleccionados entre escritorio y móvil. También pasó la compilación, la regresión V10 de derechos y matriz y el ensayo de actualización y restauración. Los recorridos de navegador cubrieron junio, el recibo de 2027, concurrencia, reintento tras pérdida de respuesta, reversos y cortes históricos.

```powershell
npm run test:rls
node scripts/test-polla-history.mjs
node scripts/test-polla-history-matrix.mjs
node node_modules/@playwright/test/cli.js test --config playwright.polla-audit.config.ts
```

Para comprobar la actualización con datos ya registrados, preparar una instancia descartable en V10 con `node node_modules/supabase/dist/supabase.js db reset --local --version 20261127000100 --workdir .supabase-test`. Ejecutar `node scripts/test-polla-v11-upgrade.mjs`. El ensayo exige el esquema V10 y verifica TEST antes de escribir. Crea un conjunto sintético que incluye enero, marzo, junio y los derechos V10, compara las filas tras migrar y restaura las 46 colecciones en una transacción de TEST que termina con `ROLLBACK`.
