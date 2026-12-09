# Conciliación del reparto de utilidades y reversos por fecha efectiva

Versión 12.2.4. PR #14. Migraciones incrementales 20261208170240 y 20261208235848.

## Regla aprobada el 8 de diciembre de 2026

La participación colectiva incluye la fecha efectiva de retiro y su parte del interés compensado en la propia liquidación de ese día. Termina al día siguiente. El 10 % de administración se reconoce con el interés original. Las cuentas finales pagadas conservan sus importes y referencias.

El congelamiento usa una base común de cobros ordinarios del día. La parte del 12 % EA que corresponde al retiro se calcula con la misma base y distribuye centavos por fracción pendiente. El reparto agrega el complemento de las compensaciones efectivas del día. La diferencia entre la parte cronológica y el congelado original más su cargo EA solo genera un complemento si la explican exactamente los asientos vinculados de ese día. El criterio conserva los derechos ya incluidos en una cuenta histórica y bloquea las diferencias sin evidencia.

## Conciliación del corte del 5 de diciembre de 2026

| Concepto | COP |
|---|---:|
| Fondo de socios del 90 % | 1.671.668,10 |
| Rendimiento del 12 % EA | 162.507,51 |
| Asignaciones de ocho socios activos | 1.242.850,89 |
| Derechos congelados originales de dos retirados | 264.584,55 |
| Complemento de la cuenta que compensó interés P013 | 1.725,15 |
| Diferencia sin conciliar | 0,00 |

El beneficiario del complemento conserva $131.167,16 congelados y recibe una obligación total de $132.892,31 en el reparto. El otro derecho congelado suma $133.417,39 y ya incluye la parte correspondiente en su cuenta original. El complemento nace al confirmar el reparto con su hash verificado. Queda separado en las partidas de utilidad por pagar y enlazado al socio, la cuenta de retiro y la compensación que lo originó. La asignación existente conserva el total a pagar. El pago descarga ambas partidas contra el banco o el efectivo seleccionado y el reverso anterior al pago compensa el asiento de reparto. Las operaciones originales y las liquidaciones pagadas quedan como evidencia.

Los reversos respetan su fecha efectiva. En el caso auditado, los cortes del 10 al 15 de octubre incluyen $47.565,90 hasta el reverso efectivo del 16. Un fondo, un destino o un derecho individual sin conciliación bloquean la confirmación.

## Pruebas y publicación

- RED con el esquema anterior. El escenario sintético reproduce los cuatro subtotales del 5 de diciembre y queda bloqueado por los $1.725,15. El caso histórico omite $47.565,90 antes del reverso en la base anterior al primer arreglo.
- GREEN. El caso exacto genera un único complemento sin entradas de caja, préstamos ni administración durante la confirmación. La regresión cubre dos retiros reales en orden inverso, diferencias sin evidencia, retenciones, redondeo, reintentos, doble clic, pagos concurrentes y reversos.
- El respaldo y su ensayo usan un destino aislado sin red. La publicación de la app exige el marcador de la última migración. La aceptación en producción se verifica mediante revisión del manifiesto y conciliación de la vista previa. Las pruebas de confirmación, pago y reverso se ejecutan en TEST.
