# Natillera V12.2 · Auditoría integral

## Origen y alcance

La comparación parte del commit publicado 16a8ebb892e3393a433235e2729b5880dc3a9c61, V12.1 y esquema 20261204000100. El manifiesto de Netlify y el auxiliar de migraciones de PostgreSQL coincidieron. El diagnóstico se ejecutó en transacciones de solo lectura y consultó la correlación de producción en los registros de PostgreSQL y en la pasarela RPC. Los datos detallados, las referencias de los socios y los respaldos están en incoming/v12-2, fuera de Git. Los casos de este directorio usan letras o fixtures sintéticos.

## Resultados por área

| Área | Verificación | Estado |
| --- | --- | --- |
| Ahorros y socios | Se cruzaron aportes, vigencia del ciclo, capital acreditado y aplicaciones de las cuentas pagadas. Los abonos históricos declarados conservan sus fechas y procedencia. | Verificado dentro del ledger |
| Préstamos y prepagos | Se compararon saldo contractual, auxiliar contable, cronograma y cobros aplicados para toda la cartera. Los cierres con compensaciones antiguas tienen un asiento sin dimensión de préstamo y un desglose de aplicación individual. | Verificado con atribución |
| Polla, premios y derechos | Se cruzaron los doce meses, actividades, juegos, derechos históricos, aportes individuales y colectivos, partidas, neto y comisión. La fecha asentada del sorteo requiere evidencia independiente cuando provino de una copia histórica o de un reconocimiento posterior. | Conciliación histórica pendiente en casos identificados |
| Pibank, efectivo y administración | Los asientos se cotejaron internamente por ubicación, contrapartida, interés recibido, entradas, retiros y comisiones. El administrador identificó Pibank para el desembolso y los recaudos consultados. La reclasificación propuesta explica el déficit de efectivo y el importe de ubicación desconocida. | Reclasificación histórica pendiente |
| Cuentas finales | La prueba verifica la permanencia del snapshot pagado y confirma el importe exacto de una nueva cuenta sintética, con el reparto pertinente previamente confirmado. La transferencia usa el redondeo vigente. | Verificado en TEST |
| Utilidades, 2026 y 2027 | Se comprobó el orden de confirmación de repartos y la separación del primer recibo del ciclo siguiente. El cierre integral del ciclo real requiere los saldos conciliados y una transición autorizada. | Preparación validada en TEST |
| Seguridad y recuperación | Se inventariaron funciones con privilegios efectivos y RLS. Las 26 firmas administrativas de la migración dejan de ser ejecutables por anon y conservan los accesos autenticados existentes con sus guardas de ámbito. El respaldo se restauró con PostgreSQL aislado. | Corrección verificada en TEST |

## Casos

- **A.** La cuenta final se reconstruye con los créditos efectivamente incluidos en el snapshot. El préstamo usa la misma cotización V12 de prepago. El monto agrupado era correcto. La vista ahora distingue los premios, el rendimiento ya acreditado al ahorro y el rendimiento reconocido al corte. También presenta las referencias de los aportes y créditos. En el cierre oficial, la vista previa y la confirmación exponen la misma regla de repartos. Los importes, el hash financiero y las liquidaciones previas se conservan.
- **B.** PostgreSQL registró el último pago después de la fecha máxima que admitía el selector de informes. El filtro de préstamos usó esa fecha histórica incluso en la vista operativa. Una consulta recién cargada podía mostrar la cuota ya satisfecha. El mensaje P0001 correspondía al estado pagado. La vista operativa usa el día civil del servidor; los cortes históricos conservan sus saldos. Un rechazo por estado muestra el motivo y solicita refrescar los datos de la aplicación.
- **C.** El reverso de un premio independiente, reconocido después de una cuenta final pagada y pendiente de entrega, fallaba por la existencia de cualquier liquidación. La transacción exige comprobar fecha y operación original, dependencias, estado, comisión y capital. Si el premio ya salió por banco, si figura en la liquidación o si la comisión está pendiente de conciliar, el bloqueo se mantiene y se identifica su referencia cuando existe.
- **D.** Se distinguen período, fecha de juego registrada, reconocimiento, ingreso al sistema, crédito y entrega. V11 copió la fecha del reconocimiento para juegos migrados cuando disponía de ella; la fecha almacenada puede servir para el período contable y no constata el día real del sorteo. Las correcciones de fecha y de aportes individuales requieren hechos identificados por operación.
- **Tesorería.** La confirmación anterior asignaba todo desembolso a efectivo y aceptaba un saldo insuficiente. La migración permite elegir una cuenta bancaria y comprueba el disponible de la ubicación antes de crear el asiento y activar el préstamo. El control también considera egresos posteriores que ya están registrados para evitar un déficit al contabilizar con fecha anterior. Las operaciones históricas siguen en el expediente de conciliación.

El estado de la publicación depende de la conciliación, incluso con pruebas aprobadas. El informe de saldos cuantificados está en el expediente local.
