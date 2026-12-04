# Estado actual

Cuentas finales V12, `READY_FOR_REVIEW`. Cotización compartida de préstamos y compensación transaccional verificadas en TEST. La conciliación productiva requiere un extracto actualizado de contratos, cronogramas, recibos, reversos y cuentas finales. [Auditoría V12](qa/SETTLEMENT-INTEREST-V12.md).

Polla V11, `READY_FOR_REVIEW`. Presupuesto mensual reconciliado con el ledger, juegos y premios independientes y recibos mensuales de ahorro y Polla para ciclos desde 2027. La revisión de datos reales permanece pendiente. [Informe de impacto y conciliación](qa/POLLA-V11-IMPACTO.md).

Entrega: auditoría funcional y financiera, `READY_FOR_REVIEW`. Solo Juan puede aceptar y pasar a `DONE`.

Se conserva la arquitectura React/TypeScript/Supabase, ledger, RPC, migraciones históricas y módulos A+B+C+D/FIN existentes. Esta entrega corrige presentación del pendiente de cuotas, coherencia de modalidad de pago, notas persistentes y formato monetario reutilizable, e incorpora recorridos sintéticos y guardas de aislamiento.

La evidencia y resultados actuales se registran en [qa/INFORME-AUDITORIA.md](qa/INFORME-AUDITORIA.md). El inventario está en [qa/INVENTARIO-Y-COBERTURA.md](qa/INVENTARIO-Y-COBERTURA.md). La inspección estática no se considera validación funcional aprobada.

Producción y DEV operativo quedan fuera de las operaciones de auditoría. No hay publicación GitHub/Netlify, importación real, cierre integral, comprobantes privados ni aceptación operativa implícita.
