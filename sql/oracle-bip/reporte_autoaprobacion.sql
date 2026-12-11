/* =====================================================================================
   Autoaprobación de vacaciones (RF7 / RF8) - solicitudes PENDIENTES cuyo primer día ya llegó

   Lo consume el scheduler de sapi-oracle (scheduler-autoapproval.xml). Una fila por
   solicitud, con el jefe de línea directo vigente que debe aprobarla.

   Parámetros (BI Publisher; declarar las fechas como tipo Date)
     :p_start_date   inicio mínimo de la solicitud (fecha de arranque / ventana de días atrás)
     :p_end_date     inicio máximo de la solicitud (hoy, America/Mexico_City)
     :p_limit        tope de filas (opcional, default 500, máximo 5000)

   Reglas
     - approval_status_cd = 'AWAITING' (pendiente de aprobación del jefe).
     - absence_status_cd no retirada / cancelada / rechazada / guardada (mismo filtro que
       team-data-empleados.sql y reporte_vacaciones_18_columnas.sql).
     - Solo ausencias ligadas a un plan de vacaciones (Decisión/Antigüedad, Directivo,
       Adicionales, Pendientes del año pasado), misma clasificación que el reporte de 18 columnas.
     - start_date entre :p_start_date y :p_end_date.
     - Jefe: PER_MANAGER_HRCHY_DN nivel 1, tipo LINE_MANAGER, vigente hoy, de la asignación
       primaria del colaborador. Si no tiene jefe, MANAGER_PERSON_ID sale vacío (Mule lo
       registra como "sin jefe" y no la aprueba).

   Columnas (Mule las lee POR NOMBRE: no cambiar los alias; BIP omite del XML las columnas NULL)
     0 ABSENCE_ID · 1 PERSON_ID · 2 PERSON_NUMBER · 3 NOMBRE · 4 START_DATE · 5 END_DATE
     6 MANAGER_PERSON_ID · 7 MANAGER_NAME · 8 ASSIGNMENT_ID
   ===================================================================================== */
WITH PARAMS AS (
    SELECT
        TRUNC(SYSDATE)                                              AS hoy,
        NVL(:p_end_date, TRUNC(SYSDATE))                            AS hasta,
        NVL(:p_start_date, NVL(:p_end_date, TRUNC(SYSDATE)))        AS desde,
        LEAST(GREATEST(NVL(TO_NUMBER(:p_limit), 500), 1), 5000)     AS lim
    FROM DUAL
),
PLANES_VAC AS (
    SELECT /*+ MATERIALIZE */ DISTINCT plan_tl.absence_plan_id
    FROM anc_absence_plans_f_tl plan_tl
    CROSS JOIN PARAMS p
    WHERE plan_tl.language = USERENV('LANG')
      AND p.hasta BETWEEN plan_tl.effective_start_date AND plan_tl.effective_end_date
      AND (   UPPER(plan_tl.name) LIKE '%DIRECTIVO%'
           OR UPPER(plan_tl.name) LIKE '%PENDIENTE%'
           OR UPPER(plan_tl.name) LIKE '%ADICIONAL%'
           OR UPPER(plan_tl.name) LIKE '%DECISI%'
           OR UPPER(plan_tl.name) LIKE '%ANTIG%')
),
PENDIENTES AS (
    SELECT
        abs.per_absence_entry_id,
        abs.person_id,
        abs.start_date,
        abs.end_date
    FROM anc_per_abs_entries abs
    CROSS JOIN PARAMS p
    WHERE abs.approval_status_cd = 'AWAITING'
      AND NVL(abs.absence_status_cd, 'X') NOT IN ('ORA_WITHDRAWN', 'WITHDRAWN', 'CANCELED', 'DENIED', 'SAVED')
      AND abs.start_date BETWEEN p.desde AND p.hasta
      AND EXISTS (
          SELECT 1
          FROM anc_per_abs_plan_entries plan_ent
          INNER JOIN PLANES_VAC pv
              ON pv.absence_plan_id = plan_ent.absence_plan_id
          WHERE plan_ent.per_absence_entry_id = abs.per_absence_entry_id
      )
),
FILAS AS (
    SELECT
        pe.per_absence_entry_id                         AS absence_id,
        pe.person_id                                    AS person_id,
        papf.person_number                              AS person_number,
        ppnf.display_name                               AS nombre,
        TO_CHAR(pe.start_date, 'YYYY-MM-DD')            AS start_date,
        TO_CHAR(pe.end_date, 'YYYY-MM-DD')              AS end_date,
        mgr.manager_id                                  AS manager_person_id,
        mgr_name.display_name                           AS manager_name,
        asg.assignment_id                               AS assignment_id,
        ROW_NUMBER() OVER (PARTITION BY pe.per_absence_entry_id ORDER BY mgr.manager_id) AS rn,
        pe.start_date                                   AS orden_inicio
    FROM PENDIENTES pe
    CROSS JOIN PARAMS p
    INNER JOIN per_all_people_f papf
        ON papf.person_id = pe.person_id
       AND p.hoy BETWEEN papf.effective_start_date AND papf.effective_end_date
    INNER JOIN per_person_names_f ppnf
        ON ppnf.person_id = pe.person_id
       AND ppnf.name_type = 'GLOBAL'
       AND p.hoy BETWEEN ppnf.effective_start_date AND ppnf.effective_end_date
    LEFT JOIN per_all_assignments_m asg
        ON asg.person_id = pe.person_id
       AND asg.primary_flag = 'Y'
       AND asg.assignment_type = 'E'
       AND asg.effective_latest_change = 'Y'
       AND p.hoy BETWEEN asg.effective_start_date AND asg.effective_end_date
    LEFT JOIN per_manager_hrchy_dn mgr
        ON mgr.person_id = pe.person_id
       AND mgr.assignment_id = asg.assignment_id
       AND mgr.manager_level = 1
       AND mgr.manager_type = 'LINE_MANAGER'
       AND p.hoy BETWEEN mgr.effective_start_date AND mgr.effective_end_date
    LEFT JOIN per_person_names_f mgr_name
        ON mgr_name.person_id = mgr.manager_id
       AND mgr_name.name_type = 'GLOBAL'
       AND p.hoy BETWEEN mgr_name.effective_start_date AND mgr_name.effective_end_date
)
SELECT
    x.absence_id        AS "ABSENCE_ID",
    x.person_id         AS "PERSON_ID",
    x.person_number     AS "PERSON_NUMBER",
    x.nombre            AS "NOMBRE",
    x.start_date        AS "START_DATE",
    x.end_date          AS "END_DATE",
    x.manager_person_id AS "MANAGER_PERSON_ID",
    x.manager_name      AS "MANAGER_NAME",
    x.assignment_id     AS "ASSIGNMENT_ID"
FROM (
    SELECT f.*,
           ROW_NUMBER() OVER (ORDER BY f.orden_inicio, f.absence_id) AS pos
    FROM FILAS f
    WHERE f.rn = 1
) x
CROSS JOIN PARAMS p
WHERE x.pos <= p.lim
ORDER BY x.pos
