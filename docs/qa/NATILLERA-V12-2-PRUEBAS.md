# Natillera V12.2 · Pruebas

## RED y GREEN

| Caso | RED | GREEN |
| --- | --- | --- |
| Préstamo pagado después de la fecha máxima del informe | LoansHistoricalCut muestra un préstamo abierto con una cuota falsamente operativa. | La vista más reciente lo clasifica pagado. Un corte histórico sigue reconstruyendo el estado de esa fecha. |
| Próximos cobros en Inicio | La versión 12.2.1 reconstruye la agenda al corte histórico mientras la rotula con la fecha actual. Un préstamo pagado después del corte todavía aparece por cobrar. | La versión 12.2.2 calcula la agenda con la fecha operativa usada por Préstamos y conserva el corte para las cifras históricas. La regresión verifica que desaparece el préstamo pagado y que sigue visible un préstamo realmente vencido. |
| Premio posterior e independiente | forensic_v122_test reproduce P0001 y ningún asiento inverso. | El premio se anula una vez, con caja cero y liquidación previa idéntica. Los casos con dependencia, entrega, comisión o fecha inválida se rechazan. |
| Premio con respuesta perdida | FinancialCorrections carece de botón para constatar el intento original. | La referencia original devuelve el resultado ya confirmado. Playwright corta la respuesta después del commit, hace doble clic y ensaya dos reversos concurrentes con claves distintas. |
| Desglose de créditos | SettlementDetails presenta una sola línea combinada. | El crédito de premio, el crédito bancario y el rendimiento al corte se leen por separado. Las referencias de origen se pueden consultar. |
| Orden de cierre | La vista previa no devuelve el requisito aunque la confirmación falle. | Ambos comparten el mismo código de política. La prueba confirma y paga el neto exacto después del reparto sintético. |
| Permisos | El catálogo concede EXECUTE de pago a anon. | SQL verifica la revocación y los controles para una identidad externa, y conserva el camino válido del administrador. |
| Desembolso y liquidez | La RPC antigua aceptó un borrador por encima de la caja disponible y lo activó. | La RPC rechaza esa salida y la que causaría un déficit retroactivo en banco. Un desembolso con fondos activa el préstamo, conserva la cuenta de origen y reusa la operación al reintentar. |

## Suites

- TEST usa exclusivamente PostgreSQL 55422, API 55421 y navegador 5198. La suite SQL pasa 31 archivos y 863 aserciones. Incluye cierres, intereses 10/90, RLS, reversos, fondeo, cálculo de premio y cierre de cuentas con tres créditos.
- La prueba de transición cierra un ciclo exclusivamente sintético, verifica el rechazo de nuevas mutaciones sobre él e inicia un ciclo independiente. El primer recibo de 2027 se divide entre dos obligaciones con una sola entrada de caja.
- El E2E de préstamos, desembolso bancario y reversos comprueba la cuenta elegida y el débito único en el ledger. La colección completa se ejecuta en escritorio y móvil en CI del PR.
- La primera corrida completa sacó a la luz dependencias de la fecha del servidor en la prueba de faltantes, las simulaciones previas al cierre y la consulta de socios retirados. Los recorridos fijan el corte de su escenario. Las pruebas de presentación que necesitan un día anterior al cierre fijan el reloj del navegador y la respuesta de la fecha civil. Las cotizaciones, confirmaciones y comprobaciones de asientos siguen consultando TEST.
- La restauración aislada reproduce el esquema base, aplica la migración incremental como el rol de despliegue y compara las huellas de diez tablas. Las consultas de prueba verifican la cotización con los datos restaurados sin confirmar ninguna operación real.
