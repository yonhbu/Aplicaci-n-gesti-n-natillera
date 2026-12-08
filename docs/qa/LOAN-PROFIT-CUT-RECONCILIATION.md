# Conciliación del reparto de utilidades y reversos por fecha efectiva

Versión de revisión 12.2.4. Estado **READY_FOR_REVIEW**. Migración incremental 20261208170240.

## Evidencia y alcance

El reparto vigente distribuye 10 % a administración. Del 90 % se cubre el rendimiento de quienes solo ahorran al 12 % EA y se distribuye el resto entre los socios elegibles según cada reconocimiento. Las cuentas pagadas conservan el derecho congelado. Las reglas confirmadas en FIN-05 y FIN-06 no definen la participación de quien se retira sobre el interés compensado por liquidaciones con su misma fecha de corte.

En la auditoría de solo lectura del ciclo 2026, al 5 de diciembre el fondo de $1.671.668,10 financiaba $162.507,51 de rendimiento EA, $1.242.850,89 de asignaciones activas y $264.584,55 de derechos congelados. Quedaban $1.725,15. El motor cronológico incluía al retirado en la compensación de su propio préstamo por tener el mismo corte. El cálculo congelaba la cuenta antes de publicar el asiento de la compensación, mientras que otra cuenta del mismo día podía incluirlo. La sustitución posterior por el importe congelado dejaba la diferencia sin beneficiario ni motivo de retención. La función de confirmación aceptaba esa vista previa.

El motor también excluía el interés original desde que existía un reverso, sin comparar la fecha efectiva del reverso con el corte. Entre el 10 y el 15 de octubre excluía $47.565,90 del fondo antes del reverso del 16 de octubre.

## Corrección y límites de la política

- El derecho congelado usa las mismas fuentes para todos los retiros del día. Incluye los cobros ordinarios efectivos hasta el corte y deja fuera de esa base el interés originado en las liquidaciones de ese día. Las compensaciones siguen reconocidas en el libro y en el cálculo cronológico de cierre. Excluirlas de la base congelada común evita que su asignación dependa del orden de publicación. Esta medida deja abierta la decisión económica sobre esas participaciones.
- La porción de EA que corresponde al retiro usa las liquidaciones de días anteriores. El cálculo fija la misma base de prorrata para todos los retiros del día. Reparte los centavos indivisibles según mayor fracción pendiente, con desempate por nombre e identificador.
- Los reversos afectan el reparto desde su propia fecha efectiva. Se conserva el cálculo de los derechos congelados ya guardados. Las diferencias individuales se muestran aunque se compensen aritméticamente entre sí.
- La vista previa devuelve un diagnóstico bloqueado si el fondo del cálculo difiere del libro o si el libro más cualquier cobertura del administrador difiere de la suma de EA, asignaciones y retenciones autorizadas. La única retención inferida es la existente en FIN-05, por ausencia de beneficiarios elegibles en el momento del reconocimiento. El residual de $1.725,15 queda en el fondo, expuesto como diferencia sin justificar y sin permiso para confirmar.
- La confirmación toma el bloqueo del ciclo, recalcula, exige el hash y verifica las mismas diferencias antes de escribir. Un reintento válido devuelve la distribución previamente registrada. El asiento conserva el hash y referencia de la regla y el motivo de cualquier retención autorizada.

### Regularización propuesta con aprobación expresa

1. Conciliar el asiento de compensación, las dos fechas de corte, los derechos congelados, el historial de reversos y la regla aplicable al interés compensado en el mismo día. Registrar la decisión de Juan, la fecha de vigencia, los beneficiarios y el importe exacto. Si la evidencia establece una retención, documentar también el motivo y su destino.
2. Simular el asiento complementario o la regularización del reparto con una referencia única a la compensación y a la cuenta final. Si se acredita una obligación adicional, conciliar el débito al fondo con el crédito a utilidad por pagar y vincular la obligación al beneficiario aprobado. Incorporar este ajuste autorizado una sola vez al cálculo de los destinos del fondo. Aplicar cualquier política nueva con una implementación revisada y pruebas de reverso e idempotencia.
3. Verificar saldo, beneficiarios, cobertura EA y retenciones antes de confirmar. Un eventual pago liquida la obligación contra la ubicación real de caja. Las liquidaciones pagadas y el asiento original quedan como evidencia histórica.

## Pruebas de revisión

- **RED sobre la base anterior**. El escenario sintético reprodujo $1.671.668,10 de fondo, $162.507,51 de EA y $1.725,15 sin asignar. La confirmación anterior aceptó la diferencia. Con un reverso efectivo el 16, el motor omitió $47.565,90 en los seis cortes del 10 al 15. Las dos permutaciones de publicación cambiaron la cotización del segundo retiro.
- **GREEN en TEST**. La prueba SQL comprueba la reproducción de los importes, las diferencias individuales y netas, las fechas históricas, las dos permutaciones, la igualdad de los registros pagados y la imposibilidad de confirmar un descuadre. También cubre centavos, retención justificada, un hash nulo y un reintento con la misma clave. La prueba de concurrencia usa dos conexiones reales y verifica que la obligación quede registrada una sola vez. La prueba de navegador usa TEST y comprueba el importe visible y el botón bloqueado.
- **Resultados locales**. 32 archivos SQL y 895 aserciones aprobados, 180 pruebas unitarias, confirmaciones concurrentes y dos recorridos del bloqueo (escritorio y móvil). Las dos permutaciones usan la confirmación real de cuentas finales con intereses P013 compensados en TEST.
- Comandos de verificación. `npm run test:infra:reset`, `npm run test:rls`, `node scripts/test-loan-profit-concurrency.mjs`, `node scripts/test-settlement-loans-concurrency.mjs`, `npm run test`, `npm run build`, `npm run test:e2e`.

## Secuencia de publicación para una revisión posterior

La entrega corresponde a una rama de revisión. Aplicar la migración antes de publicar la versión 12.2.4 en un despliegue posterior autorizado. Comprobar que las cuentas pagadas conservan sus huellas, que la vista previa de 2026 muestra la diferencia y que la comprobación histórica coincide con el auxiliar. La decisión sobre el derecho económico del retiro requiere un registro separado.
