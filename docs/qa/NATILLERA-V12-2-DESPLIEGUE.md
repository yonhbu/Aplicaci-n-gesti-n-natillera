# Natillera V12.2 · Despliegue

**El despliegue está bloqueado por la conciliación de ubicaciones de liquidez y por las incidencias históricas que requieren evidencia.** La rama y su PR sirven para revisar la corrección y repetir las pruebas.

## Verificaciones completadas

- Se identificó el commit publicado de V12.1, el proyecto vinculado, el manifiesto y la migración base que realmente está instalada.
- Se descifró y restauró un respaldo lógico en PostgreSQL aislado con los esquemas de negocio, la identidad y los metadatos imprescindibles del esquema. El ensayo de la migración 20261207000100, incluido el nuevo desembolso, conservó las huellas de las diez tablas financieras comparadas. El respaldo y la prueba de recuperación quedan fuera de Git.
- Los cambios de SQL son incrementales. El marcador de esquema exige 20261207000100 para publicar V12.2. Las operaciones de regularización están fuera de la migración.
- La versión visible de esta entrega es 12.2.1. Se muestra al ingresar y en la cabecera. CI exige incrementar app-version.json cuando un cambio afecta la aplicación o sus migraciones. El manifiesto de Netlify verifica el número junto con el SHA y el esquema.
- La compilación de previews se detiene si el entorno apunta al proyecto Supabase productivo. Los recorridos que escriben permanecen en TEST.

## Orden de publicación autorizado cuando se resuelva el bloqueo

1. Aprobar la conciliación documentada de tesorería, los incidentes de derechos y cualquier regularización de datos históricos.
2. Verificar el CI del SHA exacto del PR y conciliar la vigencia del respaldo y de las huellas con el estado productivo del día.
3. Revisar que el dry run vinculado al proyecto productivo contenga exclusivamente la migración incremental aprobada.
4. Integrar el PR bajo las reglas de rama y aplicar la migración. El build de Netlify consulta el marcador de esquema antes de publicar el frontend.
5. Comprobar HTTP, SHA y hash del JS publicado, versión, lectura de préstamos y vista previa de cuenta final. Cotejar las tablas y los asientos sin registrar cobros, premios ni cuentas reales.
6. Si aparece una discrepancia, preservar la evidencia y usar el plan de restauración aprobado. El respaldo se ensaya en destino aislado antes de considerar cualquier recuperación de producción.
