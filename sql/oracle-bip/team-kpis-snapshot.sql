/* =====================================================================================
   KPIs de Estructura Organizacional - foto de TODOS los gerentes en una sola consulta

   Lo consume el scheduler de sapi-oracle (scheduler-team-kpis.xml), que guarda el resultado
   en Postgres (team_kpis_snapshot). La pantalla "Estructura" lee una fila por gerente, así
   que cuesta lo mismo para un gerente de 3 personas que para un director con 100 mil.

   Sin parámetros. Una fila por gerente (manager_id de PER_MANAGER_HRCHY_DN) con:
     TOTAL          personas distintas en todo su subárbol (manager_level >= 1), vigente hoy
     EN_VACACIONES  de esas, con vacaciones APROBADAS que cubren hoy
     PROXIMAS_7D    de esas, con vacaciones APROBADAS o PENDIENTES que inician entre mañana y
                    hoy+7, sin contar a quien ya está de vacaciones hoy
   ACTIVOS = TOTAL - EN_VACACIONES (lo calcula Mule).

   Reglas (mismas que el resto de reportes)
     - Jerarquía: PER_MANAGER_HRCHY_DN tipo LINE_MANAGER vigente hoy, asignación primaria tipo E
       vigente (igual que team-data-empleados.sql).
     - Vacaciones: ausencias ligadas a un plan de vacaciones (PLANES_VAC, igual que
       reporte_autoaprobacion.sql) y no retiradas / canceladas / rechazadas / guardadas.
     - Las ausencias solo se leen en la ventana end_date >= hoy y start_date <= hoy+7.

   Columnas (Mule las lee POR NOMBRE; NVL para que BIP no omita columnas en 0)
     MANAGER_ID · TOTAL · EN_VACACIONES · PROXIMAS_7D
   ===================================================================================== */
WITH PARAMS AS (
    SELECT TRUNC(SYSDATE) AS hoy, TRUNC(SYSDATE) + 7 AS hasta FROM DUAL
),
PLANES_VAC AS (
    SELECT /*+ MATERIALIZE */ DISTINCT plan_tl.absence_plan_id
    FROM anc_absence_plans_f_tl plan_tl
    CROSS JOIN PARAMS p
    WHERE plan_tl.language = USERENV('LANG')
      AND p.hoy BETWEEN plan_tl.effective_start_date AND plan_tl.effective_end_date
      AND (   UPPER(plan_tl.name) LIKE '%DIRECTIVO%'
           OR UPPER(plan_tl.name) LIKE '%PENDIENTE%'
           OR UPPER(plan_tl.name) LIKE '%ADICIONAL%'
           OR UPPER(plan_tl.name) LIKE '%DECISI%'
           OR UPPER(plan_tl.name) LIKE '%ANTIG%')
),
/* Ausencias de vacaciones que tocan la ventana [hoy, hoy+7]: conjunto pequeño */
AUSENCIAS AS (
    SELECT /*+ MATERIALIZE */
        abs.person_id,
        abs.start_date,
        abs.end_date,
        abs.approval_status_cd
    FROM anc_per_abs_entries abs
    CROSS JOIN PARAMS p
    WHERE abs.end_date   >= p.hoy
      AND abs.start_date <= p.hasta
      AND abs.approval_status_cd IN ('APPROVED', 'AWAITING')
      AND NVL(abs.absence_status_cd, 'X') NOT IN ('ORA_WITHDRAWN', 'WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
      AND EXISTS (
          SELECT 1
          FROM anc_per_abs_plan_entries plan_ent
          INNER JOIN PLANES_VAC pv ON pv.absence_plan_id = plan_ent.absence_plan_id
          WHERE plan_ent.per_absence_entry_id = abs.per_absence_entry_id
      )
),
VAC_HOY AS (
    SELECT /*+ MATERIALIZE */ DISTINCT a.person_id
    FROM AUSENCIAS a CROSS JOIN PARAMS p
    WHERE a.approval_status_cd = 'APPROVED'
      AND a.start_date <= p.hoy
      AND a.end_date   >= p.hoy
),
PROX_7D AS (
    SELECT /*+ MATERIALIZE */ DISTINCT a.person_id
    FROM AUSENCIAS a CROSS JOIN PARAMS p
    WHERE a.start_date > p.hoy
      AND a.start_date <= p.hasta
      AND NOT EXISTS (SELECT 1 FROM VAC_HOY vh WHERE vh.person_id = a.person_id)
),
/* Pares (gerente, persona) de todo el subárbol, solo asignaciones primarias vigentes */
SUBARBOL AS (
    SELECT DISTINCT h.manager_id, h.person_id
    FROM PER_MANAGER_HRCHY_DN h
    INNER JOIN PER_ALL_ASSIGNMENTS_M asg
        ON asg.assignment_id = h.assignment_id
       AND asg.person_id = h.person_id
       AND asg.primary_flag = 'Y'
       AND asg.assignment_type = 'E'
       AND asg.effective_latest_change = 'Y'
    CROSS JOIN PARAMS p
    WHERE h.manager_level >= 1
      AND h.manager_type = 'LINE_MANAGER'
      AND p.hoy BETWEEN h.effective_start_date AND h.effective_end_date
      AND p.hoy BETWEEN asg.effective_start_date AND asg.effective_end_date
)
SELECT
    s.manager_id                                                   AS MANAGER_ID,
    COUNT(*)                                                       AS TOTAL,
    NVL(SUM(CASE WHEN vh.person_id IS NOT NULL THEN 1 END), 0)     AS EN_VACACIONES,
    NVL(SUM(CASE WHEN p7.person_id IS NOT NULL THEN 1 END), 0)     AS PROXIMAS_7D
FROM SUBARBOL s
LEFT JOIN VAC_HOY vh ON vh.person_id = s.person_id
LEFT JOIN PROX_7D p7 ON p7.person_id = s.person_id
GROUP BY s.manager_id
