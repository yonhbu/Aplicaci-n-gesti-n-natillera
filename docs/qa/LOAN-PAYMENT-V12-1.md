# V12.1. Registro de la última cuota importada

## Hallazgo reproducido

El formulario tomaba el desglose del cronograma original, mientras que la ficha mostraba el capital pendiente. En TEST una compra amortizada con capital original de $1.300.000 y diez cuotas de $160.000 envió capital de $153.898 e interés de $6.102 al RPC localizado con nota. La función qa009_record_loan_payment_base rechazó el importe con SQLSTATE P0001 y mensaje «El capital cobrado supera el saldo pendiente». La transacción produjo cero cobros, operaciones y asientos. La validación se creó en 20261010000100_import_legacy_2026_operational.sql. V12 cambió la cancelación anticipada y las cuentas finales. El rechazo del pago regular ya existía.

El cronograma importado suma $1.300.001 de capital en las diez filas. La fuente original fijó diez cargos de $160.000 y exportó cada fila con capital e interés redondeados a pesos. En el caso reproducido, las marcas iniciales respaldan $855.692 de capital y $264.308 de interés. Los dos cobros posteriores vigentes respaldan $290.411 de capital y $29.589 de interés. Los nueve cargos reconocidos suman $1.440.000 y dejan $153.897 en cartera. El total contractual es $1.600.000 y el interés pendiente a completar es $6.103. Esta diferencia de desglose proviene del total pactado y de los pagos efectivamente aplicados.

## Reglas y comprobaciones

| Condición | Validación |
| --- | --- |
| Amortizado mensual importado, última cuota y diferencia en cartera | Comprueba importe fijo de la fuente, número y monto de las cuotas, marcas históricas, pagos aplicados, fecha y saldo en ledger. El cierre usa el capital real y el interés contractual restante. |
| Amortizado importado con tasa cero | Verifica que la cuota original redondeó el capital dividido por el plazo y que cada interés histórico es cero. El total del contrato es el principal y la última cuota cubre el saldo real. |
| Evidencia incompleta, posteriores al corte o compensación vigente | La cotización identifica el conflicto y el cierre regular se bloquea. |
| Amortizados EA, interés fijo, solo interés y acuerdos especiales | Conservan sus reglas de aplicación anteriores. |
| Prepago, reversos y cuentas finales | El prepago conserva su cotización V12. Los reversos retiran el efecto de la aplicación cerrada y preservan el recibo original. |
| Pago parcial | Los importes pueden aplicarse a los componentes pendientes sin cerrar la obligación. El saldo de la cuota descuenta lo ya aplicado. |
| Reintento | Primero busca la referencia original bajo el bloqueo del ciclo. Si ya se registró, devuelve el estado. Si aún está ausente y se reintenta, conserva la misma clave y contenido. |

Los cálculos del cierre se hacen en PostgreSQL con NUMERIC y se exponen como texto decimal. Las cuotas originales mantienen su precisión de importación. La comisión usa el redondeo aprobado de dos decimales aplicado al 10 % del interés. Con $6.103,00 de interés se reconocen $610,30 para administración y $5.492,70 al fondo.

El comprobante conserva la aplicación y su evidencia en la cuota original. La escritura atómica mantiene el control del ciclo y del préstamo, el destino y la anotación. Si se registran los mismos importes otra vez con la misma referencia, se recupera el recibo existente. El historial de intentos previo a esta versión puede carecer de una referencia común entre el navegador y el servidor.

## Verificación de publicación

1. Ejecutar pruebas unitarias, SQL y E2E en TEST. La prueba de navegador simula una respuesta perdida después del commit, verifica la referencia y comprueba un solo asiento de recaudo.
2. Auditar de solo lectura la cartera activa, cobros revertidos, constancia del importe fijo, aplicaciones sin conciliar y balance de las operaciones.
3. Restaurar un respaldo previo en una instancia aislada, cotejar huellas financieras y verificar la cotización de los préstamos activos después de ensayar la migración. Proteger el respaldo fuera de Git.
4. Verificar CI del PR y revisar el dry run de Supabase antes de aplicar únicamente la migración contigua. Netlify espera el marcador de esquema antes de publicar.
5. Comprobar la versión y el commit desde el manifiesto público, y cotejar las huellas y cotizaciones con consultas de solo lectura.
