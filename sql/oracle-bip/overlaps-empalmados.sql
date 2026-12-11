-- ============================================================
-- Query 2: Empalmes de UNA persona contra el equipo de su gerente
-- Params: :p_person_id, :p_manager_id
--
-- OPTIMIZACIÓN (PARTE 14):
--  - Se quita UPPER(approval_status_cd): en Fusion el código ya viene en
--    MAYÚSCULAS (AWAITING/APPROVED/...), por lo que UPPER() solo agrega
--    una función por fila y estorba al optimizador.
--  - NOTA: en Oracle Fusion SaaS NO se pueden crear índices nuevos sobre las
--    tablas semilla.
--
-- OPTIMIZACIÓN (Fase 2, rendimiento):
--  - Antes, el cruce a1 <-> a2 era solo por rango de fechas (sin igualdad): Oracle podía
--    recorrer TODO ANC_PER_ABS_ENTRIES por fechas y filtrar al equipo al final.
--    Ahora se parte del EQUIPO del gerente (pocas personas) y las ausencias a2 se leen
--    por person_id (indexado); el rango de fechas solo filtra lo ya leído.
--  - El periodo de servicio se une por period_of_service_id de la asignación (llave):
--    antes, por person_id + primary_flag, un recontratado salía una vez por periodo y el
--    DISTINCT lo ocultaba. Ahora sale el número de empleado de su periodo vigente.
-- ============================================================
WITH a1 AS (
    -- Solicitudes pendientes de la persona (person_id indexado)
    SELECT /*+ MATERIALIZE */
        PER_ABSENCE_ENTRY_ID,
        ABSENCE_TYPE_ID,
        START_DATE,
        END_DATE,
        START_TIME,
        END_TIME
    FROM anc_per_abs_entries
    WHERE person_id = :p_person_id
      AND approval_status_cd = 'AWAITING'   -- sin UPPER (ya viene en mayúsculas)
),
equipo AS (
    -- Colaboradores vigentes del gerente (sin la persona)
    SELECT /*+ MATERIALIZE */ DISTINCT
        asg2.person_id,
        asg2.period_of_service_id
    FROM PER_ASSIGNMENT_SUPERVISORS_F sup2
    INNER JOIN PER_ALL_ASSIGNMENTS_M asg2
        ON  asg2.assignment_id           = sup2.assignment_id
        AND asg2.primary_flag            = 'Y'
        AND asg2.assignment_type         = 'E'
        AND asg2.effective_latest_change = 'Y'
        AND TRUNC(SYSDATE) BETWEEN asg2.effective_start_date AND asg2.effective_end_date
    WHERE sup2.manager_id   = :p_manager_id      -- indexado
      AND sup2.manager_type = 'LINE_MANAGER'
      AND TRUNC(SYSDATE) BETWEEN sup2.effective_start_date AND sup2.effective_end_date
      AND asg2.person_id   <> :p_person_id
)
SELECT /*+ LEADING(e a2 a1) USE_NL(a2) */ DISTINCT
    a1.PER_ABSENCE_ENTRY_ID  AS IDU_FOLIO,
    a1.ABSENCE_TYPE_ID       AS ID_ABSENCE,
    a1.START_DATE            AS START_DATE,
    a1.END_DATE              AS END_DATE,
    a1.START_TIME            AS START_TIME,
    a1.END_TIME              AS END_TIME,
    a2.person_id             AS PERSON_ID_MARCA,
    ppnf.display_name        AS NOM_EMPMARCA,
    pos.worker_number        AS NUM_EMPMARCA,
    a2.PER_ABSENCE_ENTRY_ID  AS IDU_FOLIO_MARCA,
    a2.approval_status_cd    AS STATUS_MARCA
FROM equipo e
INNER JOIN anc_per_abs_entries a2
    ON  a2.person_id = e.person_id               -- indexado
    -- Regla de negocio: empalma con vacaciones AUTORIZADAS o PENDIENTES del equipo.
    -- Retiradas, canceladas, rechazadas o guardadas no cuentan (mismo criterio que team-data).
    AND a2.approval_status_cd IN ('AWAITING', 'APPROVED')
    AND a2.absence_status_cd NOT IN ('WITHDRAWN', 'ORA_WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
INNER JOIN a1
    ON  a2.start_date <= a1.END_DATE
    AND a2.end_date   >= a1.START_DATE
INNER JOIN per_person_names_f ppnf
    ON  ppnf.person_id = a2.person_id
    AND ppnf.name_type = 'GLOBAL'
    AND TRUNC(SYSDATE) BETWEEN ppnf.effective_start_date AND ppnf.effective_end_date
LEFT JOIN PER_PERIODS_OF_SERVICE pos
    ON  pos.period_of_service_id = e.period_of_service_id
    AND pos.worker_number IS NOT NULL
